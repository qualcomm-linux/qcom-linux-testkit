#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Force_Reboot_Validation: phased check of one unclean `reboot -f`.
# arm    records the boot id, a kernel log marker in a journal kept across
#        the reset (reboot_mark_boot binds it below the state directory when
#        /var/log is volatile), the pstore backend and a synced payload, then
#        schedules `reboot -f` (no orderly service stop).
# verify requires a new boot id within a timeout, an intact payload, no
#        filesystem error in the new boot and no pstore crash record of the
#        armed boot, then reads the armed boot's log after the marker from
#        the journal, or from a pstore console record holding the marker, and
#        requires no orderly stop sequence and no kernel oops in it. When no
#        such log exists the cycle passes on its proven checks and the result
#        names the unproven ones.
# The cycle mechanics are in lib_reboot_cycle.sh (reboot_force_*).
# Force_Reboot_Stability repeats the cycle and Force_Reboot_Boot_Time_KPI
# measures the time to boot readiness after it.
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

TESTNAME=Force_Reboot_Validation
PHASE=verify
STATE_DIR=/var/lib/$TESTNAME
ITERATIONS=1
AUTO=0

usage() {
    cat <<EOF
Usage: $0 [--phase arm|verify|auto] [--state-dir DIR]
          [--delay S] [--boot-timeout S] [--trigger background|foreground|none]
          [--require-prev-log 0|1] [--payload-kib N]
          [--fallback-reboot 0|1] [--help]

Destructive: reboots the target with 'reboot -f' (no service stop, no unmount).
One forced reset cycle: arm, the reset, then verify.
  --phase P            arm records state and schedules the reset; verify checks
                       the boot that followed; auto runs verify when
                       an armed cycle is recorded, else arm (default verify)
  --state-dir DIR      persistent directory for the cycle state, the payload
                       and, on a volatile /var/log, the journal kept across
                       the reset; must not be tmpfs/ramfs (default $STATE_DIR)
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
  --fallback-reboot 0|1  1 schedules an orderly reboot when arm
                       ends without scheduling reboot -f, so the next boot step
                       of a job proceeds (default 1)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --phase|--state-dir|--delay|--boot-timeout|--trigger|--require-prev-log|--payload-kib|--fallback-reboot)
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
for opt in "DELAY:$REBOOT_FORCE_DELAY" "BOOT_TIMEOUT:$REBOOT_FORCE_BOOT_TIMEOUT" "PAYLOAD_KIB:$REBOOT_FORCE_PAYLOAD_KIB"; do
    if ! is_unsigned_number "${opt#*:}"; then
        reboot_cycle_finish FAIL "${opt%%:*} must be an unsigned integer, got '${opt#*:}'"
    fi
done
if [ "$REBOOT_FORCE_PAYLOAD_KIB" -lt 1 ]; then
    reboot_cycle_finish FAIL "--payload-kib must be at least 1"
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
log_info "phase=$PHASE state_dir=$STATE_DIR delay=${REBOOT_FORCE_DELAY}s boot_timeout=${REBOOT_FORCE_BOOT_TIMEOUT}s trigger=$REBOOT_FORCE_TRIGGER require_prev_log=$REBOOT_FORCE_REQUIRE_PREV_LOG payload=${REBOOT_FORCE_PAYLOAD_KIB}KiB"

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
if [ -s "$REBOOT_FORCE_UNPROVEN" ]; then
    log_file_with_label "unproven per cycle" "$REBOOT_FORCE_UNPROVEN" 64
fi
UNPROVEN_NOTE=$(reboot_force_unproven_note)
rm -f "$REBOOT_FORCE_HISTORY"
if [ -n "$UNPROVEN_NOTE" ]; then
    reboot_cycle_finish PASS "The forced reboot is verified: new boot id, intact payload, no filesystem error, no pstore crash record$UNPROVEN_NOTE"
fi
reboot_cycle_finish PASS "The forced reboot is verified: new boot id, intact payload, no filesystem error, no pstore crash record, no orderly stop and no oops in the previous boot log"
