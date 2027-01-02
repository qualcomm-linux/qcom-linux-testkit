#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Debug build validation: repeated reads of each /dev/crash_tmc_* node stay identical and leak nothing.
# Does not crash the target.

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

TESTNAME="TMC_Crash_Trace_Node_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

PHASE=auto
STATE_DIR=/var/tmp/TMC_Crash_Trace_Node_Stability
PANIC_DELAY=15
ACTIVITY_SECONDS=2
ITERATIONS=50
READ_BYTES=65536
MAX_MEM_DROP_KB=8192

usage() {
    cat <<USG
Usage: $0 [--phase arm|verify|auto] [--state-dir DIR] [--panic-delay S]
          [--activity-seconds S] [--iterations N] [--read-bytes N]
          [--max-mem-drop-kb N] [--help]

Debug build, DESTRUCTIVE phased suite (panics or reboots the target).
/dev/crash_tmc_* exists only on the boot after a retained crash, so the arm
phase arms a TMC sink and schedules a sysrq panic (tmccrash_run_arm); when the
target cannot retain trace it records why and reboots without a crash. After
the reboot, --phase verify (or auto) runs the checks below. SKIPs when the
target has no TMC, the kernel has no crash-data code or the DT lacks the
tracedata/metadata regions ($TMCCRASH_ISSUE; the region suite FAILs on that).

Reads each /dev/crash_tmc_* node N times; every iteration must match the
first read. Reports MemAvailable before and after (allowed drop
--max-mem-drop-kb, default 8192, a noise bound for the whole system), counts
new kmemleak reports when /sys/kernel/debug/kmemleak exists, and scans the
kernel log for TMC/CoreSight faults.
USG
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations) [ "$#" -ge 2 ] || test_result_finish FAIL "--iterations needs a value"; ITERATIONS=$2; shift 2 ;;
        --read-bytes) [ "$#" -ge 2 ] || test_result_finish FAIL "--read-bytes needs a value"; READ_BYTES=$2; shift 2 ;;
        --max-mem-drop-kb) [ "$#" -ge 2 ] || test_result_finish FAIL "--max-mem-drop-kb needs a value"; MAX_MEM_DROP_KB=$2; shift 2 ;;
        --phase) [ "$#" -ge 2 ] || test_result_finish FAIL "--phase needs a value"; PHASE=$2; shift 2 ;;
        --state-dir) [ "$#" -ge 2 ] || test_result_finish FAIL "--state-dir needs a value"; STATE_DIR=$2; shift 2 ;;
        --panic-delay) [ "$#" -ge 2 ] || test_result_finish FAIL "--panic-delay needs a value"; PANIC_DELAY=$2; shift 2 ;;
        --activity-seconds) [ "$#" -ge 2 ] || test_result_finish FAIL "--activity-seconds needs a value"; ACTIVITY_SECONDS=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
if ! is_unsigned_number "$ITERATIONS" || [ "$ITERATIONS" -lt 1 ]; then
    test_result_finish FAIL "--iterations must be a positive integer, got '$ITERATIONS'"
fi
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

mem_kb() { awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null; }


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

log_info "Suite $TESTNAME phase=$PHASE state-dir=$STATE_DIR iterations=$ITERATIONS read-bytes=$READ_BYTES"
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

KMEMLEAK="${KMEMLEAK:-/sys/kernel/debug/kmemleak}"
kml_count() { grep -c '^unreferenced object' "$KMEMLEAK" 2>/dev/null; }
kml0=""
if [ -r "$KMEMLEAK" ]; then
    printf 'scan' >"$KMEMLEAK" 2>/dev/null
    kml0=$(kml_count)
fi
mem0=$(mem_kb)
for node in $(tmccrash_nodes); do
    tag=${node##*/}
    head -c "$READ_BYTES" "$node" >"$OUT_DIR/$tag.ref" 2>/dev/null || {
        test_result_record FAIL "$node reference read failed"
        continue
    }
    i=1
    badit=""
    while [ "$i" -le "$ITERATIONS" ]; do
        if ! head -c "$READ_BYTES" "$node" >"$OUT_DIR/$tag.cur" 2>/dev/null || ! cmp -s "$OUT_DIR/$tag.ref" "$OUT_DIR/$tag.cur"; then
            badit=$i
            break
        fi
        i=$((i + 1))
    done
    if [ -n "$badit" ]; then
        test_result_record FAIL "$node iteration $badit of $ITERATIONS failed or differed from the first read"
    else
        test_result_record PASS "$node $ITERATIONS iterations identical"
    fi
done
mem1=$(mem_kb)
log_info "MemAvailable kB before=$mem0 after=$mem1 (allowed drop ${MAX_MEM_DROP_KB})"
if [ -n "$mem0" ] && [ -n "$mem1" ] && [ $((mem0 - mem1)) -gt "$MAX_MEM_DROP_KB" ]; then
    test_result_record FAIL "MemAvailable dropped $((mem0 - mem1)) kB over $ITERATIONS iterations (limit $MAX_MEM_DROP_KB)"
fi

if [ -n "$kml0" ]; then
    printf 'scan' >"$KMEMLEAK" 2>/dev/null
    kml1=$(kml_count)
    log_info "kmemleak unreferenced objects before=$kml0 after=$kml1"
    if [ "$kml1" -gt "$kml0" ]; then
        test_result_record FAIL "kmemleak reports grew from $kml0 to $kml1 during the reads, see $KMEMLEAK"
    fi
else
    log_info "kmemleak not available at $KMEMLEAK, leak check limited to MemAvailable"
fi

snap="$OUT_DIR/dmesg.txt"
get_kernel_log >"$snap" 2>/dev/null
if kernel_fault_report "$snap" 'tmc|coresight|crash_tmc' "$OUT_DIR" "the repeated crash_tmc reads"; then
    test_result_record FAIL "kernel fault attributed to TMC/CoreSight, see $OUT_DIR/kernel-faults.log"
fi
if [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
    test_result_finish FAIL
fi
test_result_finish PASS
