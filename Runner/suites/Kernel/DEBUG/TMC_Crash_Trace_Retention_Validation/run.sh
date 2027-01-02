#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Debug build, DESTRUCTIVE phased suite: trace is captured into a TMC sink, the
# kernel panics, and after the reboot the /dev/crash_tmc_* nodes must hold the
# retained trace data. Phases: arm, verify, auto.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_tmc_crash.sh"

TESTNAME="TMC_Crash_Trace_Retention_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

PHASE=auto
STATE_DIR=/var/tmp/TMC_Crash_Trace_Retention_Validation
PANIC_DELAY=15
ACTIVITY_SECONDS=2
MIN_BYTES=64
CS_ROOT="${CS_ROOT:-/sys/bus/coresight/devices}"
SYSRQ_TRIGGER="${SYSRQ_TRIGGER:-/proc/sysrq-trigger}"
DOWNLOAD_MODE_FILE="${DOWNLOAD_MODE_FILE:-/sys/module/qcom_scm/parameters/download_mode}"
REBOOT_MODE_FILE="${REBOOT_MODE_FILE:-/sys/kernel/reboot/mode}"
BOOT_ID_FILE="${BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"

usage() {
    cat <<USG
Usage: $0 [--phase arm|verify|auto] [--state-dir DIR] [--panic-delay S]
          [--activity-seconds S] [--min-bytes N] [--help]

Debug build, DESTRUCTIVE (panics the target). Arm: requires the crash_tmc
driver, the tracedata/metadata regions and nodes; when the driver is present
but a region is missing it FAILs naming $TMCCRASH_ISSUE and never crashes.
Otherwise it enables a TMC sink and a source, generates activity, sets
qcom_scm download_mode off and reboot mode warm (see qualcomm-linux/kernel#1773
for boards that still enter RAM dump), records the state and schedules a
sysrq panic PANIC_DELAY seconds later. Re-run with --phase verify (or auto) after
the target is back: the boot id must differ and each crash_tmc node must hold
at least MIN_BYTES bytes that are not all 0x00/0xff, with stable repeated reads
and content that differs from the checksum recorded by arm before the panic.
Standalone: run arm, wait for the reboot, run verify with the same --state-dir.
USG
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --phase) [ "$#" -ge 2 ] || test_result_finish FAIL "--phase needs a value"; PHASE=$2; shift 2 ;;
        --state-dir) [ "$#" -ge 2 ] || test_result_finish FAIL "--state-dir needs a value"; STATE_DIR=$2; shift 2 ;;
        --panic-delay) [ "$#" -ge 2 ] || test_result_finish FAIL "--panic-delay needs a value"; PANIC_DELAY=$2; shift 2 ;;
        --activity-seconds) [ "$#" -ge 2 ] || test_result_finish FAIL "--activity-seconds needs a value"; ACTIVITY_SECONDS=$2; shift 2 ;;
        --min-bytes) [ "$#" -ge 2 ] || test_result_finish FAIL "--min-bytes needs a value"; MIN_BYTES=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
case "$PHASE" in arm|verify|auto) ;; *) test_result_finish FAIL "--phase must be arm, verify or auto, got '$PHASE'" ;; esac
require_positive() {
    if ! is_unsigned_number "$2" || [ "$2" -lt 1 ]; then
        test_result_finish FAIL "$1 must be a positive integer, got '$2'"
    fi
}
require_positive PANIC_DELAY "$PANIC_DELAY"
require_positive ACTIVITY_SECONDS "$ACTIVITY_SECONDS"
require_positive MIN_BYTES "$MIN_BYTES"
if [ "$PANIC_DELAY" -gt 3600 ]; then
    test_result_finish FAIL "--panic-delay must be at most 3600, got $PANIC_DELAY"
fi

STATE_FILE="$STATE_DIR/state.env"
mkdir -p "$STATE_DIR" || test_result_finish FAIL "cannot create state dir $STATE_DIR"

state_get() {
    [ -f "$STATE_FILE" ] || return 1
    sed -n "s/^$1=//p" "$STATE_FILE" | head -n 1
}

if [ "$PHASE" = auto ]; then
    if [ "$(state_get ARMED)" = 1 ]; then
        PHASE=verify
    else
        PHASE=arm
    fi
fi

# The arm phase must never publish the final result id: its result has its own name.
if [ "$PHASE" = arm ]; then
    TESTNAME="TMC_Crash_Trace_Retention_Validation_Arm"
else
    TESTNAME="TMC_Crash_Trace_Retention_Validation"
fi
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"
mkdir -p "$OUT_DIR" || test_result_finish FAIL "cannot create $OUT_DIR"

SAVED_DL=""
SAVED_RB=""
TRIGGERED=0
SRC_PATH=""
SINK_PATH=""

