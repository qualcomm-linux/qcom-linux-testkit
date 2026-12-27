#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Stability of the full system recovery after APPS hardware watchdog bites:
# CYCLES times in a row, with crash dumps and the panic restart off, a sysrq
# panic stops the kernel and the systemd feeder, the watchdog bites and
# resets the SoC, and every next boot must report the bite and bring every
# remote processor that ran before back to a working state. From the second
# cycle on, the boot is also compared with the first cycle's baseline, so a
# remote processor, service or unit lost a little per cycle fails as well.
#
# --phase arm arms cycle 1 like Watchdog_Panic_Bite_Recovery_Validation.
# Each --phase verify judges the cycle that bit last and, while cycles
# remain and that cycle passed, arms the next one before it returns. After
# every arm and verify result is published, the next YAML step runs
# --phase trigger, which panics when a cycle is armed and reboots when
# cycling stopped early, timed by wdtbite_trigger_pending so that the job's
# next boot step sees the new boot. Every cycle keeps its own state in
# <state-dir>/cycle-<k>.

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

TESTNAME="Watchdog_Bite_Recovery_Stability"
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
CYCLES=5
ARMED=0
PSTORE_MOUNTED=0
CYCLE=0
ARM_STARTED=0

usage() {
    cat <<EOT
Usage: $0 [--phase arm|trigger|verify] [--cycles N] [--state-dir DIR] [--delay SECONDS]
          [--watchdog auto|watchdogN] [--feeder-seconds SECONDS]
          [--allow-sdi 0|1] [--recovery-timeout SECONDS]
          [--fallback-reboot 0|1] [--help]

  --phase             arm arms cycle 1; verify judges the cycle that bit last
                      and arms the next one while cycles remain; trigger,
                      run after each of them, panics for the armed cycle
                      (default $PHASE).
  --cycles            Watchdog bites in a row, 1..20 (default $CYCLES). The arm
                      phase stores it; verify uses the stored value.
  --state-dir         State shared by all phases; it must survive the resets
                      (default \$PWD/results/$TESTNAME/state).
  --delay             Seconds between the start of --phase trigger and the
                      panic
                      (default $REBOOT_DELAY).
  --watchdog          Watchdog to bite: auto picks the only one or the one
                      systemd holds (default $WATCHDOG).
  --feeder-seconds    RuntimeWatchdogSec set for an armed boot when systemd
                      does not feed the watchdog yet (default $FEEDER_SECONDS).
  --allow-sdi         1 bites even when SDI stays at the firmware default,
                      which can leave the target in RAM dump mode
                      (default $ALLOW_SDI).
  --recovery-timeout  Seconds each verify waits for every subsystem to come
                      back (default $RECOVERY_TIMEOUT).
  --fallback-reboot   1 reboots the target when a phase does not trigger the
                      next bite while cycles remain, so a job waiting for the
                      next boot proceeds (default $REBOOT_FALLBACK).

DESTRUCTIVE: every trigger phase of an armed cycle hangs the kernel until
the watchdog resets the SoC. Run --phase arm and --phase trigger, then after
every boot --phase verify and --phase trigger from the same directory,
CYCLES times in all.
EOT
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --phase|--cycles|--state-dir|--delay|--watchdog|--feeder-seconds|--allow-sdi|--recovery-timeout|--fallback-reboot)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --phase) PHASE=$2 ;;
                --cycles) CYCLES=$2 ;;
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
for opt in "cycles:$CYCLES" "delay:$REBOOT_DELAY" "feeder-seconds:$FEEDER_SECONDS" "recovery-timeout:$RECOVERY_TIMEOUT"; do
    case "${opt#*:}" in
        ''|0|*[!0-9]*) test_result_finish FAIL "--${opt%%:*} must be a positive number, got '${opt#*:}'" ;;
    esac
done
[ "$CYCLES" -le 20 ] || test_result_finish FAIL "--cycles must be 1..20, got '$CYCLES'"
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
STATE_DIR=$REBOOT_STATE_DIR
TRIGGER_LOG="$OUT_DIR/trigger.log"
log_info "Phase $PHASE, evidence $OUT_DIR, state $STATE_DIR"
log_info "Target: $(uname -r) on $(tr -d '\000' </proc/device-tree/model 2>/dev/null || printf 'unknown model')"

# cycle_state <k>
# Switch the reboot_state_* helpers to the state of cycle <k>.
cycle_state() {
    reboot_state_init "$STATE_DIR/cycle-$1" || test_result_finish FAIL "Cannot use state directory $STATE_DIR/cycle-$1"
}

