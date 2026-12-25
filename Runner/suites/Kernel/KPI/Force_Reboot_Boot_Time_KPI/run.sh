#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Force_Reboot_Boot_Time_KPI: time to boot readiness after an unclean
# `reboot -f`. Every cycle is checked like a Force_Reboot_Validation cycle
# (reboot_force_verify_cycle), then records systemd's
# FinishTimestampMonotonic (seconds since the kernel started) of the boot
# that followed. The last verify prints the per-cycle table and the median,
# min and max after the warm-up cycles, and FAILs when --max-boot-seconds is
# set and the median exceeds it. The cycle mechanics are in
# lib_reboot_cycle.sh.
# shellcheck disable=SC2034 # REBOOT_FORCE_* and REBOOT_CYCLE_* configure lib_reboot_cycle.sh.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
INIT_ENV=""
SEARCH="$SCRIPT_DIR"
while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH")
done
if [ -z "$INIT_ENV" ]; then
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    exit 1
fi
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_system.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_reboot_cycle.sh"

TESTNAME=Force_Reboot_Boot_Time_KPI
PHASE=verify
STATE_DIR=/var/lib/$TESTNAME
ITERATIONS=5
WARMUP=1
MAX_BOOT_SECONDS=""
AUTO=0

usage() {
    cat <<EOF
Usage: $0 [--phase arm|verify|auto] [--state-dir DIR] [--iterations N]
          [--delay S] [--boot-timeout S] [--trigger background|foreground|none]
          [--require-prev-log 0|1] [--payload-kib N] [--max-boot-seconds S]
          [--warmup N]
          [--fallback-reboot 0|1] [--help]

Destructive: reboots the target with 'reboot -f' (no service stop, no unmount).
Forced reset cycles timed to systemd boot readiness: arm, then one verify per cycle.
  --phase P            arm records state and schedules the reset; verify checks
                       the boot that followed, records its time-to-ready and arms the next cycle; auto runs verify when
                       an armed cycle is recorded, else arm (default verify)
  --state-dir DIR      persistent directory for the cycle state, the payload
                       and, on a volatile /var/log, the journal kept across
                       the reset; must not be tmpfs/ramfs (default $STATE_DIR)
  --iterations N       reset cycles to verify, more than --warmup (default $ITERATIONS)
  --delay S            seconds between arm and the reset (default 5)
  --boot-timeout S     verify waits this long for a boot id change (default 300)
  --trigger T          background: detached reset after arm exits; foreground:
                       reset after the .res file is written (standalone only,
                       a LAVA step that sends the result later loses it);
                       none: the user runs 'reboot -f' (default background)
  --require-prev-log 0|1  1 fails a cycle whose previous boot log (journal or
                       pstore console) is unavailable; 0 passes it on the
                       proven checks and names the unproven ones (default 0)
  --payload-kib N      synced payload verified after every reset (default 1024)
  --max-boot-seconds S FAIL when the median time-to-ready after a forced reset
                       exceeds S (default none, report only)
  --warmup N           leading cycles excluded from the statistics (default 1)
  --fallback-reboot 0|1  1 schedules an orderly reboot when arm, or a verify
                       with cycles left,
                       ends without scheduling reboot -f, so the next boot step
                       of a job proceeds (default 1)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --phase|--state-dir|--delay|--boot-timeout|--trigger|--require-prev-log|--payload-kib|--fallback-reboot|--iterations|--max-boot-seconds|--warmup)
            if [ "$#" -lt 2 ]; then
                test_result_init "$TESTNAME" "$SCRIPT_DIR/$TESTNAME.res" || exit 1
                test_result_finish FAIL "$1 needs a value"
            fi
            case "$1" in
                --phase) PHASE=$2 ;;
                --state-dir) STATE_DIR=$2 ;;
                --delay) REBOOT_FORCE_DELAY=$2 ;;
                --boot-timeout) REBOOT_FORCE_BOOT_TIMEOUT=$2 ;;
                --trigger) REBOOT_FORCE_TRIGGER=$2 ;;
                --require-prev-log) REBOOT_FORCE_REQUIRE_PREV_LOG=$2 ;;
                --payload-kib) REBOOT_FORCE_PAYLOAD_KIB=$2 ;;
                --fallback-reboot) REBOOT_FALLBACK=$2 ;;
                --iterations) ITERATIONS=$2 ;;
                --max-boot-seconds) MAX_BOOT_SECONDS=$2 ;;
                --warmup) WARMUP=$2 ;;
            esac
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_init "$TESTNAME" "$SCRIPT_DIR/$TESTNAME.res" || exit 1
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done

