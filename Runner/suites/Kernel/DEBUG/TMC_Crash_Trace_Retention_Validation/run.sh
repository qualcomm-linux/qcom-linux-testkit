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

usage() {
    cat <<USG
Usage: $0 [--phase arm|verify|auto] [--state-dir DIR] [--panic-delay S]
          [--activity-seconds S] [--min-bytes N] [--help]

Debug build, DESTRUCTIVE (panics or reboots the target). Arm: needs a TMC
sink whose DT node names the tracedata and metadata regions; it selects resrv
on an ETR, enables the sink and a source, generates activity, sets qcom_scm
download_mode off and reboot mode warm (see qualcomm-linux/kernel#1773 for
boards that still enter RAM dump), records the state and schedules a sysrq
panic PANIC_DELAY seconds later. When the regions are missing it records a
FAIL naming $TMCCRASH_ISSUE and reboots without a crash (SKIP when the target
has no TMC or the kernel no crash-data code). Either way the target resets.
Re-run with --phase verify (or auto) after it is back: the boot id must
differ, /dev/crash_<sink> must exist and hold at least MIN_BYTES bytes that
are not all 0x00/0xff, with stable repeated reads.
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
PHASE=$(tmccrash_resolve_phase "$PHASE" "$STATE_FILE")

# The arm phase never publishes the final result id: its result has its own name.
if [ "$PHASE" = arm ]; then
    TESTNAME="TMC_Crash_Trace_Retention_Validation_Arm"
else
    rm -f "$SCRIPT_DIR/TMC_Crash_Trace_Retention_Validation_Arm.res"
fi
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"
mkdir -p "$OUT_DIR" || test_result_finish FAIL "cannot create $OUT_DIR"

# Before the reset is scheduled a failing arm undoes what it changed.
arm_cleanup() {
    if [ "$PHASE" = arm ] && [ "${TMCCRASH_ARM_TRIGGERED:-0}" != 1 ]; then
        tmccrash_arm_undo
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=arm_cleanup
trap 'test_result_finalize FAIL "interrupted"; exit 1' HUP INT TERM

log_info "Suite $TESTNAME phase=$PHASE state-dir=$STATE_DIR panic-delay=${PANIC_DELAY}s activity=${ACTIVITY_SECONDS}s min-bytes=$MIN_BYTES kernel=$(uname -r 2>/dev/null)"
ensure_reasonable_clock
wait_for_time_sync 5 || log_info "time sync not confirmed within 5s, timestamps may step later"

if [ "$PHASE" = arm ]; then
    tmccrash_run_arm "$STATE_FILE" "$ACTIVITY_SECONDS" "$PANIC_DELAY" FAIL
    test_result_finish "$TMCCRASH_ARM_STATUS" "$TMCCRASH_REASON"
fi

log_info "download_mode='$(cat "$TMCCRASH_DOWNLOAD_MODE_FILE" 2>/dev/null)' reboot_mode='$(cat "$TMCCRASH_REBOOT_MODE_FILE" 2>/dev/null)'"
if ! tmccrash_verify_crash "$STATE_FILE"; then
    rm -f "$STATE_FILE"
    test_result_finish "$TMCCRASH_VERIFY_STATUS" "$TMCCRASH_REASON"
fi
pre=$(tmccrash_state_get "$STATE_FILE" PRE_SUM)
rm -f "$STATE_FILE"
node=$TMCCRASH_NODE
tag=${node##*/}
log_info "cmd: head -c 1048576 $node (twice)"
if ! head -c 1048576 "$node" >"$OUT_DIR/$tag.1" 2>"$OUT_DIR/$tag.err"; then
    test_result_finish FAIL "$node read failed: $(head -n 1 "$OUT_DIR/$tag.err")"
fi
head -c 1048576 "$node" >"$OUT_DIR/$tag.2" 2>/dev/null
size=$(wc -c <"$OUT_DIR/$tag.1" | tr -d ' ')
nz=$(tmccrash_nonzero_bytes "$OUT_DIR/$tag.1" 1048576)
sum=$(cksum <"$OUT_DIR/$tag.1" | tr ' ' '-')
log_info "node $node size=$size non-00/ff-bytes=$nz min=$MIN_BYTES checksum=$sum pre-crash=${pre:-none}"
head -c 64 "$OUT_DIR/$tag.1" | od -An -tx1 | head -n 4
if [ "$size" -lt "$MIN_BYTES" ]; then
    test_result_record FAIL "$node returned $size bytes, need at least $MIN_BYTES retained bytes"
elif [ "$nz" -lt "$MIN_BYTES" ]; then
    test_result_record FAIL "$node holds only $nz bytes other than 0x00/0xff of $size, no retained trace"
elif ! cmp -s "$OUT_DIR/$tag.1" "$OUT_DIR/$tag.2"; then
    test_result_record FAIL "$node content differs between two reads"
elif [ -n "$pre" ] && [ "$pre" = "$sum" ]; then
    test_result_record FAIL "$node content is identical to the record present before the armed crash ($pre): no new trace was retained"
else
    test_result_record PASS "$node retained $nz data bytes of $size, stable across reads"
fi
if [ -d /sys/fs/pstore ]; then
    ps=$(grep -l -s 'sysrq\|Kernel panic' /sys/fs/pstore/* 2>/dev/null | head -n 1)
    log_info "pstore evidence of the armed panic: ${ps:-none}"
fi
snap="$OUT_DIR/dmesg.txt"
get_kernel_log >"$snap" 2>/dev/null
if kernel_fault_report "$snap" 'tmc|coresight|crash_tmc' "$OUT_DIR" "the post-crash TMC reads"; then
    test_result_record FAIL "kernel fault attributed to TMC/CoreSight in this boot, see the KERNEL-FAULT lines above"
fi
if [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
    test_result_finish FAIL
fi
test_result_finish PASS