# cycle_summary
# Log the verdict of every cycle judged so far.
cycle_summary() {
    log_info "Cycle verdicts:"
    cs_k=1
    while [ "$cs_k" -le "$CYCLES" ]; do
        cs_f="$STATE_DIR/cycle-$cs_k/state.env"
        if [ -f "$cs_f" ]; then
            cs_v=$(sed -n 's/^cycle_verdict=//p' "$cs_f" | tail -n 1)
            cs_r=$(sed -n 's/^cycle_reason=//p' "$cs_f" | tail -n 1)
            log_info "    cycle $cs_k/$CYCLES: ${cs_v:-armed, not judged}${cs_r:+ - $cs_r}"
        else
            log_info "    cycle $cs_k/$CYCLES: not armed"
        fi
        cs_k=$((cs_k + 1))
    done
}

# cleanup
# When this run started arming a cycle but recorded no bite, undo the arm
# changes. When a verify phase leaves cycles to go without arming the next
# one, record why cycling stopped and a reboot for --phase trigger
# (--fallback-reboot 1), so the remaining boots of a job happen and report
# the stop. Delete the UEFI
# variable probe of the verified cycle and unmount a pstore mounted by this
# run.
cleanup() {
    cleanup_rc=0
    if [ "$ARMED" -eq 0 ]; then
        ARMED=1
        if [ "$ARM_STARTED" -eq 1 ]; then
            wdtbite_arm_undo "$OUT_DIR" || cleanup_rc=1
            reboot_arm_cleanup "$OUT_DIR"
            # A next cycle that was not armed leaves no state, so the next
            # verify reports the stop of the cycle judged here.
            [ "$PHASE" != verify ] || rm -rf "$REBOOT_STATE_DIR"
        elif [ "$PHASE" = arm ]; then
            reboot_arm_cleanup "$OUT_DIR"
        fi
        if [ "$PHASE" = verify ] && [ "$CYCLE" -gt 0 ]; then
            cycle_state "$CYCLE"
            reboot_efi_probe_remove "$OUT_DIR" || true
            if [ "$CYCLE" -lt "$CYCLES" ]; then
                [ -n "$(reboot_state_get cycle_verdict || true)" ] || reboot_state_set cycle_verdict FAIL
                [ -n "$(reboot_state_get cycle_reason || true)" ] ||
                    reboot_state_set cycle_reason "${TEST_RESULT_FIRST_FAIL:-${TEST_RESULT_FIRST_SKIP:-the verify phase ended before the next cycle was armed}}"
                log_warn "Cycling stops after cycle $CYCLE/$CYCLES: $(reboot_state_get cycle_reason || true)"
                if [ "$REBOOT_FALLBACK" = 1 ] && wdtbite_fallback_pending; then
                    log_info "--phase trigger reboots the target, so the remaining boots of the job report the stop (--fallback-reboot 0 disables it)"
                fi
            fi
        fi
    fi
    if [ "$PSTORE_MOUNTED" -eq 1 ]; then
        umount /sys/fs/pstore 2>/dev/null || log_warn "Could not unmount the pstore mounted by this test"
        PSTORE_MOUNTED=0
    fi
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Watchdog bite recovery stability interrupted"' HUP INT TERM

# arm_cycle <k> <watchdog>
# Arm cycle <k> in <state-dir>/cycle-<k>, the steps of
# Watchdog_Panic_Bite_Recovery_Validation: systemd feeds <watchdog>, crash
# dumps and the panic restart are off and the panic is recorded for
# --phase trigger. Returns 0 with ARM_REASON; 1 with ARM_STATUS (SKIP or
# FAIL) and ARM_REASON.
arm_cycle() {
    cycle_state "$1"
    reboot_state_reset || test_result_finish FAIL "Cannot write $REBOOT_STATE_FILE"
    reboot_state_set cycles "$CYCLES"
    ARM_STARTED=1
    ARM_STATUS=FAIL
    wdtbite_select_watchdog "$2"
    case $? in
        0) ;;
        2) ARM_STATUS=SKIP; ARM_REASON=$WDTBITE_REASON; return 1 ;;
        *) ARM_REASON=$WDTBITE_REASON; return 1 ;;
    esac
    wdtbite_systemd_feeder "$WDTBITE_DIR" "$WDTBITE_NODE" "$FEEDER_SECONDS"
    case $? in
        0) ;;
        2) ARM_STATUS=SKIP; ARM_REASON=$WDTBITE_REASON; return 1 ;;
        *) ARM_REASON=$WDTBITE_REASON; return 1 ;;
    esac
    wdtbite_pstore_arm "$OUT_DIR"
    wdtbite_arm_prepare "$OUT_DIR" "$ALLOW_SDI" - 1
    case $? in
        0) ;;
        2) ARM_STATUS=SKIP; ARM_REASON=$WDTBITE_REASON; return 1 ;;
        *) ARM_REASON=$WDTBITE_REASON; return 1 ;;
    esac
    ac_rec=$(reboot_state_get wdt_record || true)
    ac_timeout=$(watchdog_record_field "$ac_rec" timeout || true)
    ac_pre=$(watchdog_record_field "$ac_rec" pretimeout || true)
    is_unsigned_number "$ac_pre" || ac_pre=0
    if ! is_unsigned_number "$ac_timeout" || [ "$ac_timeout" -eq 0 ]; then
        ARM_REASON="${WDTBITE_DIR##*/} reports no usable timeout ('$ac_timeout')"
        return 1
    fi
    # systemd pings every (timeout - pretimeout) / 2 seconds.
    reboot_state_set min_bite "$((ac_timeout - (ac_timeout - ac_pre) / 2))"
    if ! wdtbite_arm_pending panic "$REBOOT_DELAY"; then
        ARM_REASON="Cannot record the pending panic in $REBOOT_STATE_FILE"
        return 1
    fi
    ARMED=1
    ARM_REASON="Cycle $1/$CYCLES armed: ${WDTBITE_DIR##*/} fed by systemd (timeout ${ac_timeout}s), download_mode off (SDI $(reboot_state_get sdi_state || printf 'n/a')), kernel.panic=0, --phase trigger panics ${REBOOT_DELAY}s after it starts, bite $(reboot_state_get min_bite)..${ac_timeout}s after it"
    return 0
}

