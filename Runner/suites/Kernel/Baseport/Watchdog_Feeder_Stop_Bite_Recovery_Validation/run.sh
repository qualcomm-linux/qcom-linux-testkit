#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate full system recovery after an APPS hardware watchdog bite while
# the kernel is healthy: the test takes the watchdog from systemd, opens it,
# pings it once and closes it without the magic character, so the kernel
# logs "watchdog did not stop!" and leaves it running unfed. With the noop
# pretimeout governor the bark is only logged and the bite resets the SoC;
# with the panic governor the bark panics (kernel.panic=0) and the bite
# follows pretimeout seconds later. The next boot must report the bite and
# bring every remote processor that ran before back to a working state.
#
# Three phases share one state directory. --phase arm records the watchdog and
# the subsystems, switches download_mode and kdump off, selects the governor,
# has systemd release the watchdog and records the feeder stop. Its result is
# published by the next YAML step, then --phase trigger opens and closes the
# watchdog after --delay seconds, timed by wdtbite_trigger_pending so that the
# job's next boot step sees the new boot. --phase verify runs in the next
# boot.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_crashdump.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_watchdog_bite.sh"

TESTNAME="Watchdog_Feeder_Stop_Bite_Recovery_Validation"
GOVERNOR=noop
PHASE=arm
WATCHDOG=auto
ALLOW_SDI=0
RECOVERY_TIMEOUT=180
ARMED=0
PSTORE_MOUNTED=0

usage() {
    cat <<EOF
Usage: $0 [--phase arm|trigger|verify] [--state-dir DIR] [--delay SECONDS]
          [--governor noop|panic] [--watchdog auto|watchdogN]
          [--allow-sdi 0|1] [--recovery-timeout SECONDS]
          [--fallback-reboot 0|1] [--help]

  --phase             arm prepares the feeder stop, trigger stops feeding
                      the watchdog so it bites, verify checks the next boot
                      (default $PHASE).
  --state-dir         State shared by both phases; it must survive the reset
                      (default \$PWD/results/<result name>/state).
  --delay             Seconds between the start of --phase trigger and the
                      feeder stop
                      (default $REBOOT_DELAY).
  --governor          Pretimeout governor at the bark: noop logs it, panic
                      panics with kernel.panic=0 (default $GOVERNOR). The
                      panic result is named ${TESTNAME}_Panic_Governor.
  --watchdog          Watchdog to bite: auto picks the only one or the one
                      systemd holds (default $WATCHDOG).
  --allow-sdi         1 bites even when SDI stays at the firmware default,
                      which can leave the target in RAM dump mode
                      (default $ALLOW_SDI).
  --recovery-timeout  Seconds the verify phase waits for every subsystem to
                      come back (default $RECOVERY_TIMEOUT).
  --fallback-reboot   1 reboots the target when arm does not trigger the
                      bite, so a job waiting for the next boot proceeds
                      (default $REBOOT_FALLBACK).

DESTRUCTIVE: the watchdog resets the SoC. Run --phase arm, then
--phase trigger, wait for the target to boot again, then run --phase verify
from the same directory.
EOF
}

# The governor names the result, so it is read before the result is opened.
prev=""
for arg in "$@"; do
    [ "$prev" != --governor ] || GOVERNOR=$arg
    prev=$arg
done
[ "$GOVERNOR" != panic ] || TESTNAME="${TESTNAME}_Panic_Governor"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
# The trigger phase runs after the arm result was published and must not
# replace it, so it keeps its own result file.
case " $* " in
    *" --phase trigger "*) RES_FILE="$SCRIPT_DIR/$TESTNAME-trigger.res" ;;
esac
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
STATE_DIR="$PWD/results/$TESTNAME/state"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --phase|--state-dir|--delay|--governor|--watchdog|--allow-sdi|--recovery-timeout|--fallback-reboot)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --phase) PHASE=$2 ;;
                --state-dir) STATE_DIR=$2 ;;
                --delay) REBOOT_DELAY=$2 ;;
                --governor) GOVERNOR=$2 ;;
                --watchdog) WATCHDOG=$2 ;;
                --allow-sdi) ALLOW_SDI=$2 ;;
                --recovery-timeout) RECOVERY_TIMEOUT=$2 ;;
                --fallback-reboot) REBOOT_FALLBACK=$2 ;;
            esac
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
case "$PHASE" in
    arm|trigger|verify) ;;
    *) test_result_finish FAIL "--phase must be arm, trigger or verify, got '$PHASE'" ;;
esac
case "$GOVERNOR" in
    noop|panic) ;;
    *) test_result_finish FAIL "--governor must be noop or panic, got '$GOVERNOR'" ;;