restore_modes() {
    if [ -n "$SAVED_DL" ] && [ -w "$DOWNLOAD_MODE_FILE" ]; then
        printf '%s' "$SAVED_DL" >"$DOWNLOAD_MODE_FILE" 2>/dev/null || log_warn "could not restore download_mode to '$SAVED_DL'"
    fi
    if [ -n "$SAVED_RB" ] && [ -w "$REBOOT_MODE_FILE" ]; then
        printf '%s' "$SAVED_RB" >"$REBOOT_MODE_FILE" 2>/dev/null || log_warn "could not restore reboot mode to '$SAVED_RB'"
    fi
}

disable_trace() {
    [ -n "$SRC_PATH" ] && printf '0' >"$SRC_PATH/enable_source" 2>/dev/null
    [ -n "$SINK_PATH" ] && printf '0' >"$SINK_PATH/enable_sink" 2>/dev/null
    return 0
}

# Before the panic is scheduled a failing arm undoes what it changed.
arm_cleanup() {
    if [ "$TRIGGERED" -eq 0 ] && [ "$PHASE" = arm ]; then
        disable_trace
        restore_modes
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=arm_cleanup
trap 'test_result_finalize FAIL "interrupted"; exit 1' HUP INT TERM

find_dev() {
    for fd_p in "$CS_ROOT"/$1; do
        [ -e "$fd_p/$2" ] || continue
        printf '%s\n' "$fd_p"
        return 0
    done
    return 1
}

# arm_abort STATUS REASON: an arm that ends without scheduling the panic is
# final. Record it in the state dir so a later verify reports it, and publish
# it under the final result id because no crash and no verify result follow.
arm_abort() {
    {
        echo "ARMED=0"
        echo "ARM_RESULT=$1"
        echo "ARM_REASON=$2"
    } >"$STATE_FILE" 2>/dev/null || log_warn "cannot record the arm outcome in $STATE_FILE"
    TESTNAME="TMC_Crash_Trace_Retention_Validation"
    RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
    test_result_init "$TESTNAME" "$RES_FILE" || exit 1
    test_result_finish "$1" "$2; no crash triggered"
}

do_arm() {
    rm -f "$STATE_FILE"
    log_info "Phase arm: state-dir=$STATE_DIR panic-delay=${PANIC_DELAY}s activity=${ACTIVITY_SECONDS}s"
    ensure_reasonable_clock
    wait_for_time_sync 5 >/dev/null 2>&1
    tmccrash_report_prereqs
    case "$TMCCRASH_STATE" in
        absent) arm_abort SKIP "$TMCCRASH_REASON" ;;
        regions-missing|nodes-missing) arm_abort FAIL "$TMCCRASH_REASON" ;;
    esac
    [ -w "$SYSRQ_TRIGGER" ] || arm_abort FAIL "$SYSRQ_TRIGGER is not writable, cannot trigger the panic"

    first=$(tmccrash_nodes | head -n 1)
    kind=${first##*crash_tmc_}
    SINK_PATH=$(find_dev "*tmc_$kind*" enable_sink) || SINK_PATH=$(find_dev "*tmc_et*" enable_sink) ||
        arm_abort SKIP "no TMC sink with enable_sink below $CS_ROOT for node $first"
    SRC_PATH=$(find_dev "etm*" enable_source) || SRC_PATH=$(find_dev "ete*" enable_source) ||
        SRC_PATH=$(find_dev "stm*" enable_source) ||
        arm_abort SKIP "no trace source with enable_source below $CS_ROOT"
    log_info "sink=$SINK_PATH source=$SRC_PATH (node $first)"

    printf '1' >"$SINK_PATH/enable_sink" || arm_abort FAIL "cannot enable sink $SINK_PATH"
    printf '1' >"$SRC_PATH/enable_source" || arm_abort FAIL "cannot enable source $SRC_PATH"
    log_info "busy loop ${ACTIVITY_SECONDS}s to generate trace"
    end=$(( $(get_monotonic_seconds) + ACTIVITY_SECONDS ))
    while [ "$(get_monotonic_seconds)" -lt "$end" ]; do :; done

    SAVED_DL=$(cat "$DOWNLOAD_MODE_FILE" 2>/dev/null)
    SAVED_RB=$(cat "$REBOOT_MODE_FILE" 2>/dev/null)
    log_info "download_mode='$SAVED_DL' reboot_mode='$SAVED_RB' before arming"
    if [ -w "$DOWNLOAD_MODE_FILE" ]; then
        printf 'off' >"$DOWNLOAD_MODE_FILE" || log_warn "cannot set download_mode off"
    fi
    if [ -w "$REBOOT_MODE_FILE" ]; then
        printf 'warm' >"$REBOOT_MODE_FILE" || log_warn "cannot set reboot mode warm"
    fi
    printf '1' >/proc/sys/kernel/sysrq 2>/dev/null

    {
        echo "ARMED=1"
        echo "BOOT_ID=$(cat "$BOOT_ID_FILE" 2>/dev/null)"
        echo "SINK=$SINK_PATH"
        echo "SOURCE=$SRC_PATH"
        echo "NODES=$(tmccrash_nodes | tr '\n' ' ')"
        for n in $(tmccrash_nodes); do
            echo "SUM_${n##*/}=$(head -c 1048576 "$n" 2>/dev/null | cksum | tr ' ' '-')"
        done
    } >"$STATE_FILE" || arm_abort FAIL "cannot write $STATE_FILE"
    sync
    log_info "State recorded in $STATE_FILE:"
    cat "$STATE_FILE"

    test_result_record PASS "armed: sink and source enabled, state saved, panic scheduled in ${PANIC_DELAY}s"
    TRIGGERED=1
    log_info "cmd: setsid sh -c 'sleep $PANIC_DELAY; sync; echo c > $SYSRQ_TRIGGER' (background)"
    setsid sh -c "sleep $PANIC_DELAY; sync; echo c >$SYSRQ_TRIGGER" >/dev/null 2>&1 </dev/null &
    test_result_finish PASS "armed, target panics in ${PANIC_DELAY}s; run --phase verify after it boots"
}

