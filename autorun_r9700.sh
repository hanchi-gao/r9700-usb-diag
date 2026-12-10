#!/bin/bash
#==============================================================================
# autorun_r9700.sh — factory-floor auto-run wrapper for r9700-usb-diag
#
# Adapted from the legacy /root/Desktop/autodiag-FullAutoRun-All-3-1.sh
# R9700_CT function (used on the Ubuntu22.04 side of this same disk), but
# calling run_all.sh instead of the proprietary diag_exec.py tool, and using
# run_all.sh's own exit code instead of parsing log.txt.
#
# Must run as root (invoked via sudo from .bash_profile).
#
# This unit is only considered fully validated once BOTH this OS (Debian)
# and the legacy Ubuntu22.04 autorun script have each independently passed.
# Each OS writes its own marker on the shared uok partition — u.ok.debian
# here, u.ok from the legacy Ubuntu22.04 script — so the two don't collide
# or overwrite each other. Only reboot to Windows once both are present;
# with only one present, stop and wait for an engineer rather than guessing
# what to do next.
#
# Flow:
#   1. ROR check (before testing):
#        - both u.ok.debian and u.ok present -> already fully passed, skip
#          straight to grub-reboot 2 + reboot, no re-test.
#        - only u.ok.debian present (Debian already passed, Ubuntu hasn't)
#          -> stop and wait for an engineer, no re-test.
#        - otherwise -> run diag/run_all.sh.
#   2. After diag/run_all.sh:
#        - exit 0 (PASS) and uok mounts fine -> write u.ok.debian, copy
#          results; if u.ok is also present now, sync + grub-reboot 2 +
#          reboot, else stop and wait for an engineer.
#        - exit 0 (PASS) but uok mount FAILS -> do NOT reboot (would just
#          re-run the test again next boot with u.ok.debian never written) —
#          stop and wait for an engineer instead.
#        - exit != 0 (FAIL) -> copy results (fail-tagged) if possible, then
#          stop and wait for an engineer. No auto-retry — a failing unit
#          needs a human, not a loop.
#==============================================================================
# Stage 2 (LLM/llama-cli) was temporarily disabled via --burn-only from
# 2026-11-18 to 2026-11-19 -- H810 board hit an llama-cli/HIP init crash
# (exit 132, SIGILL) on every run. Root cause found 2026-11-19: the bundled
# libggml-cpu.so was built with AVX-512 (ggml's GGML_NATIVE=ON default
# picks up the build machine's own CPU features), which doesn't exist on
# Intel's current hybrid P-core+E-core client CPUs (this H810's Core Ultra
# 7 265F included) -- nothing to do with GPU/ROCm/driver/BIOS. Rebuilt with
# -DGGML_NATIVE=OFF -DGGML_AVX512=OFF and redeployed; confirmed PASS on both
# H810 (Intel) and X870E Taichi (AMD). Stage 2 re-enabled below. See
# r9700_diag_toolkit_gotchas memory for the full investigation.
#==============================================================================
set -uo pipefail

USB_MNT=/mnt/usb
DIAG_TOOLKIT=/diag-toolkit
RUN_ALL="${DIAG_TOOLKIT}/diag/run_all.sh"

mkdir -p "${USB_MNT}"

STOP() {
  while :; do sleep 3600; done
}

STOP_PASS() {
  # Same terminal hold as STOP, but for a confirmed ALL PASSED unit: let the
  # operator shut the machine down right here with any keypress instead of
  # requiring an engineer to do it, since there's nothing left to inspect.
  # Falls back to the plain infinite-sleep hold if stdin isn't a real
  # keyboard (e.g. no tty attached) so this can't trigger an unattended
  # shutdown -- only an actual keypress does.
  echo "  Press any key to shut down..."
  if read -n 1 -s -r; then
    echo ""
    echo "Resetting uok markers for next unit in 3s..."
    sleep 3
    if mount_uok; then
      rm -f "${USB_MNT}/u.ok" "${USB_MNT}/u.ok.debian"
      sync
      umount "${USB_MNT}"
      echo "  u.ok / u.ok.debian cleared -- ready for next unit."
    else
      echo "  WARNING: could not mount uok partition -- markers NOT reset, next unit will need a manual reset." >&2
    fi
    echo "Shutting down..."
    shutdown -h now
  else
    STOP
  fi
}

mount_uok() {
  mount /dev/sda5 "${USB_MNT}" 2>/dev/null
  mountpoint -q "${USB_MNT}"
}

