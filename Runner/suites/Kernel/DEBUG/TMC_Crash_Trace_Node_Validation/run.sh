#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Debug build validation of the /dev/crash_tmc_* node ABI: read-only, bounded
# stable reads, no kernel faults. Does not crash the target.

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

TESTNAME="TMC_Crash_Trace_Node_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

PHASE=auto
STATE_DIR=/var/tmp/TMC_Crash_Trace_Node_Validation
PANIC_DELAY=15
ACTIVITY_SECONDS=2
READ_BYTES=65536

usage() {
    cat <<USG
Usage: $0 [--phase arm|verify|auto] [--state-dir DIR] [--panic-delay S]
          [--activity-seconds S] [--read-bytes N] [--help]

Debug build, DESTRUCTIVE phased suite (panics or reboots the target).
/dev/crash_tmc_* exists only on the boot after a retained crash, so the arm
phase arms a TMC sink and schedules a sysrq panic (tmccrash_run_arm); when the
target cannot retain trace it records why and reboots without a crash. After
the reboot, --phase verify (or auto) runs the checks below. SKIPs when the
target has no TMC, the kernel has no crash-data code or the DT lacks the
tracedata/metadata regions ($TMCCRASH_ISSUE; the region suite FAILs on that).

For each /dev/crash_tmc_* node: read up to N bytes twice with identical
results, a write is rejected and leaves the content unchanged, and no
TMC/CoreSight kernel fault.

  --read-bytes N   bytes read per node (default 65536)
USG
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --read-bytes) [ "$#" -ge 2 ] || test_result_finish FAIL "--read-bytes needs a value"; READ_BYTES=$2; shift 2 ;;
        --phase) [ "$#" -ge 2 ] || test_result_finish FAIL "--phase needs a value"; PHASE=$2; shift 2 ;;
        --state-dir) [ "$#" -ge 2 ] || test_result_finish FAIL "--state-dir needs a value"; STATE_DIR=$2; shift 2 ;;
        --panic-delay) [ "$#" -ge 2 ] || test_result_finish FAIL "--panic-delay needs a value"; PANIC_DELAY=$2; shift 2 ;;
        --activity-seconds) [ "$#" -ge 2 ] || test_result_finish FAIL "--activity-seconds needs a value"; ACTIVITY_SECONDS=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
if ! is_unsigned_number "$READ_BYTES" || [ "$READ_BYTES" -lt 1 ]; then
    test_result_finish FAIL "--read-bytes must be a positive integer, got '$READ_BYTES'"
fi

case "$PHASE" in arm|verify|auto) ;; *) test_result_finish FAIL "--phase must be arm, verify or auto, got '$PHASE'" ;; esac
for pv in "PANIC_DELAY:$PANIC_DELAY" "ACTIVITY_SECONDS:$ACTIVITY_SECONDS"; do
    if ! is_unsigned_number "${pv#*:}" || [ "${pv#*:}" -lt 1 ] || [ "${pv#*:}" -gt 3600 ]; then
        test_result_finish FAIL "${pv%%:*} must be an integer 1..3600, got '${pv#*:}'"
    fi
done
STATE_FILE="$STATE_DIR/state.env"
mkdir -p "$STATE_DIR" || test_result_finish FAIL "cannot create state dir $STATE_DIR"
PHASE=$(tmccrash_resolve_phase "$PHASE" "$STATE_FILE")
# The arm phase never publishes the final result id: its result has its own name.
if [ "$PHASE" = arm ]; then
    TESTNAME="${TESTNAME}_Arm"
else
    rm -f "$SCRIPT_DIR/${TESTNAME}_Arm.res"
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

log_info "Suite $TESTNAME phase=$PHASE state-dir=$STATE_DIR read-bytes=$READ_BYTES kernel=$(uname -r 2>/dev/null)"
ensure_reasonable_clock
wait_for_time_sync 5 || log_info "time sync not confirmed within 5s, timestamps may step later"
if [ "$PHASE" = arm ]; then
    tmccrash_run_arm "$STATE_FILE" "$ACTIVITY_SECONDS" "$PANIC_DELAY" SKIP
    test_result_finish "$TMCCRASH_ARM_STATUS" "$TMCCRASH_REASON"
fi
if ! tmccrash_verify_crash "$STATE_FILE"; then
    rm -f "$STATE_FILE"
    test_result_finish "$TMCCRASH_VERIFY_STATUS" "$TMCCRASH_REASON"
fi
rm -f "$STATE_FILE"

for node in $(tmccrash_nodes); do
    tag=${node##*/}
    log_info "node $node: cmd head -c $READ_BYTES $node (twice)"
    if ! head -c "$READ_BYTES" "$node" >"$OUT_DIR/$tag.1" 2>"$OUT_DIR/$tag.err1"; then
        test_result_record FAIL "$node first read failed: $(head -n 1 "$OUT_DIR/$tag.err1")"
        continue
    fi
    head -c "$READ_BYTES" "$node" >"$OUT_DIR/$tag.2" 2>"$OUT_DIR/$tag.err2" || {
        test_result_record FAIL "$node second read failed: $(head -n 1 "$OUT_DIR/$tag.err2")"
        continue
    }
    n1=$(wc -c <"$OUT_DIR/$tag.1" | tr -d ' ')
    if cmp -s "$OUT_DIR/$tag.1" "$OUT_DIR/$tag.2"; then
        test_result_record PASS "$node two reads of $n1 bytes are identical"
    else
        test_result_record FAIL "$node content changed between two reads of $n1 bytes"
    fi
    # The node has no .write fop, so the VFS rejects a write with EINVAL before
    # the driver sees it; the mode bits are the misc default 0600 and prove nothing.
    nmode=$(stat -c '%A' "$node" 2>/dev/null)
    log_info "node $node mode=${nmode:-unknown}; cmd: printf x > $node (must be rejected)"
    if printf 'x' 2>"$OUT_DIR/$tag.werr" >"$node"; then
        test_result_record FAIL "$node accepted a write, expected it to be rejected (read-only node)"
    else
        log_info "write rejected: $(head -n 1 "$OUT_DIR/$tag.werr")"
        head -c "$READ_BYTES" "$node" >"$OUT_DIR/$tag.3" 2>/dev/null
        if cmp -s "$OUT_DIR/$tag.1" "$OUT_DIR/$tag.3"; then
            test_result_record PASS "$node rejects writes and its content is unchanged"
        else
            test_result_record FAIL "$node content changed after a rejected write"
        fi
    fi
done

snap="$OUT_DIR/dmesg.txt"
get_kernel_log >"$snap" 2>/dev/null
if kernel_fault_report "$snap" 'tmc|coresight|crash_tmc' "$OUT_DIR" "the crash_tmc node reads"; then
    test_result_record FAIL "kernel fault attributed to TMC/CoreSight during node reads, see $OUT_DIR/kernel-faults.log"
else
    test_result_record PASS "no TMC/CoreSight kernel fault during node reads"
fi

if [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
    test_result_finish FAIL
fi
test_result_finish PASS
