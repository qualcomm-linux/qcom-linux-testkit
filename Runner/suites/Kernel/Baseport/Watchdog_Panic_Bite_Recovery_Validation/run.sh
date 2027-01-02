#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate full system recovery after an APPS hardware watchdog bite that a
# hung kernel causes: with crash dumps and the panic restart off
# (kernel.panic=0), a sysrq panic stops the kernel and with it the systemd
# watchdog feeder, the watchdog bites and resets the SoC, and the next boot
# must report the bite and bring every remote processor that ran before back
# to a working state.
#
# Three phases share one state directory. --phase arm records the watchdog and
# the subsystems, makes systemd the feeder, switches download_mode and kdump
# off, sets kernel.panic=0 and records the panic. Its result is published by
# the next YAML step, then --phase trigger panics after --delay seconds, timed
# by wdtbite_trigger_pending so that the job's next boot step sees the new
# boot. --phase verify runs in the next boot.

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

TESTNAME="Watchdog_Panic_Bite_Recovery_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
# The trigger phase runs after the arm result was published and must not
# replace it, so it keeps its own result file.
case " $* " in
    *" --phase trigger "*) RES_FILE="$SCRIPT_DIR/$TESTNAME-trigger.res" ;;
esac
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

PHASE=arm
STATE_DIR="$PWD/results/$TESTNAME/state"
WATCHDOG=auto
ALLOW_SDI=0
FEEDER_SECONDS=30
RECOVERY_TIMEOUT=180
ARMED=0
PSTORE_MOUNTED=0

usage() {
    cat <<EOF
Usage: $0 [--phase arm|trigger|verify] [--state-dir DIR] [--delay SECONDS]
          [--watchdog auto|watchdogN] [--feeder-seconds SECONDS]
          [--allow-sdi 0|1] [--recovery-timeout SECONDS]
          [--fallback-reboot 0|1] [--help]

  --phase             arm prepares the panic, trigger stops the kernel with it
                      so the watchdog bites, verify checks the next boot
                      (default $PHASE).
  --state-dir         State shared by both phases; it must survive the reset
                      (default \$PWD/results/$TESTNAME/state).
  --delay             Seconds between the start of --phase trigger and the
                      panic
                      (default $REBOOT_DELAY).
  --watchdog          Watchdog to bite: auto picks the only one or the one
                      systemd holds (default $WATCHDOG).
  --feeder-seconds    RuntimeWatchdogSec set for this boot when systemd does
                      not feed the watchdog yet (default $FEEDER_SECONDS).
  --allow-sdi         1 bites even when SDI stays at the firmware default,
                      which can leave the target in RAM dump mode
                      (default $ALLOW_SDI).
  --recovery-timeout  Seconds the verify phase waits for every subsystem to
                      come back (default $RECOVERY_TIMEOUT).
  --fallback-reboot   1 reboots the target when arm does not trigger the
                      bite, so a job waiting for the next boot proceeds
                      (default $REBOOT_FALLBACK).

DESTRUCTIVE: the trigger phase hangs the kernel until the watchdog resets
the SoC. Run --phase arm, then --phase trigger, wait for the target to boot
again, then run --phase verify from the same directory.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --phase|--state-dir|--delay|--watchdog|--feeder-seconds|--allow-sdi|--recovery-timeout|--fallback-reboot)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --phase) PHASE=$2 ;;
                --state-dir) STATE_DIR=$2 ;;
                --delay) REBOOT_DELAY=$2 ;;
                --watchdog) WATCHDOG=$2 ;;
                --feeder-seconds) FEEDER_SECONDS=$2 ;;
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
for opt in "delay:$REBOOT_DELAY" "feeder-seconds:$FEEDER_SECONDS" "recovery-timeout:$RECOVERY_TIMEOUT"; do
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
log_info "Phase $PHASE, evidence $OUT_DIR, state $REBOOT_STATE_DIR"
log_info "Target: $(uname -r) on $(tr -d '\000' </proc/device-tree/model 2>/dev/null || printf 'unknown model')"