# The recorded cycle decides the phase for auto, before the result name is set.
if [ "$PHASE" = auto ]; then
    AUTO=1
    PHASE=arm
    if reboot_state_init "$STATE_DIR" && [ "$(reboot_state_get armed || true)" = 1 ]; then
        PHASE=verify
    fi
fi
RES_NAME=$TESTNAME
if [ "$PHASE" = arm ]; then
    RES_NAME="${TESTNAME}_Arm"
fi
RES_FILE="$SCRIPT_DIR/$RES_NAME.res"
test_result_init "$RES_NAME" "$RES_FILE" || exit 1
# With --phase auto the YAML sends whichever result file exists, so the
# other phase's file of an earlier run is removed.
if [ "$AUTO" = 1 ]; then
    case "$RES_NAME" in
        *_Arm) rm -f "$SCRIPT_DIR/$TESTNAME.res" ;;
        *) rm -f "$SCRIPT_DIR/${TESTNAME}_Arm.res" ;;
    esac
fi
REBOOT_FORCE_PHASE=$PHASE

reboot_phase_valid "$PHASE" || reboot_cycle_finish FAIL "--phase must be arm, verify or auto, got '$PHASE'"
for opt in "DELAY:$REBOOT_FORCE_DELAY" "BOOT_TIMEOUT:$REBOOT_FORCE_BOOT_TIMEOUT" "PAYLOAD_KIB:$REBOOT_FORCE_PAYLOAD_KIB" "ITERATIONS:$ITERATIONS" "WARMUP:$WARMUP"; do
    if ! is_unsigned_number "${opt#*:}"; then
        reboot_cycle_finish FAIL "${opt%%:*} must be an unsigned integer, got '${opt#*:}'"
    fi
done
if [ "$REBOOT_FORCE_PAYLOAD_KIB" -lt 1 ]; then
    reboot_cycle_finish FAIL "--payload-kib must be at least 1"
fi
if [ "$ITERATIONS" -le "$WARMUP" ]; then
    reboot_cycle_finish FAIL "KPI configuration invalid: --iterations $ITERATIONS must be greater than --warmup $WARMUP"
fi
if [ -n "$MAX_BOOT_SECONDS" ] && ! is_unsigned_number "$MAX_BOOT_SECONDS"; then
    reboot_cycle_finish FAIL "--max-boot-seconds must be an unsigned integer, got '$MAX_BOOT_SECONDS'"
fi
case "$REBOOT_FALLBACK" in
    0|1) ;;
    *) reboot_cycle_finish FAIL "--fallback-reboot must be 0 or 1, got '$REBOOT_FALLBACK'" ;;
esac
case "$REBOOT_FORCE_TRIGGER" in
    background|foreground|none) ;;
    *) reboot_cycle_finish FAIL "--trigger must be background, foreground or none, got '$REBOOT_FORCE_TRIGGER'" ;;
esac
case "$REBOOT_FORCE_REQUIRE_PREV_LOG" in
    0|1) ;;
    *) reboot_cycle_finish FAIL "--require-prev-log must be 0 or 1, got '$REBOOT_FORCE_REQUIRE_PREV_LOG'" ;;
