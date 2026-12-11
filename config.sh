#!/usr/bin/env bash
# config.sh — R9700 diagnostic tool settings
# Sourced automatically by gpu_burn_test.sh and run_all.sh.
# All values have sane defaults — only override what you need.

# ── GPU burn-in thresholds ────────────────────────────────────────────────────
# R9700 has 32GB HBM; reports ~29.8GB. 28GB catches dead HBM stacks.
VRAM_MIN_GB=28

# Junction (hotspot) temperature thresholds (°C)
TEMP_FAIL_C=100      # abort that GPU's burn immediately
TEMP_WARN_C=98       # print warning, keep running

# Status report interval during burn-in (seconds)
REPORT_INTERVAL=15

# Default burn duration (seconds); override with --duration
DURATION=120

# Vulkan VRAM fill percentage
VRAM_PCT=90

# Fixed GPU fan speed during burn-in, in percent (whole number; the card's own
# limit applies, typically 20-100). Empty = leave the fan on automatic control.
# Needs root. Restored to automatic when the burn ends. Overridden by --fan.
FAN_PCT=""

# ── Stage 1 -> Stage 2 cooldown (run_all.sh only) ─────────────────────────────
# Stage 2 (HIP-based llama-cli) has been seen to intermittently fail to
# initialize ROCm/HIP when started right after Stage 1 burn-in with the GPU
# still very hot (junction near/above 100C). run_all.sh waits for junction
# temp to drop to COOLDOWN_MAX_JUNC_C before starting Stage 2, up to
# COOLDOWN_TIMEOUT_S seconds (then proceeds anyway rather than hanging).
COOLDOWN_MAX_JUNC_C=90
COOLDOWN_TIMEOUT_S=180

# ── Display port test settings (display_test.sh only) ────────────────────────
# R9700S expects this many DisplayPort outputs. Ports don't need to be
# connected all at once -- each is checked (DP link-status) and locked in
# as PASS individually, the moment it's seen connected.
DISPLAY_EXPECTED_PORTS=4

# How long (seconds) to poll for a cable on each port before giving up and
# FAILing whichever ones still aren't connected -- gives the operator time
# to walk cables across all ports rather than requiring them all present
# at t=0.
DISPLAY_DETECT_TIMEOUT_S=60

# ── LLM inference settings ────────────────────────────────────────────────────
# Number of tokens to generate per inference run
N_PREDICT=128

# Per-card inference timeout (seconds)
TIMEOUT=180

# Minimum output characters (too few = inference didn't really run)
MIN_OUTPUT_CHARS=20

# Garbage detection: max fraction of non-printable chars (%)
MAX_NONPRINT_RATIO=5

# Number of parallel llama-cli instances (keep at 1 unless you have spare RAM)
N_PARALLEL=1

# ── Shared results folder (optional) ──────────────────────────────────────────
# If set, each run's LOG_DIR is also copied here after the test finishes.
# Leave empty on plain USB deployments. Machines that share a common results
# folder (e.g. the FAT32 ESP on a triple-boot SATA disk) should override this
# in their local config.sh copy.
SHARED_RESULTS_DIR=""