if [ "$PHASE" = trigger ]; then
    # The cycle armed or stopped last is the highest one with state.
    ARMED=1
    k=1
    while [ -f "$STATE_DIR/cycle-$k/state.env" ]; do
        CYCLE=$k
        k=$((k + 1))
    done
    if [ "$CYCLE" -eq 0 ]; then
        log_info "No cycle in $STATE_DIR, nothing to trigger"
        exit 0
    fi
    cycle_state "$CYCLE"
    log_info "Cycle $CYCLE of $(reboot_state_get cycles || printf '%s' "$CYCLES")"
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
    for old in "$STATE_DIR"/cycle-*; do
        [ -d "$old" ] || continue
        rm -rf "$old" || test_result_finish FAIL "Cannot remove the earlier run's state $old"
    done
    CYCLE=1
    cycle_state 1
    if [ "$(id -u)" -ne 0 ]; then
        wdtbite_arm_finish SKIP "Hanging the kernel for a watchdog bite needs root" "$TRIGGER_LOG"
    fi
    if [ ! -w /proc/sysrq-trigger ]; then
        wdtbite_arm_finish SKIP "/proc/sysrq-trigger is not writable (CONFIG_MAGIC_SYSRQ=$(kernel_config_state_text CONFIG_MAGIC_SYSRQ)), the kernel cannot be stopped by a panic" "$TRIGGER_LOG"
    fi
    log_info "Arming cycle 1 of $CYCLES"
    arm_cycle 1 "$WATCHDOG" || wdtbite_arm_finish "$ARM_STATUS" "$ARM_REASON" "$TRIGGER_LOG"
    wdtbite_arm_finish PASS "$ARM_REASON; run --phase verify after each watchdog reset, $CYCLES times" "$TRIGGER_LOG"
fi

# Verify phase: the cycle that bit last is the highest one with state.
k=1
while [ -f "$STATE_DIR/cycle-$k/state.env" ]; do
    CYCLE=$k
    k=$((k + 1))
done
[ "$CYCLE" -gt 0 ] || test_result_finish FAIL "No armed cycle in $STATE_DIR: run --phase arm first, with the same --state-dir"
cycle_state "$CYCLE"
stored=$(reboot_state_get cycles || true)
if is_unsigned_number "$stored" && [ "$stored" -gt 0 ]; then
    [ "$stored" = "$CYCLES" ] || log_info "The arm phase chose $stored cycles, --cycles $CYCLES is ignored"
    CYCLES=$stored
fi
# shellcheck disable=SC2034 # Read by the lib_watchdog_bite.sh verify helpers.
WDTBITE_LABEL="Cycle $CYCLE/$CYCLES"
log_info "Verifying cycle $CYCLE of $CYCLES"
if [ -n "$(reboot_state_get cycle_verdict || true)" ]; then
    # The previous verify judged this cycle and armed nothing: cycling
    # stopped there. Report the remaining cycle and keep the job moving.
    stop_verdict=$(reboot_state_get cycle_verdict || true)
    # A SKIP stays a SKIP in the cycles after it; anything else is a FAIL.
    [ "$stop_verdict" = SKIP ] || stop_verdict=FAIL
    stop_reason="cycle $CYCLE/$CYCLES: $(reboot_state_get cycle_verdict || true) - $(reboot_state_get cycle_reason || true)"
    if [ "$CYCLE" -ge "$CYCLES" ]; then
        cycle_summary
        test_result_finish FAIL "All $CYCLES cycles were judged already and no bite was armed for this boot; run --phase arm to start again"
    fi
    CYCLE=$((CYCLE + 1))
    cycle_state "$CYCLE"
    reboot_state_set cycles "$CYCLES"
    reboot_state_set cycle_verdict "$stop_verdict"
    reboot_state_set cycle_reason "not run, cycling stopped after $stop_reason"
    cycle_summary
    test_result_finish "$stop_verdict" "Cycle $CYCLE/$CYCLES did not run: cycling stopped after $stop_reason"