esac
for opt in "delay:$REBOOT_DELAY" "recovery-timeout:$RECOVERY_TIMEOUT"; do
    case "${opt#*:}" in
        ''|0|*[!0-9]*) test_result_finish FAIL "--${opt%%:*} must be a positive number of seconds, got '${opt#*:}'" ;;
    esac
done
for opt in "allow-sdi:$ALLOW_SDI" "fallback-reboot:$REBOOT_FALLBACK"; do
    case "${opt#*:}" in
        0|1) ;;
        *) test_result_finish FAIL "--${opt%%:*} must be 0 or 1, got '${opt#*:}'" ;;
    esac
done

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr grep head cat dmesg find sort wc; then
    test_result_finish SKIP "Image-provided utilities for watchdog bite recovery validation are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
reboot_state_init "$STATE_DIR" || test_result_finish FAIL "Cannot use state directory $STATE_DIR"
log_info "Phase $PHASE, governor $GOVERNOR, evidence $OUT_DIR, state $REBOOT_STATE_DIR"
log_info "Target: $(uname -r) on $(tr -d '\000' </proc/device-tree/model 2>/dev/null || printf 'unknown model')"

# cleanup
# Undo the arm changes when no bite was scheduled, including handing the
# watchdog back to systemd (wdtbite_arm_undo, reboot_arm_cleanup), delete
# the UEFI variable probe in the verify phase, and unmount a pstore mounted
# by this run.
cleanup() {
    cleanup_rc=0
    if [ "$PHASE" = arm ] && [ "$ARMED" -eq 0 ]; then
        wdtbite_arm_undo "$OUT_DIR" || cleanup_rc=1
        reboot_arm_cleanup "$OUT_DIR"
        ARMED=1
    fi
    [ "$PHASE" != verify ] || reboot_efi_probe_remove "$OUT_DIR" || true
    if [ "$PSTORE_MOUNTED" -eq 1 ]; then
        umount /sys/fs/pstore 2>/dev/null || log_warn "Could not unmount the pstore mounted by this test"
        PSTORE_MOUNTED=0
    fi
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Watchdog bite recovery validation interrupted"' HUP INT TERM

if [ "$PHASE" = trigger ]; then
    ARMED=1
    wdtbite_trigger_pending "$OUT_DIR/trigger.log"
    case $? in
        0)
            log_info "$WDTBITE_REASON"
            exit 0
            ;;
        2)
            log_info "$WDTBITE_REASON, nothing to trigger"
            exit 0
            ;;
    esac
    test_result_finish FAIL "$WDTBITE_REASON"
fi

if pstore_state=$(reboot_pstore_mount); then
    [ "$pstore_state" = mounted ] && PSTORE_MOUNTED=1
else
    log_warn "pstore is not mounted at /sys/fs/pstore and could not be mounted"
fi