# cleanup
# Undo the arm changes when no bite was scheduled (wdtbite_arm_undo,
# reboot_arm_cleanup), delete the UEFI variable probe in the verify phase,
# and unmount a pstore mounted by this run.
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
        wdtbite_arm_finish SKIP "Hanging the kernel for a watchdog bite needs root" "$TRIGGER_LOG"
    fi
    if [ ! -w /proc/sysrq-trigger ]; then
        wdtbite_arm_finish SKIP "/proc/sysrq-trigger is not writable (CONFIG_MAGIC_SYSRQ=$(kernel_config_state_text CONFIG_MAGIC_SYSRQ)), the kernel cannot be stopped by a panic" "$TRIGGER_LOG"
    fi
    wdtbite_select_watchdog "$WATCHDOG"
    case $? in
        0) ;;
        2) wdtbite_arm_finish SKIP "$WDTBITE_REASON" "$TRIGGER_LOG" ;;
        *) wdtbite_arm_finish FAIL "$WDTBITE_REASON" "$TRIGGER_LOG" ;;
    esac
    wdtbite_systemd_feeder "$WDTBITE_DIR" "$WDTBITE_NODE" "$FEEDER_SECONDS"
    case $? in
        0) ;;
        2) wdtbite_arm_finish SKIP "$WDTBITE_REASON" "$TRIGGER_LOG" ;;
        *) wdtbite_arm_finish FAIL "$WDTBITE_REASON" "$TRIGGER_LOG" ;;
    esac
    wdtbite_pstore_arm "$OUT_DIR"
    wdtbite_arm_prepare "$OUT_DIR" "$ALLOW_SDI" - 1
    case $? in
        0) ;;
        2) wdtbite_arm_finish SKIP "$WDTBITE_REASON" "$TRIGGER_LOG" ;;
        *) wdtbite_arm_finish FAIL "$WDTBITE_REASON" "$TRIGGER_LOG" ;;
    esac
    record=$(reboot_state_get wdt_record || true)
    timeout=$(watchdog_record_field "$record" timeout || true)
    pretimeout=$(watchdog_record_field "$record" pretimeout || true)
    is_unsigned_number "$pretimeout" || pretimeout=0
    if ! is_unsigned_number "$timeout" || [ "$timeout" -eq 0 ]; then
        wdtbite_arm_finish FAIL "${WDTBITE_DIR##*/} reports no usable timeout ('$timeout')" "$TRIGGER_LOG"
    fi
    # systemd pings every (timeout - pretimeout) / 2 seconds, so the bite
    # comes between timeout minus that interval and timeout after the panic.
    min_bite=$((timeout - (timeout - pretimeout) / 2))
    reboot_state_set min_bite "$min_bite"
    log_info "Expected: sysrq panic, no 'Rebooting in' (kernel.panic=0), no bark (interrupts are off), bite ${min_bite}..${timeout}s after the panic"
    if ! wdtbite_arm_pending panic "$REBOOT_DELAY"; then
        wdtbite_arm_finish FAIL "Cannot record the pending panic in $REBOOT_STATE_FILE" "$TRIGGER_LOG"
    fi
    ARMED=1
    wdtbite_arm_finish PASS "Armed: ${WDTBITE_DIR##*/} fed by systemd (timeout ${timeout}s), download_mode off (SDI $(reboot_state_get sdi_state || printf 'n/a')), kernel.panic=0, --phase trigger panics ${REBOOT_DELAY}s after it starts; run --phase verify after the watchdog reset" "$TRIGGER_LOG"
fi

# Verify phase.
reboot_verify_start "the watchdog bite" "the panic did not happen or"
wdtbite_verify_trigger || true
ensure_reasonable_clock || true
wait_for_time_sync 60 || true
wdtbite_verify_watchdog 60 || true
wdtbite_verify_cardreset
if wdtbite_armed_log "$OUT_DIR/armed-boot-kernel.log" >/dev/null; then
    log_info "Last kernel lines of the armed boot in the journal (the panic itself is normally not written):"
    tail -n 5 "$OUT_DIR/armed-boot-kernel.log" | sed 's/^/    /'
fi
wdtbite_pstore_check "$OUT_DIR" "sysrq triggered crash" "Rebooting in"
wdtbite_verify_reset_time "$(reboot_state_get min_bite || printf '0')"
wdtbite_verify_recovery "$OUT_DIR" "$RECOVERY_TIMEOUT"
test_result_finish
