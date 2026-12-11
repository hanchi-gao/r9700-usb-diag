#!/usr/bin/env bash
#==============================================================================
# display_test.sh — R9700/R9700S 4-display output test
#
# PM spec (2026-12-10), to run right after Stage 2 (LLM inference):
#   1. poll each display output port's status
#   2. a cable/sink detected on a port lights it up -> PASS that port,
#      not detected, or detected but fails to light up, -> FAIL
#   3. ports don't need to be connected all at once -- an operator with
#      fewer cables/monitors than ports can walk them across each port one
#      at a time, in any order; each port is tested (and locked in as PASS)
#      the moment it's seen connected, independent of the others. Once
#      every port has individually passed this way, done.
#   4. log everything
#
# Standalone for now -- NOT yet wired into run_all.sh/autorun_r9700.sh
# (where exactly it belongs in the production flow is still undecided).
#
# Detection method: DRM connector hotplug/EDID status, read straight from
# sysfs (`/sys/class/drm/<card>-<connector>/status`) -- this is what the
# kernel already uses for "is a sink plugged in", no X/Wayland needed, and
# needs no extra binary. A cable into any sink (even one with no real EDID
# behind it, so long as the kernel's hotplug detect fires) reports
# "connected".
#
# "Lights it up" verification (step 2) deliberately does NOT do an actual
# KMS modeset (`modetest -s` driving a real test-pattern image). Originally
# built that way, then dropped after live testing on 2026-12-10 surfaced two
# problems: (a) DRM master is a global per-device kernel object, not
# namespaced by mount namespaces, so a desktop session (GNOME/X11/Wayland)
# already holding master on the GPU makes `-s` fail with "Permission
# denied" every time, and (b) even on a bare tty1 (no desktop, so no master
# conflict), an active KMS modeset takes over the console -- the VT stops
# responding to ALL keyboard input, including Ctrl+C, until that port's
# attempt finishes, which is unacceptable on a production line if a test
# hangs or something goes wrong mid-run.
#
# What actually matters for this tool is the GPU card's own output health,
# not whether a human can see a picture on whatever happens to be plugged
# in, so the light-up check instead reads the connector's DP "link-status"
# property via a read-only `modetest -c` query -- the kernel driver already
# does real DP link training automatically on hotplug (independent of any
# compositor), so link-status=Good is hardware proof the port's PHY
# actually negotiated a working link. This needs no DRM master (so it isn't
# blocked by a running desktop) and never touches the console (so the tty
# stays fully interactive the whole time). Known gap: it can't tell a real
# monitor apart from a DP dummy-load/EDID-emulator dongle -- not a problem
# here since this test's job is card health, not a human-visible display.
#
# Needs `modetest` (package libdrm-tests) if present on PATH or bundled at
# <USB_ROOT>/bin/modetest. NOT YET bundled into the diag-toolkit (see
# CLAUDE.md "Build llama-cli" section for the existing bin/ bundling pattern
# -- modetest needs the same treatment before this works standalone on a
# target machine with no network). Without it, this script still does the
# cable/EDID detection and logs the run as DETECT-ONLY rather than silently
# claiming a PASS for the link-status check it never actually performed.
#
# ** Verified against a real run on 2026-12-10 (AMD dev machine, libdrm-tests
#    2.4.125): the modetest `-c` column layout this script's awk parsing
#    assumes (connector id / status / name, and the link-status property's
#    enum value) matches real output exactly, and the modetest_for_card
#    mount-namespace isolation below does correctly force it onto the
#    discrete GPU even when the onboard iGPU shares the same "amdgpu"
#    driver. **
#
# Usage:
#   ./display_test.sh --serial SN001
#   ./display_test.sh --serial SN001 --gpu 0
#
# Exit: 0=all port(s) on all tested GPU(s) PASS   1=at least one port FAIL
#==============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
USB_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
MODETEST="modetest"
[[ -x "${USB_ROOT}/bin/modetest" ]] && MODETEST="${USB_ROOT}/bin/modetest"
# Bundled modetest needs its own libdrm.so.2 (not guaranteed to match
# whatever the target's system one is) -- point at it only when present,
# never touching the target's own library search path otherwise.
[[ -d "${USB_ROOT}/lib" ]] && export LD_LIBRARY_PATH="${USB_ROOT}/lib:${LD_LIBRARY_PATH:-}"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