do_verify() {
    log_info "Phase verify: state-dir=$STATE_DIR min-bytes=$MIN_BYTES"
    ensure_reasonable_clock
    if [ "$(state_get ARMED)" != 1 ]; then
        ar=$(state_get ARM_RESULT)
        case "$ar" in
            SKIP|FAIL) test_result_finish "$ar" "arm phase ended without a crash: $(state_get ARM_REASON)" ;;
        esac
        test_result_finish FAIL "no arm record in $STATE_FILE: the arm phase never ran or its state was lost"
    fi
    old=$(state_get BOOT_ID)
    cur=$(cat "$BOOT_ID_FILE" 2>/dev/null)
    log_info "boot id armed=$old now=$cur"
    if [ -z "$old" ] || [ -z "$cur" ]; then
        test_result_finish FAIL "boot id unreadable (armed='$old' now='$cur')"
    fi
    if [ "$old" = "$cur" ]; then
        test_result_finish FAIL "boot id unchanged ($cur): the panic did not reset the target (verify ran too early or the panic was not delivered)"
    fi
    log_info "download_mode='$(cat "$DOWNLOAD_MODE_FILE" 2>/dev/null)' reboot_mode='$(cat "$REBOOT_MODE_FILE" 2>/dev/null)'"
    tmccrash_report_prereqs
    case "$TMCCRASH_STATE" in
        ready) ;;
        *) test_result_finish FAIL "after the crash: $TMCCRASH_REASON" ;;
    esac
    for node in $(tmccrash_nodes); do
        tag=${node##*/}
        head -c 1048576 "$node" >"$OUT_DIR/$tag.1" 2>"$OUT_DIR/$tag.err" || {
            test_result_record FAIL "$node read failed: $(head -n 1 "$OUT_DIR/$tag.err")"
            continue
        }
        head -c 1048576 "$node" >"$OUT_DIR/$tag.2" 2>/dev/null
        size=$(wc -c <"$OUT_DIR/$tag.1" | tr -d ' ')
        nz=$(tmccrash_nonzero_bytes "$OUT_DIR/$tag.1" 1048576)
        log_info "node $node size=$size non-00/ff-bytes=$nz min=$MIN_BYTES"
        head -c 64 "$OUT_DIR/$tag.1" | od -An -tx1 | head -n 4
        if [ "$size" -lt "$MIN_BYTES" ]; then
            test_result_record FAIL "$node returned $size bytes, need at least $MIN_BYTES retained bytes"
        elif [ "$nz" -lt "$MIN_BYTES" ]; then
            test_result_record FAIL "$node holds only $nz bytes other than 0x00/0xff of $size, no retained trace"
        elif ! cmp -s "$OUT_DIR/$tag.1" "$OUT_DIR/$tag.2"; then
            test_result_record FAIL "$node content differs between two reads"
        elif [ -z "$(state_get "SUM_$tag")" ]; then
            test_result_record FAIL "$node has no pre-crash checksum in $STATE_FILE, cannot prove the data comes from the armed crash"
        elif [ "$(state_get "SUM_$tag")" = "$(head -c 1048576 "$OUT_DIR/$tag.1" | cksum | tr ' ' '-')" ]; then
            test_result_record FAIL "$node content is identical to its pre-crash content ($(state_get "SUM_$tag")): no new trace was retained"
        else
            test_result_record PASS "$node retained $nz data bytes of $size, stable across reads"
        fi
    done
    if [ -d /sys/fs/pstore ]; then
        ps=$(grep -l -s 'sysrq\|Kernel panic' /sys/fs/pstore/* 2>/dev/null | head -n 1)
        log_info "pstore evidence of the armed panic: ${ps:-none}"
    fi
    snap="$OUT_DIR/dmesg.txt"
    get_kernel_log >"$snap" 2>/dev/null
    if kernel_fault_report "$snap" 'tmc|coresight|crash_tmc' "$OUT_DIR" "the post-crash TMC reads"; then
        test_result_record FAIL "kernel fault attributed to TMC/CoreSight in this boot, see $OUT_DIR/kernel-faults.log"
    fi
    rm -f "$STATE_FILE"
    if [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
        test_result_finish FAIL
    fi
    test_result_finish PASS
}

case "$PHASE" in
    arm) do_arm ;;
    verify) do_verify ;;
esac