if [ "$PHASE" = arm ]; then
    TRIGGER_LOG="$OUT_DIR/trigger.log"
    reboot_state_reset || test_result_finish FAIL "Cannot write $REBOOT_STATE_FILE"
    if [ "$(id -u)" -ne 0 ]; then
        wdtbite_arm_finish SKIP "Taking the watchdog from systemd needs root" "$TRIGGER_LOG"
    fi
    wdtbite_select_watchdog "$WATCHDOG"
    case $? in
        0) ;;
        2) wdtbite_arm_finish SKIP "$WDTBITE_REASON" "$TRIGGER_LOG" ;;
        *) wdtbite_arm_finish FAIL "$WDTBITE_REASON" "$TRIGGER_LOG" ;;
    esac
    pretimeout=0
    [ ! -e "$WDTBITE_DIR/pretimeout" ] || pretimeout=$(kernel_attribute_value "$WDTBITE_DIR/pretimeout" 2>/dev/null)
    is_unsigned_number "$pretimeout" || pretimeout=0
    if [ "$GOVERNOR" = panic ] && { [ "$pretimeout" -eq 0 ] || [ ! -e "$WDTBITE_DIR/pretimeout_governor" ]; }; then
        wdtbite_arm_finish SKIP "${WDTBITE_DIR##*/} has no pretimeout (pretimeout=$pretimeout, options=$(kernel_attribute_value "$WDTBITE_DIR/options" 2>/dev/null), no bark interrupt or governor), so no bark can panic before the bite" "$TRIGGER_LOG"
    fi
    if [ "$(kernel_attribute_value "$WDTBITE_DIR/nowayout" 2>/dev/null)" = 1 ]; then
        wdtbite_arm_finish SKIP "${WDTBITE_DIR##*/} has nowayout=1: once systemd closes it, it keeps running unfed until the trigger" "$TRIGGER_LOG"
    fi
    wdtbite_pstore_arm "$OUT_DIR"
    panic_arg=0
    [ "$GOVERNOR" != panic ] || panic_arg=1
    wdtbite_arm_prepare "$OUT_DIR" "$ALLOW_SDI" "$GOVERNOR" "$panic_arg"
    case $? in
        0) ;;
        2) wdtbite_arm_finish SKIP "$WDTBITE_REASON" "$TRIGGER_LOG" ;;
        *) wdtbite_arm_finish FAIL "$WDTBITE_REASON" "$TRIGGER_LOG" ;;
    esac
    if watchdog_dev_holders "${WDTBITE_DIR##*/}" "$WDTBITE_NODE" >/dev/null 2>&1; then
        watchdog_systemd_release "$WDTBITE_DIR" "$WDTBITE_NODE" "$OUT_DIR/systemd"
        case $? in
            0) ;;
            2) wdtbite_arm_finish SKIP "${WDTBITE_DIR##*/} cannot be taken over (FF04): $WATCHDOG_SYSTEMD_REASON" "$TRIGGER_LOG" ;;
            *) wdtbite_arm_finish FAIL "${WDTBITE_DIR##*/} could not be taken from systemd: $WATCHDOG_SYSTEMD_REASON" "$TRIGGER_LOG" ;;
        esac
    else
        log_info "Nobody holds $WDTBITE_NODE, the trigger opens it directly"
    fi
    timeout=$(kernel_attribute_value "$WDTBITE_DIR/timeout" 2>/dev/null) || timeout=""
    if ! is_unsigned_number "$timeout" || [ "$timeout" -eq 0 ]; then
        wdtbite_arm_finish FAIL "${WDTBITE_DIR##*/} reports no usable timeout ('$timeout')" "$TRIGGER_LOG"
    fi
    reboot_state_set stop_timeout "$timeout"
    reboot_state_set stop_pretimeout "$pretimeout"
    # The close without the magic character pings once more, so the bark
    # comes timeout - pretimeout and the bite timeout seconds after it; the
    # wall clock counts whole seconds.
    reboot_state_set min_bite "$((timeout - 1))"
    if [ "$pretimeout" -gt 0 ]; then
        log_info "Expected: 'watchdog did not stop!' at the close, the bark ('pretimeout event', governor $GOVERNOR) $((timeout - pretimeout))s and the bite ${timeout}s after it"
    else
        log_info "Expected: 'watchdog did not stop!' at the close and the bite ${timeout}s after it, no bark (no pretimeout)"
    fi
    if ! wdtbite_arm_pending feeder-stop "$REBOOT_DELAY" "$WDTBITE_NODE" "$timeout"; then
        wdtbite_arm_finish FAIL "Cannot record the pending feeder stop in $REBOOT_STATE_FILE" "$TRIGGER_LOG"
    fi
    ARMED=1
    wdtbite_arm_finish PASS "Armed: ${WDTBITE_DIR##*/} released by systemd (timeout ${timeout}s, pretimeout ${pretimeout}s, governor $GOVERNOR), download_mode off (SDI $(reboot_state_get sdi_state || printf 'n/a')); --phase trigger opens and closes it without the magic character ${REBOOT_DELAY}s after it starts; run --phase verify after the watchdog reset" "$TRIGGER_LOG"
fi

# Verify phase.
reboot_verify_start "the watchdog bite" "the feeder stop did not happen or"
wdtbite_verify_trigger || true
ensure_reasonable_clock || true
wait_for_time_sync 60 || true
wdtbite_verify_watchdog 60 || true
wdtbite_verify_cardreset
stop_pretimeout=$(reboot_state_get stop_pretimeout || printf '0')
is_unsigned_number "$stop_pretimeout" || stop_pretimeout=0
if [ "$GOVERNOR" = panic ]; then
    wdtbite_journal_expect "$OUT_DIR" "watchdog did not stop!"
    wdtbite_pstore_check "$OUT_DIR" "watchdog pretimeout event" "Rebooting in" "sysrq triggered crash"
elif [ "$stop_pretimeout" -gt 0 ]; then
    wdtbite_journal_expect "$OUT_DIR" "watchdog did not stop!" "pretimeout event" "!Kernel panic"
    wdtbite_pstore_check "$OUT_DIR" -
else
    wdtbite_journal_expect "$OUT_DIR" "watchdog did not stop!" "!Kernel panic"
    wdtbite_pstore_check "$OUT_DIR" -
fi
wdtbite_verify_reset_time "$(reboot_state_get min_bite || printf '0')"
wdtbite_verify_recovery "$OUT_DIR" "$RECOVERY_TIMEOUT"
test_result_finish