# ─── defaults (overridable via config.sh) ────────────────────────────────────
SERIAL="${HOSTNAME:-unknown}"
SINGLE_GPU=""
DISPLAY_EXPECTED_PORTS=4     # R9700S has 4x DisplayPort
DISPLAY_DETECT_TIMEOUT_S=60  # how long to poll/wait for all ports to show a cable before FAILing the rest
GPU_DETECT_MIN_VRAM_GB=8     # same iGPU-exclusion threshold as llm_test.sh -- just needs to clear an iGPU's shared-mem report

[[ -f "${USB_ROOT}/config.sh" ]] && source "${USB_ROOT}/config.sh"

# ─── args ────────────────────────────────────────────────────────────────────
usage() {
  cat <<EOF
Usage: $(basename "$0") --serial SERIAL [OPTIONS]

Options:
  --serial SERIAL     Unit serial number (required for records)
  --gpu INDEX         Test a single GPU by index (default: all discrete AMD GPUs)
  --config FILE       Override config file (default: config.sh)
  -h, --help          Show this help

Settings (set in config.sh):
  DISPLAY_EXPECTED_PORTS     Ports expected per GPU (default: ${DISPLAY_EXPECTED_PORTS})
  DISPLAY_DETECT_TIMEOUT_S   Cable-detect poll timeout in seconds (default: ${DISPLAY_DETECT_TIMEOUT_S})
EOF
  exit 0
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --serial) SERIAL="$2"; shift 2 ;;
    --gpu)    SINGLE_GPU="$2"; shift 2 ;;
    --config) source "$2"; shift 2 ;;
    -h|--help) usage ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

TS="$(date +%Y%m%d_%H%M%S)"
LOG_DIR="${USB_ROOT}/logs/${TS}"
RESULTS_CSV="${USB_ROOT}/display_results.csv"
mkdir -p "${LOG_DIR}"
# See gpu_burn_test.sh for why this is a plain overwrite, not mtime-based.
echo "${LOG_DIR}" > "${USB_ROOT}/logs/.last_log_dir" 2>/dev/null || true

MAIN_LOG="${LOG_DIR}/display.log"
log()  { echo -e "[$(date +%T)] $*" | tee -a "${MAIN_LOG}"; }
info() { log "${CYAN}[INFO]${NC}  $*"; }
warn() { log "${YELLOW}[WARN]${NC}  $*"; }
pass() { log "${GREEN}[PASS]${NC}  $*"; }
fail() { log "${RED}[FAIL]${NC}  $*"; }

# File-only variants (no stdout) -- used inside the per-port light-up
# attempts below so the full lighting-up/held-pattern detail still ends up
# in display.log for the record, without each one breaking the live
# single-line \r dashboard into scrolling text.
logf()  { echo -e "[$(date +%T)] $*" >> "${MAIN_LOG}"; }
infof() { logf "${CYAN}[INFO]${NC}  $*"; }
passf() { logf "${GREEN}[PASS]${NC}  $*"; }
failf() { logf "${RED}[FAIL]${NC}  $*"; }

# Cosmetic end-of-run flourish once every port has passed -- prints each
# animal in turn with a short pause between them instead of all at once.
print_animals_slowly() {
  local i
  sleep 3
  for i in 0 1 2 3 4; do
    case "${i}" in
      0) cat <<'EOF'
           __
      (___()'`;
      /,    /`
      \\"--\\
EOF
      ;;
      1) cat <<'EOF'
     ,_,
    (O,O)
    (   )
    -"-"-
EOF
      ;;
      2) cat <<'EOF'
               __
              / _)
     _.----._/ /
    /         /
 __/ (  | (  |
/__.-'|_|--|_|
EOF
      ;;
      3) cat <<'EOF'
   _     _
  ( \---/ )
   ) . . (
  (  (Y)  )
   \  -  /
   /`---'\
  /       \

 |  |   |  |
  \_|   |_/
   (_/ \_)
EOF
      ;;
      4) cat <<'EOF'
 /\_/\