esac
case "$STATE_DIR" in
    /*) ;;
    *) reboot_cycle_finish FAIL "--state-dir must be an absolute path, got '$STATE_DIR'" ;;
esac

# The options are valid: an arm that ends without its forced reset reboots
# for the job's next boot step. With trigger none the user resets the
# target, so there is no fallback.
if [ "$PHASE" = arm ] && [ "$REBOOT_FORCE_TRIGGER" != none ]; then
    REBOOT_CYCLE_RESET_EXPECTED=1
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed cat head wc tr yes find sort; then
    reboot_cycle_finish SKIP "Image-provided utilities for the forced reboot check are unavailable (awk grep sed cat head wc tr yes find sort)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    reboot_cycle_finish FAIL "Cannot create evidence under CWD=$PWD"
REBOOT_CYCLE_OUT_DIR=$OUT_DIR
log_info "Evidence: $OUT_DIR"
# Settle the wall clock once before the first measurement (RTC, then the
# kernel build time, then a running time sync); durations stay on the
# monotonic clock, since the wall clock can still step at NTP sync.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true
log_info "phase=$PHASE state_dir=$STATE_DIR iterations=$ITERATIONS delay=${REBOOT_FORCE_DELAY}s boot_timeout=${REBOOT_FORCE_BOOT_TIMEOUT}s trigger=$REBOOT_FORCE_TRIGGER require_prev_log=$REBOOT_FORCE_REQUIRE_PREV_LOG payload=${REBOOT_FORCE_PAYLOAD_KIB}KiB warmup=$WARMUP max_boot_seconds=${MAX_BOOT_SECONDS:-none}"

if [ "$(id -u 2>/dev/null)" != 0 ]; then
    reboot_cycle_finish SKIP "reboot -f and the persistent state directory need root"
fi
# The state directory must survive the reset: it holds the cycle state, the
# payload and, on a volatile /var/log, the journal of the armed boot.
reboot_force_storage "$STATE_DIR" || reboot_cycle_finish FAIL "$REBOOT_REASON"
# From here the state is kept, so a stopped arm also records the verify
# steps left for the later verifies.
if [ "$REBOOT_CYCLE_RESET_EXPECTED" = 1 ]; then
    REBOOT_CYCLE_LEFT=$ITERATIONS
    REBOOT_CYCLE_STOPPED="arm of cycle 1/$ITERATIONS"
fi

# shellcheck disable=SC2034 # Run by test_result_finalize.
TEST_RESULT_CLEANUP=reboot_force_cleanup
trap reboot_force_cleanup 0
trap 'test_result_finish FAIL "$TESTNAME was interrupted"' HUP INT TERM
if pstore_state=$(reboot_pstore_mount); then
    [ "$pstore_state" = mounted ] && REBOOT_FORCE_PSTORE_MOUNTED=1
fi

if [ "$PHASE" = arm ]; then
    if [ "$(reboot_state_get armed || true)" = 1 ]; then
        log_warn "Discarding an armed cycle from an earlier run (boot_id=$(reboot_state_get pre_boot_id || true)); arm starts a new run"
    fi
    if ! command -v systemctl >/dev/null 2>&1; then
        reboot_cycle_finish SKIP "The KPI reads systemd's FinishTimestampMonotonic, and systemctl is not available, no forced reset was issued"
    fi
    : >"$REBOOT_FORCE_HISTORY"
    rm -f "$REBOOT_FORCE_KPI_FILE" "$REBOOT_FORCE_UNPROVEN"
    reboot_force_arm 1 "$ITERATIONS" "$TESTNAME"
    if [ "$REBOOT_FORCE_TRIGGER" = foreground ]; then
        reboot_force_foreground_reset "Armed cycle 1/$ITERATIONS, reboot -f follows in ${REBOOT_FORCE_DELAY}s"
    fi
    reboot_cycle_finish PASS "Armed cycle 1/$ITERATIONS: reboot -f is scheduled (trigger=$REBOOT_FORCE_TRIGGER), rerun with --phase verify after the target is back"
fi

# verify
if [ "$(reboot_state_get armed || true)" != 1 ]; then
    reboot_force_unarmed
fi
CYCLE=$(reboot_state_get cycle || true)
TOTAL=$(reboot_state_get total || true)
if ! is_unsigned_number "${CYCLE:-}" || ! is_unsigned_number "${TOTAL:-}"; then
    reboot_cycle_finish FAIL "Cycle state has an invalid cycle '${CYCLE:-}' or total '${TOTAL:-}', see $REBOOT_STATE_FILE"
fi
if ! reboot_force_verify_cycle "$CYCLE" "$TOTAL" || [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
    reboot_force_stop "$CYCLE" "$TOTAL"
    reboot_cycle_finish FAIL
fi
# Time to readiness of the boot that followed this cycle's reset.
if ! READY=$(reboot_boot_ready_seconds 120); then
    log_fail "KPI: $REBOOT_REASON"
    reboot_force_stop "$CYCLE" "$TOTAL"
    reboot_cycle_finish FAIL "KPI measurement invalid for cycle $CYCLE/$TOTAL: $REBOOT_REASON"
fi
printf '%s %s\n' "$CYCLE" "$READY" >>"$REBOOT_FORCE_KPI_FILE"
log_info "KPI sample cycle $CYCLE: time-to-ready ${READY}s (systemd FinishTimestampMonotonic)"
if [ "$CYCLE" -lt "$TOTAL" ]; then
    NEXT=$((CYCLE + 1))
    log_info "Cycle $CYCLE/$TOTAL verified, arming cycle $NEXT/$TOTAL"
    # From here the cleanup is the one of an arm phase: it keeps the probe
    # and journal unit of a scheduled reset for the next verify.
    REBOOT_FORCE_PHASE=arm
    if [ "$REBOOT_FORCE_TRIGGER" != none ]; then
        REBOOT_CYCLE_RESET_EXPECTED=1
        REBOOT_CYCLE_LEFT=$((TOTAL - CYCLE))
        REBOOT_CYCLE_STOPPED="arm of cycle $NEXT/$TOTAL"
    fi
    reboot_force_arm "$NEXT" "$TOTAL" "$TESTNAME"
    if [ "$REBOOT_FORCE_TRIGGER" = foreground ]; then
        reboot_force_foreground_reset "Cycle $CYCLE/$TOTAL verified, cycle $NEXT armed, reboot -f follows in ${REBOOT_FORCE_DELAY}s"
    fi
    reboot_cycle_finish PASS "Cycle $CYCLE/$TOTAL verified, cycle $NEXT armed (trigger=$REBOOT_FORCE_TRIGGER), rerun verify after the next boot"
fi
rm -f "$REBOOT_FORCE_HISTORY"
if [ -s "$REBOOT_FORCE_UNPROVEN" ]; then
    log_file_with_label "unproven per cycle" "$REBOOT_FORCE_UNPROVEN" 64
fi
UNPROVEN_NOTE=$(reboot_force_unproven_note)

# The per-cycle table and the statistics after the warm-up.
cp "$REBOOT_FORCE_KPI_FILE" "$OUT_DIR/kpi-samples.txt" 2>/dev/null || true
log_info "KPI table (workload: forced reset then boot to systemd finish; unit: seconds since kernel start; warm-up cycles excluded: $WARMUP)"
awk -v w="$WARMUP" '{ printf "  cycle=%s time_to_ready_s=%s %s\n", $1, $2, ($1 <= w ? "(warm-up)" : "") }' "$REBOOT_FORCE_KPI_FILE"
awk -v w="$WARMUP" '$1 > w { print $2 }' "$REBOOT_FORCE_KPI_FILE" >"$OUT_DIR/kpi-measured.txt"
rm -f "$REBOOT_FORCE_KPI_FILE"
if ! STATS=$(numeric_min_median_max "$OUT_DIR/kpi-measured.txt"); then
    reboot_cycle_finish FAIL "KPI measurement invalid: no sample after the $WARMUP warm-up cycles, use --iterations greater than --warmup"
fi
read -r N MIN MED MAX <<EOS
$STATS
EOS
log_info "KPI time_to_ready_s samples=$N median=$MED min=$MIN max=$MAX goal=${MAX_BOOT_SECONDS:-none}"
printf 'median_s=%s min_s=%s max_s=%s samples=%s\n' "$MED" "$MIN" "$MAX" "$N" >"$OUT_DIR/kpi-summary.txt"
if [ -n "$MAX_BOOT_SECONDS" ]; then
    if awk -v m="$MED" -v g="$MAX_BOOT_SECONDS" 'BEGIN { exit !(m > g) }'; then
        reboot_cycle_finish FAIL "KPI goal missed: median time-to-ready ${MED}s exceeds ${MAX_BOOT_SECONDS}s (min=$MIN max=$MAX samples=$N)$UNPROVEN_NOTE"
    fi
    log_info "KPI goal met: median ${MED}s <= ${MAX_BOOT_SECONDS}s"
fi
reboot_cycle_finish PASS "All $TOTAL forced reboot cycles verified, time-to-ready median=${MED}s min=${MIN}s max=${MAX}s over $N samples$UNPROVEN_NOTE"