fi
if [ "$(reboot_state_get arm_status || true)" != PASS ]; then
    arm_status=$(reboot_state_get arm_status || true)
    [ "$arm_status" = SKIP ] || arm_status=FAIL
    reboot_state_set cycle_verdict "$arm_status"
    reboot_state_set cycle_reason "it was not armed: $(reboot_state_get arm_reason || printf 'no arm result')"
    test_result_finish "$arm_status" "Cycle $CYCLE/$CYCLES was not armed: $(reboot_state_get arm_reason || printf 'no arm result')"
fi

reboot_verify_start "watchdog bite $CYCLE/$CYCLES" "the panic did not happen or"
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

if [ "$CYCLE" -gt 1 ]; then
    # Drift: compare with the first cycle's baseline, so a loss that each
    # cycle's own baseline already carries still shows.
    base="$STATE_DIR/cycle-1/before"
    if drift=$(subsystem_snapshot_regressions "$base" "$OUT_DIR/after"); then
        wdtbite_record PASS "Every remote processor, rpmsg channel, QRTR service and FastRPC node of cycle 1's baseline is present and no unit failed that had not failed then"
    else
        wdtbite_record FAIL "Lost since cycle 1's baseline: $(printf '%s\n' "$drift" | tr '\n' ';' | sed 's/;$//')"
    fi
    rec1=$(sed -n 's/^wdt_record=//p' "$STATE_DIR/cycle-1/state.env" | tail -n 1)
    hold1=$(sed -n 's/^wdt_holders=//p' "$STATE_DIR/cycle-1/state.env" | tail -n 1)
    if [ -n "$WDTBITE_DIR" ]; then
        now=$(watchdog_identity_record "$WDTBITE_DIR")
        node=$(watchdog_provider_node "$WDTBITE_DIR" 2>/dev/null) || node=""
        hold=$(watchdog_dev_holders "${WDTBITE_DIR##*/}" "$node" 2>/dev/null) || hold=none
        stale=""
        for f in identity timeout pretimeout governor nowayout; do
            want=$(watchdog_record_field "$rec1" "$f" || true)
            got=$(watchdog_record_field "$now" "$f" || true)
            [ "$got" = "$want" ] || stale="${stale:+$stale; }$f $got, cycle 1 had $want"
        done
        [ "$hold" = "${hold1:-none}" ] || stale="${stale:+$stale; }held by $hold, cycle 1 by ${hold1:-none}"
        if [ -n "$stale" ]; then
            wdtbite_record FAIL "${WDTBITE_DIR##*/} differs from cycle 1: $stale"
        else
            wdtbite_record PASS "${WDTBITE_DIR##*/} has the identity, timeout, pretimeout, governor, nowayout and holder of cycle 1"
        fi
    fi
fi

reboot_efi_probe_remove "$OUT_DIR" || true
if [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
    reboot_state_set cycle_verdict FAIL
    reboot_state_set cycle_reason "$TEST_RESULT_FIRST_FAIL"
else
    reboot_state_set cycle_verdict PASS
    reboot_state_set cycle_reason "full recovery"
fi
if [ "$CYCLE" -lt "$CYCLES" ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    next=$((CYCLE + 1))
    log_info "Arming cycle $next of $CYCLES"
    if [ -n "$WDTBITE_DIR" ] && arm_cycle "$next" "${WDTBITE_DIR##*/}"; then
        reboot_state_set arm_status PASS
        reboot_state_set arm_reason "$ARM_REASON"
        test_result_record PASS "$ARM_REASON"
        sync 2>/dev/null || true
    else
        cycle_state "$CYCLE"
        reboot_state_set cycle_verdict FAIL
        reboot_state_set cycle_reason "cycle $next could not be armed: ${ARM_REASON:-the watchdog was not found again}"
        test_result_record FAIL "Cycle $next/$CYCLES could not be armed after a passing cycle $CYCLE: ${ARM_REASON:-the watchdog was not found again}"
        cycle_state "$next"
    fi
fi
[ "$CYCLE" -lt "$CYCLES" ] || cycle_summary
test_result_finish
