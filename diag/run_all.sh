#!/usr/bin/env bash
#==============================================================================
# run_all.sh — R9700 Full Factory Test (burn-in + LLM inference + display, one
# command)
#
# Runs gpu_burn_test.sh, then llm_test.sh, then display_test.sh, back-to-back.
# If an earlier stage fails, every later stage is skipped — no point stressing
# or display-testing a card that's already failed.
#
# Usage:
#   ./run_all.sh --serial SN001
#   ./run_all.sh --serial SN001 --duration 300 --timeout 240
#   ./run_all.sh --serial SN001 --gpu 0
#   ./run_all.sh --serial SN001 --burn-only
#
# Exit: 0=burn+LLM+display all PASS   1=burn FAIL (LLM+display skipped)
#       2=burn PASS, LLM FAIL (display skipped)   3=burn+LLM PASS, display FAIL
#==============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BURN_TEST="${SCRIPT_DIR}/gpu_burn_test.sh"
LLM_TEST="${SCRIPT_DIR}/llm_test.sh"
DISPLAY_TEST="${SCRIPT_DIR}/display_test.sh"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

SERIAL="${HOSTNAME:-unknown}"
DURATION=""
FAN=""
TIMEOUT=""
SINGLE_GPU=""
CONFIG_FILE=""
BURN_ONLY=0

usage() {
  cat <<EOF
Usage: $(basename "$0") --serial SERIAL [OPTIONS]

Runs gpu_burn_test.sh, then llm_test.sh, then display_test.sh, back-to-back
as a single command. If an earlier stage fails, every later stage is
skipped.

Options:
  --serial SERIAL     Unit serial number (required for records)
  --duration SECS     Burn-in duration, passed to gpu_burn_test.sh
  --fan PCT           Hold the GPU fan at PCT percent during burn-in (needs root; default: automatic)
  --timeout SECS      LLM inference timeout, passed to llm_test.sh
  --gpu INDEX         Test a single GPU by index (all stages)
  --config FILE       Override config file (default: config.sh)
  --burn-only         Run the burn-in stage only, skip LLM inference and display test
  -h, --help          Show this help
EOF
  exit 0
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --serial)    SERIAL="$2";      shift 2 ;;
    --duration)  DURATION="$2";    shift 2 ;;
    --fan)       FAN="$2";         shift 2 ;;
    --timeout)   TIMEOUT="$2";     shift 2 ;;
    --gpu)       SINGLE_GPU="$2";  shift 2 ;;
    --config)    CONFIG_FILE="$2"; shift 2 ;;
    --burn-only) BURN_ONLY=1;      shift 1 ;;
    -h|--help)   usage ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

# Only for COOLDOWN_MAX_JUNC_C/COOLDOWN_TIMEOUT_S below -- gpu_burn_test.sh
# and llm_test.sh each source config.sh themselves for their own settings.
[[ -n "${CONFIG_FILE}" ]] && source "${CONFIG_FILE}" || { [[ -f "${SCRIPT_DIR}/../config.sh" ]] && source "${SCRIPT_DIR}/../config.sh"; }

BURN_ARGS=(--serial "${SERIAL}")
[[ -n "${DURATION}"    ]] && BURN_ARGS+=(--duration "${DURATION}")
[[ -n "${FAN}"         ]] && BURN_ARGS+=(--fan "${FAN}")
[[ -n "${SINGLE_GPU}"  ]] && BURN_ARGS+=(--gpu "${SINGLE_GPU}")
[[ -n "${CONFIG_FILE}" ]] && BURN_ARGS+=(--config "${CONFIG_FILE}")

LLM_ARGS=(--serial "${SERIAL}")
[[ -n "${TIMEOUT}"     ]] && LLM_ARGS+=(--timeout "${TIMEOUT}")
[[ -n "${SINGLE_GPU}"  ]] && LLM_ARGS+=(--gpu "${SINGLE_GPU}")
[[ -n "${CONFIG_FILE}" ]] && LLM_ARGS+=(--config "${CONFIG_FILE}")

DISPLAY_ARGS=(--serial "${SERIAL}")
[[ -n "${SINGLE_GPU}"  ]] && DISPLAY_ARGS+=(--gpu "${SINGLE_GPU}")
[[ -n "${CONFIG_FILE}" ]] && DISPLAY_ARGS+=(--config "${CONFIG_FILE}")

echo -e "${CYAN}${BOLD}"
echo "  +--------------------------------------------------------+"
echo "  |   R9700 Full Factory Test (Burn-in + LLM + Display)    |"
echo "  +--------------------------------------------------------+"
echo -e "${NC}"
echo "  Serial  : ${SERIAL}"
echo "  Stage 1 : GPU burn-in (gpu_burn_test.sh)"
if [[ "${BURN_ONLY}" -eq 1 ]]; then
  echo "  Stage 2 : LLM inference — skipped (--burn-only)"
  echo "  Stage 3 : Display output test — skipped (--burn-only)"
else
  echo "  Stage 2 : LLM inference (llm_test.sh)"
  echo "  Stage 3 : Display output test (display_test.sh)"
fi
echo ""