latest_log_dir() {
  # Read the path gpu_burn_test.sh/llm_test.sh themselves recorded, rather
  # than `ls -td`-style mtime sorting -- this machine's clock once glitched
  # forward (bogus Jan 2027 dates), leaving log dirs whose name/mtime
  # permanently outrank any real, later run. A plain sequential overwrite
  # by whichever script ran last is clock-independent and can't go stale
  # the same way. Falls back to the old mtime-sort method only if the
  # marker file is missing (e.g. an older diag-toolkit version on this
  # disk that doesn't write it yet).
  if [[ -f "${DIAG_TOOLKIT}/logs/.last_log_dir" ]]; then
    cat "${DIAG_TOOLKIT}/logs/.last_log_dir" 2>/dev/null
  else
    ls -td "${DIAG_TOOLKIT}"/logs/*/ 2>/dev/null | head -1
  fi
}

if [[ ! -f "${RUN_ALL}" ]]; then
  echo "CD FAIL: ${RUN_ALL} not found"
  STOP
fi

# --- ROR: reboot to Windows only once BOTH u.ok.debian and u.ok exist ---
if mount_uok; then
  DEBIAN_DONE=0; UBUNTU_DONE=0
  [[ -f "${USB_MNT}/u.ok.debian" ]] && DEBIAN_DONE=1
  [[ -f "${USB_MNT}/u.ok" ]] && UBUNTU_DONE=1
  umount "${USB_MNT}"

  if [[ ${DEBIAN_DONE} -eq 1 && ${UBUNTU_DONE} -eq 1 ]]; then
    echo ""
    echo "===================================="
    echo "         A L L   P A S S E D        "
    echo "===================================="
    echo "  Ubuntu22.04: PASS"
    echo "  Debian13   : PASS"
    echo "  QC check - uok partition markers:"
    echo "    u.ok        : FOUND"
    echo "    u.ok.debian : FOUND"
    echo "  To reset for next unit:"
    echo "    sudo mount /dev/sda5 /mnt/usb && sudo rm -f /mnt/usb/u.ok /mnt/usb/u.ok.debian && sudo umount /mnt/usb"
    echo "  Call engineer to remove from line."
    echo "===================================="
    STOP_PASS
  elif [[ ${DEBIAN_DONE} -eq 1 ]]; then
    echo ""
    echo "===================================="
    echo "  DEBIAN ALREADY PASSED, WAITING    "
    echo "  FOR UBUNTU22.04 RESULT (u.ok)     "
    echo "  Call engineer.                    "
    echo "===================================="
    STOP
  fi
else
  echo "WARNING: could not mount uok partition — continuing without ROR check" >&2
fi

# --- run diag once ---
echo "=== Running ${RUN_ALL} ==="
bash "${RUN_ALL}"
EC=$?
LOGDIR=$(latest_log_dir)
TS=$(date +%m%d_%H%M%S)

if [[ ${EC} -eq 0 ]]; then
  if mount_uok; then
    touch "${USB_MNT}/u.ok.debian"
    [[ -n "${LOGDIR}" ]] && cp -r "${LOGDIR}" "${USB_MNT}/log_diag_pass_${TS}"
    UBUNTU_DONE=0
    [[ -f "${USB_MNT}/u.ok" ]] && UBUNTU_DONE=1
    sync
    umount "${USB_MNT}"

    if [[ ${UBUNTU_DONE} -eq 1 ]]; then
      echo ""
      echo "===================================="
      echo "         A L L   P A S S E D        "
      echo "===================================="
      echo "  Ubuntu22.04: PASS"
      echo "  Debian13   : PASS"
      echo "  QC check - uok partition markers:"
      echo "    u.ok        : FOUND"
      echo "    u.ok.debian : FOUND"
      echo "  To reset for next unit:"
      echo "    sudo mount /dev/sda5 /mnt/usb && sudo rm -f /mnt/usb/u.ok /mnt/usb/u.ok.debian && sudo umount /mnt/usb"
      echo "  Call engineer to remove from line."
      echo "===================================="
      STOP_PASS
    else
      echo ""
      echo "===================================="
      echo "  DEBIAN PASS, WAITING FOR UBUNTU   "
      echo "  22.04 RESULT (u.ok not found yet) "
      echo "  Call engineer.                    "
      echo "===================================="
      STOP
    fi
  else
    echo ""
    echo "===================================="
    echo "  DIAG PASS but USB MOUNT FAILED    "
    echo "  u.ok.debian not written - diag would run "
    echo "  again on next boot.               "
    echo "  Check the USB and call engineer.  "
    echo "===================================="
    STOP
  fi
else
  if mount_uok; then
    [[ -n "${LOGDIR}" ]] && cp -r "${LOGDIR}" "${USB_MNT}/log_diag_fail_${TS}"
    sync
    umount "${USB_MNT}"
    LogMsg="log saved to uok partition"
  else
    LogMsg="USB mount FAILED - log kept at ${LOGDIR:-${DIAG_TOOLKIT}/logs/}"
  fi
  echo ""
  echo "===================================="
  echo "         D I A G   F A I L          "
  echo "===================================="
  echo "  exit code: ${EC}"
  echo "  ${LogMsg}"
  echo "  Call engineer. This screen will"
  echo "  NOT close by itself."
  echo "===================================="
  STOP
fi