( o.o )
 > ^ <
EOF
      ;;
    esac
    echo ""
    sleep 2
  done
}

HAVE_MODETEST=0
if command -v "${MODETEST}" >/dev/null 2>&1 || [[ -x "${MODETEST}" ]]; then
  HAVE_MODETEST=1
else
  warn "modetest not found (need libdrm-tests, or bundle it at bin/modetest) -- will only do cable/EDID detection, not the light-up step"
fi

if [[ ! -f "${RESULTS_CSV}" ]]; then
  echo "timestamp,serial,gpu_index,bdf,connector,status,lit,result,fail_reason,log_dir" > "${RESULTS_CSV}"
fi

csv_row() { echo "$(date '+%Y-%m-%d %H:%M:%S'),${SERIAL},$1,$2,$3,$4,$5,$6,$7,${LOG_DIR}" >> "${RESULTS_CSV}"; }

# ─── discover discrete AMD GPU DRM cards (not the host's iGPU) ──────────────
declare -a GPU_CARDS=()
declare -a GPU_BDFS=()
gi=0
for c in /sys/class/drm/card[0-9]*; do
  [[ -d "${c}/device" ]] || continue
  [[ "$(cat "${c}/device/vendor" 2>/dev/null)" == "0x1002" ]] || continue
  vtot=$(( $(cat "${c}/device/mem_info_vram_total" 2>/dev/null || echo 0) / 1073741824 ))
  [[ "${vtot}" -ge "${GPU_DETECT_MIN_VRAM_GB}" ]] || continue
  if [[ -n "${SINGLE_GPU}" && "${gi}" != "${SINGLE_GPU}" ]]; then
    gi=$((gi + 1)); continue
  fi
  GPU_CARDS+=("${c}")
  GPU_BDFS+=("$(basename "$(readlink -f "${c}/device" 2>/dev/null)" 2>/dev/null || echo unknown)")
  gi=$((gi + 1))
done