# ─── stage 1: burn-in ────────────────────────────────────────────────────────
# NO_CLEAR keeps this banner (and stage 1's output) on screen instead of each
# sub-script wiping it with its own `clear`.
NO_CLEAR=1 bash "${BURN_TEST}" "${BURN_ARGS[@]}"
BURN_EC=$?

if [[ "${BURN_EC}" -ne 0 ]]; then
  echo ""
  echo -e "${RED}${BOLD}════════════════════════════════════════════════════${NC}"
  echo -e "${RED}${BOLD}  Stage 1 (burn-in) FAILED — skipping LLM + display test${NC}"
  echo -e "${RED}${BOLD}════════════════════════════════════════════════════${NC}"
  exit 1
fi

if [[ "${BURN_ONLY}" -eq 1 ]]; then
  exit 0
fi

# ─── cooldown before stage 2 ─────────────────────────────────────────────────
# Stage 2 (HIP-based llama-cli) has been seen to intermittently fail to
# initialize ROCm/HIP right after Stage 1 finishes burn-in with the GPU
# still very hot (junction temp near/above 100C) -- the ASIC's own thermal
# protection/power management may still be settling. Wait for junction temp
# to drop to a safe level before racing into Stage 2's own GPU workload.
COOLDOWN_MAX_JUNC_C="${COOLDOWN_MAX_JUNC_C:-90}"
COOLDOWN_TIMEOUT_S="${COOLDOWN_TIMEOUT_S:-180}"

cooldown_wait() {
  local waited=0 max_junc hw t
  while [[ "${waited}" -lt "${COOLDOWN_TIMEOUT_S}" ]]; do
    max_junc=0
    for hw in /sys/class/drm/card*/device/hwmon/hwmon*; do
      [[ -r "${hw}/name" ]] || continue
      [[ "$(cat "${hw}/name" 2>/dev/null)" == "amdgpu" ]] || continue
      [[ -r "${hw}/temp2_input" ]] || continue
      t=$(( $(cat "${hw}/temp2_input" 2>/dev/null || echo 0) / 1000 ))
      [[ "${t}" -gt "${max_junc}" ]] && max_junc="${t}"
    done
    if [[ "${max_junc}" -le "${COOLDOWN_MAX_JUNC_C}" ]]; then
      [[ "${waited}" -gt 0 ]] && echo -e "${CYAN}  Cooldown: junction ${max_junc}°C <= ${COOLDOWN_MAX_JUNC_C}°C, proceeding to Stage 2${NC}"
      return 0
    fi
    echo -e "${CYAN}  Cooldown: waiting for junction temp to drop (currently ${max_junc}°C, target <=${COOLDOWN_MAX_JUNC_C}°C)...${NC}"
    sleep 5
    waited=$(( waited + 5 ))
  done
  echo -e "${YELLOW}  Cooldown: timed out after ${COOLDOWN_TIMEOUT_S}s, proceeding to Stage 2 anyway (still above ${COOLDOWN_MAX_JUNC_C}°C)${NC}"
}

cooldown_wait

# ─── stage 2: LLM inference ──────────────────────────────────────────────────
NO_CLEAR=1 bash "${LLM_TEST}" "${LLM_ARGS[@]}"
LLM_EC=$?

# Stage 2's own output has by now scrolled Stage 1's parameters/per-GPU stats
# off a bare tty console (no scrollback there) — replay Stage 1's recap here
# so the operator can still see what it actually ran with and measured.
echo ""
echo -e "${BOLD}════════════════════════════════════════════════════${NC}"
echo -e "${BOLD}  STAGE 1 RECAP (scrolled off above — repeated here)${NC}"
echo -e "${BOLD}════════════════════════════════════════════════════${NC}"
if [[ -f "${SCRIPT_DIR}/../logs/.last_run_summary.txt" ]]; then
  cat "${SCRIPT_DIR}/../logs/.last_run_summary.txt"
else
  echo "  (summary file not found)"
fi

if [[ "${LLM_EC}" -ne 0 ]]; then
  echo ""
  echo -e "${RED}${BOLD}════════════════════════════════════════════════════${NC}"
  echo -e "${RED}${BOLD}  Stage 1 (burn-in) PASS  but  Stage 2 (LLM) FAILED — skipping display test${NC}"
  echo -e "${RED}${BOLD}════════════════════════════════════════════════════${NC}"
  echo ""
  exit 2
fi

# ─── stage 3: display output test ────────────────────────────────────────────
NO_CLEAR=1 bash "${DISPLAY_TEST}" "${DISPLAY_ARGS[@]}"
DISPLAY_EC=$?

echo ""
echo -e "${BOLD}════════════════════════════════════════════════════${NC}"
if [[ "${DISPLAY_EC}" -eq 0 ]]; then
  echo -e "${GREEN}${BOLD}  Stage 1 (burn-in) PASS  +  Stage 2 (LLM) PASS  +  Stage 3 (display) PASS  —  unit OK${NC}"
else
  echo -e "${RED}${BOLD}  Stage 1 (burn-in) PASS  +  Stage 2 (LLM) PASS  but  Stage 3 (display) FAILED${NC}"
fi
echo -e "${BOLD}════════════════════════════════════════════════════${NC}"
echo ""

[[ "${DISPLAY_EC}" -ne 0 ]] && exit 3
exit 0