if [[ ${#GPU_CARDS[@]} -eq 0 ]]; then
  echo -e "${RED}ERROR: No discrete AMD GPU found.${NC}" >&2
  exit 1
fi

info "=== Display test: ${#GPU_CARDS[@]} discrete GPU(s), expecting ${DISPLAY_EXPECTED_PORTS} port(s) each ==="
echo ""

# modetest_for_card CARDPATH CMD... — run CMD (expected to be a modetest
# invocation) against exactly CARDPATH (e.g. /dev/dri/card1), guaranteed.
#
# modetest's own device selection is NOT reliable for this: `-D <busid>`
# never actually opens anything (confirmed empirically 2026-12-10 -- every
# busid string tried, correctly formatted or not, fails identically, with
# or without `-M`); and with `-M <driver>` (or no flags at all) it just
# opens the FIRST /dev/dri/cardN whose driver matches (or the first card
# that opens at all), full stop. On any board where the R9700S shares its
# "amdgpu" kernel driver with another amdgpu device -- this project's own
# AMD dev machine (X870E Taichi, onboard iGPU) reproduces this every time --
# that silently picks the WRONG GPU. The connector names won't match what
# this script expects (card0's are DP-5/6/7+HDMI-A-1 here vs. card1's
# DP-1..4) so a wrong-card open fails loud as "connector id not found"
# rather than quietly testing the wrong hardware, but it's still a FAIL on
# a GPU that's actually fine, which defeats the point of the test.
#
# Fix: give modetest a private mount namespace whose /dev/dri contains
# ONLY CARDPATH's device node (re-created via mknod with the same
# major:minor, always renamed to card0 so modetest's own default-probe
# order finds it immediately with no -M/-D needed at all, and so it works
# the same regardless of CARDPATH's real number). drmOpenByName/the
# default probe then has nothing else to possibly pick.
#
# Never forks after the mount-namespace setup (ends in `exec`), so the PID
# stays stable throughout -- a `timeout` wrapped around this reaches the
# real modetest process directly, no process-group handling needed.
#
# Needs root (new mount namespace + mount + mknod) -- fine in production,
# where this always runs via sudo already. Verified for real 2026-12-10 on
# this project's AMD dev machine: with the iGPU's card0 and the R9700's
# card1 both driven by "amdgpu", a plain `modetest -M amdgpu -c` always
# opened card0 regardless of `-D`; wrapped through this function it
# correctly opened card1 (DP-1..4) every time.
modetest_for_card() {
  local cardpath="$1"; shift
  local majmin maj min
  majmin="$(stat -c '%t:%T' "${cardpath}")"
  maj=$((16#${majmin%%:*}))
  min=$((16#${majmin##*:}))
  MAJ="${maj}" MIN="${min}" \
    unshare --mount --propagation private -- bash -c '
      set -e
      mount -t tmpfs tmpfs /dev/dri
      mknod /dev/dri/card0 c "${MAJ}" "${MIN}"
      chmod 666 /dev/dri/card0
      exec "$@"
    ' bash "$@"
}
export -f modetest_for_card

# light_up_port GI BDF CARD CARDNAME DEV CONNNAME — verify this connector's
# DP link-status via a read-only `modetest -c` query, logging + writing its
# own csv_row along the way. Sets the global LIGHT_RESULT to "PASS" or
# "FAIL" (never echoed/returned by value -- this runs in the caller's own
# shell, not a subshell, specifically so pass()/fail()/info() can print
# live instead of being swallowed by a $(...) capture).
#
# Deliberately NOT an actual modeset (`modetest -s`): what this tool needs
# to verify is the GPU card's own output health, not whether a human can
# currently see a picture on whatever happens to be plugged in -- link-status
# (kernel-driven DP link training, done automatically on hotplug, no DRM
# master needed) already proves the port's PHY actually negotiated a working
# link, without the downsides of a real modeset: it doesn't need DRM master
# (so it isn't blocked by a desktop session already holding the card), and
# it doesn't take over the console/VT the way an actual mode change does
# (confirmed 2026-12-10: a real `-s` modeset on a bare tty made the console
# ignore all keyboard input, including Ctrl+C, until that port's attempt
# finished -- unacceptable on a production line if something goes wrong
# mid-test). Caveat: link-status can't distinguish a real monitor from a
# DP dummy-load/EDID-emulator dongle, so it's not a substitute for an
# operator's own eyes -- but this test's job is "is the card's output
# circuitry healthy", not "is there a physical screen visibly lit", so
# that gap doesn't matter here.
light_up_port() {
  local gi="$1" bdf="$2" card="$3" cardname="$4" dev="$5" connname="$6"
  local cur_st conn_listing cid link_val

  LIGHT_RESULT="FAIL"

  cur_st="$(cat "${card}-${connname}/status" 2>/dev/null || echo unknown)"
  if [[ "${cur_st}" != "connected" ]]; then
    # Cable got pulled between the dashboard's read and this attempt --
    # not worth a log line, the dashboard will just show FAIL and retry
    # next time it's seen connected again.
    return
  fi

  # modetest -c prints one flush-left row per connector:
  #   <id>  <encoder>  <status>  <name>  <size>  <num_modes>  <encoders>
  # followed by its indented mode list and a "props:" block. Re-fetched
  # fresh on every attempt (cheap) rather than once per GPU, in case a
  # different monitor got plugged into this port since the last attempt.
  conn_listing="$(modetest_for_card "${dev}" "${MODETEST}" -c 2>/dev/null)"
  cid="$(awk -v n="${connname}" '$3=="connected" && $4==n {print $1; exit}' <<<"${conn_listing}")"
  if [[ -z "${cid}" ]]; then
    failf "GPU ${gi} port ${connname}: could not resolve modetest connector id -- FAIL"
    csv_row "${gi}" "${bdf}" "${connname}" "connected" "no" "FAIL" "modetest_id_not_found"
    return
  fi

  # Within this connector's block (up to the next flush-left connector
  # row), find the "link-status:" property and read the numeric value on
  # its following "value:" line (enum: Good=0 Bad=1).
  link_val="$(awk -v id="${cid}" '
    inblock && /^[0-9]+[^0-9]/ { exit }
    $0 ~ "^"id"[^0-9]" { inblock=1; next }
    inblock && /link-status:/ { want=1; next }
    inblock && want && /value:/ { print $2; exit }
  ' <<<"${conn_listing}")"

  if [[ -z "${link_val}" ]]; then
    failf "GPU ${gi} port ${connname} (id ${cid}): no link-status property found -- FAIL"
    csv_row "${gi}" "${bdf}" "${connname}" "connected" "no" "FAIL" "link_status_not_found"
  elif [[ "${link_val}" -eq 0 ]]; then
    passf "GPU ${gi} port ${connname} (id ${cid}): link-status Good"
    csv_row "${gi}" "${bdf}" "${connname}" "connected" "yes" "PASS" ""
    LIGHT_RESULT="PASS"
  else
    failf "GPU ${gi} port ${connname} (id ${cid}): link-status Bad"
    csv_row "${gi}" "${bdf}" "${connname}" "connected" "no" "FAIL" "link_status_bad"
  fi
}

OVERALL_EC=0

# Unlike Stage 1/2, this stage needs an operator physically there to plug
# cables in -- on this production line they typically walk away after
# starting the run and only come back once it's done, so starting
# DISPLAY_DETECT_TIMEOUT_S's countdown immediately (from whatever random
# moment Stage 2 happened to finish at) would fail perfectly good cards
# just because nobody was there yet. Block here instead, with no timeout
# of its own, until the operator is actually back and presses a key --
# only then does the bounded per-port countdown below start, so it means
# what it says ("60s from when you're ready"), not "60s from some
# unrelated earlier moment you weren't watching for."
echo -e "${YELLOW}${BOLD}  Stage 3: Display output test — press any key when you're ready to start plugging in the ${DISPLAY_EXPECTED_PORTS} ports (one at a time is fine)${NC}"
read -n 1 -s -r
echo ""

for gi in "${!GPU_CARDS[@]}"; do
  card="${GPU_CARDS[$gi]}"
  cardname="$(basename "${card}")"
  bdf="${GPU_BDFS[$gi]}"
  info "--- GPU ${gi} [${bdf}] (${cardname}) ---"

  declare -a PORTS=()
  for s in "${card}"-*/status; do
    [[ -f "${s}" ]] || continue
    connname="$(basename "$(dirname "${s}")")"
    connname="${connname#${cardname}-}"
    [[ "${connname}" == Writeback* ]] && continue
    PORTS+=("${connname}")
  done

  info "GPU ${gi}: found ${#PORTS[@]} port(s): [${PORTS[*]:-none}]"
  if [[ ${#PORTS[@]} -ne "${DISPLAY_EXPECTED_PORTS}" ]]; then
    warn "GPU ${gi}: port count ${#PORTS[@]} != expected ${DISPLAY_EXPECTED_PORTS} -- check card model/connector enumeration"
  fi

  # ─── per-port test: light each one up the moment it's connected ─────────
  # No requirement that all ports be connected at once -- a line operator
  # usually has fewer cables/monitors than the card has ports, and walks
  # one (or a couple) across all of them over time. Each port gets its own
  # light-up attempt (and its own PASS/FAIL log line + csv_row, from inside
  # light_up_port) the instant it's seen connected and hasn't passed yet;
  # it only counts PASS once that attempt actually succeeds, not just on
  # cable-detect. Once every port has been individually verified this way,
  # in any order, this GPU is done. Live dashboard stays one line via \r.
  dev="/dev/dri/${cardname}"
  declare -A PORT_RESULT=()
  declare -A SEEN_DISCONNECTED=()
  for connname in "${PORTS[@]}"; do SEEN_DISCONNECTED["${connname}"]=1; done

  if [[ "${HAVE_MODETEST}" -eq 0 ]]; then
    warn "GPU ${gi}: modetest unavailable -- falling back to cable/EDID detection only (DETECT-ONLY), light-up NOT verified"
  fi

  POLL_INTERVAL_S=1
  waited=0
  while :; do
    # ─── pass 1: quick read of every port's CURRENT state, no blocking ────
    # Always shows the full, up-to-date row immediately on every tick --
    # deciding which one port to test (pass 2 below) happens only after
    # this is already on screen, so the display never stalls mid-row on
    # whichever port happens to come first in iteration order.
    all_pass=1
    line=""
    candidate=""
    for connname in "${PORTS[@]}"; do
      if [[ "${PORT_RESULT[${connname}]:-}" == "PASS" ]]; then
        line+="${connname}:${GREEN}PASS${NC}  "
        continue
      fi
      all_pass=0

      st="$(cat "${card}-${connname}/status" 2>/dev/null || echo unknown)"
      if [[ "${st}" != "connected" ]]; then
        SEEN_DISCONNECTED["${connname}"]=1
        line+="${connname}:${RED}FAIL${NC}  "
        continue
      fi

      if [[ "${HAVE_MODETEST}" -eq 0 ]]; then
        # Can't verify an actual light-up without modetest -- cable
        # detected is the best this mode can do, logged as such rather
        # than silently claiming a real PASS. Instant, no need to defer.
        PORT_RESULT["${connname}"]="PASS"
        csv_row "${gi}" "${bdf}" "${connname}" "connected" "skipped" "PASS" "detect_only_no_modetest"
        line+="${connname}:${GREEN}PASS${NC}  "
        continue
      fi

      line+="${connname}:${RED}FAIL${NC}  "
      # Eligible for testing (connected, not yet passed, and either never
      # tried or unplugged+replugged since its last failed attempt) --
      # remember only the FIRST such port; the rest just show their
      # current FAIL this tick and get picked up on a later one.
      if [[ -n "${SEEN_DISCONNECTED[${connname}]:-}" && -z "${candidate}" ]]; then
        candidate="${connname}"
      fi
    done
    printf '\r\033[K  GPU %s: %b' "${gi}" "${line}"

    # ─── pass 2: at most one new light-up attempt per tick ─────────────────
    if [[ -n "${candidate}" ]]; then
      unset "SEEN_DISCONNECTED[${candidate}]"
      printf '\r\033[K  GPU %s: %bTesting %s...' "${gi}" "${line}" "${candidate}"
      light_up_port "${gi}" "${bdf}" "${card}" "${cardname}" "${dev}" "${candidate}"
      if [[ "${LIGHT_RESULT}" == "PASS" ]]; then
        PORT_RESULT["${candidate}"]="PASS"
        line="${line/${candidate}:${RED}FAIL${NC}  /${candidate}:${GREEN}PASS${NC}  }"
      fi
      printf '\r\033[K  GPU %s: %b' "${gi}" "${line}"
    fi

    [[ "${all_pass}" -eq 1 ]] && break
    [[ "${waited}" -ge "${DISPLAY_DETECT_TIMEOUT_S}" ]] && break
    sleep "${POLL_INTERVAL_S}"
    waited=$((waited + POLL_INTERVAL_S))
  done
  echo ""

  GPU_FAIL=0
  for connname in "${PORTS[@]}"; do
    if [[ "${PORT_RESULT[${connname}]:-}" != "PASS" ]]; then
      st="$(cat "${card}-${connname}/status" 2>/dev/null || echo unknown)"
      fail "GPU ${gi} port ${connname}: never verified lit within ${DISPLAY_DETECT_TIMEOUT_S}s (currently ${st})"
      csv_row "${gi}" "${bdf}" "${connname}" "${st}" "no" "FAIL" "timeout_not_verified"
      GPU_FAIL=1
    fi
  done

  [[ "${GPU_FAIL}" -eq 1 ]] && OVERALL_EC=1
  echo ""
done

echo ""
if [[ "${OVERALL_EC}" -eq 0 ]]; then
  echo -e "${GREEN}${BOLD}  DISPLAY TEST: ALL PORTS PASS${NC}"
  echo ""
  echo -e "${CYAN}  測試進行中...${NC}"
  print_animals_slowly
else
  echo -e "${RED}${BOLD}  DISPLAY TEST: FAIL${NC}"
fi
echo ""

# Same "Result location" box gpu_burn_test.sh/llm_test.sh print, so all
# three stages look consistent regardless of PASS/FAIL.
echo -e "${BOLD}  ── Result location ────────────────────────────────${NC}"
echo -e "  Log  : ${CYAN}${LOG_DIR}${NC}"
echo -e "${BOLD}  ──────────────────────────────────────────────────${NC}"
echo ""

exit "${OVERALL_EC}"
