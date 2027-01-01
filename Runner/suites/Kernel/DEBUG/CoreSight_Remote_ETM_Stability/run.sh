#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeat enable, capture and disable of the remote ETMs (rotating over every
# instance) for --iterations or --duration. Each capture must hold remote
# trace data, the source and sink must read 0 afterwards and the processor
# must still run. File handles, slab, kernel memory and tasks are checked.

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
. "$TOOLS/coresight_common.sh"
# shellcheck disable=SC1091
. "$TOOLS/coresight_remote_etm.sh"

TESTNAME="CoreSight_Remote_ETM_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DSP_FILTER=""
ACTIVITY_CMD=""
BUFFER_SIZE="0x40000"
CAPTURE_SECS="2"
ITERATIONS="0"
DURATION="120"
HEALTH_EVERY="10"
MAX_FILE_GROWTH="256"
MAX_SLAB_GROWTH_KB="16384"
MAX_KERNEL_GROWTH_KB="65536"
MAX_TASK_GROWTH="32"

usage() {
    cat <<EOF
Usage: $0 [options]

  --dsp VALUE
      Processors or device names to trace, comma separated (adsp, cdsp, modem, ...). Default every remote ETM.
  --activity-cmd VALUE
      Optional shell command that loads the processor during the window (for example a FastRPC client). Default: the processor runs its own workload.
  --buffer-size VALUE
      ETR buffer size while the sink is an ETR, restored afterwards (default $BUFFER_SIZE)
  --seconds VALUE
      Seconds per capture (default $CAPTURE_SECS)
  --iterations VALUE
      Captures to run, 0 for no limit (default $ITERATIONS)
  --duration VALUE
      Seconds to run, 0 for no limit (default $DURATION)
  --health-every VALUE
      Resource check interval in captures (default $HEALTH_EVERY)
  --max-file-growth VALUE
      Allowed growth of allocated file handles (default $MAX_FILE_GROWTH)
  --max-slab-growth-kb VALUE
      Allowed slab growth (default $MAX_SLAB_GROWTH_KB)
  --max-kernel-growth-kb VALUE
      Allowed growth of kernel-held memory (default $MAX_KERNEL_GROWTH_KB)
  --max-task-growth VALUE
      Allowed growth of the task count (default $MAX_TASK_GROWTH)
  --help
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dsp)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--dsp needs a value"
            DSP_FILTER=$2
            shift 2
            ;;
        --activity-cmd)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--activity-cmd needs a value"
            ACTIVITY_CMD=$2
            shift 2
            ;;
        --buffer-size)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--buffer-size needs a value"
            BUFFER_SIZE=$2
            shift 2
            ;;
        --seconds)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--seconds needs a value"
            CAPTURE_SECS=$2
            shift 2
            ;;
        --iterations)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--iterations needs a value"
            ITERATIONS=$2
            shift 2
            ;;
        --duration)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--duration needs a value"
            DURATION=$2
            shift 2
            ;;
        --health-every)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--health-every needs a value"
            HEALTH_EVERY=$2
            shift 2
            ;;
        --max-file-growth)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--max-file-growth needs a value"
            MAX_FILE_GROWTH=$2
            shift 2
            ;;
        --max-slab-growth-kb)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--max-slab-growth-kb needs a value"
            MAX_SLAB_GROWTH_KB=$2
            shift 2
            ;;
        --max-kernel-growth-kb)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--max-kernel-growth-kb needs a value"
            MAX_KERNEL_GROWTH_KB=$2
            shift 2
            ;;
        --max-task-growth)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--max-task-growth needs a value"
            MAX_TASK_GROWTH=$2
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
case "$BUFFER_SIZE" in
    0x*|0X*)
        case "${BUFFER_SIZE#0[xX]}" in
            ''|*[!0-9a-fA-F]*) test_result_finish FAIL "--buffer-size must be a decimal or 0x hex byte count, got '$BUFFER_SIZE'" ;;
        esac
        ;;
    ''|*[!0-9]*) test_result_finish FAIL "--buffer-size must be a decimal or 0x hex byte count, got '$BUFFER_SIZE'" ;;
esac
case "$CAPTURE_SECS" in
    ''|*[!0-9]*) test_result_finish FAIL "--seconds must be a number, got '$CAPTURE_SECS'" ;;
esac
[ "$CAPTURE_SECS" -ge 1 ] || test_result_finish FAIL "--seconds must be at least 1, got $CAPTURE_SECS"
case "$ITERATIONS" in
    ''|*[!0-9]*) test_result_finish FAIL "--iterations must be a number, got '$ITERATIONS'" ;;
esac
[ "$ITERATIONS" -ge 0 ] || test_result_finish FAIL "--iterations must be at least 0, got $ITERATIONS"
case "$DURATION" in
    ''|*[!0-9]*) test_result_finish FAIL "--duration must be a number, got '$DURATION'" ;;
esac
[ "$DURATION" -ge 0 ] || test_result_finish FAIL "--duration must be at least 0, got $DURATION"
case "$HEALTH_EVERY" in
    ''|*[!0-9]*) test_result_finish FAIL "--health-every must be a number, got '$HEALTH_EVERY'" ;;
esac
[ "$HEALTH_EVERY" -ge 1 ] || test_result_finish FAIL "--health-every must be at least 1, got $HEALTH_EVERY"
case "$MAX_FILE_GROWTH" in
    ''|*[!0-9]*) test_result_finish FAIL "--max-file-growth must be a number, got '$MAX_FILE_GROWTH'" ;;
esac
[ "$MAX_FILE_GROWTH" -ge 0 ] || test_result_finish FAIL "--max-file-growth must be at least 0, got $MAX_FILE_GROWTH"
case "$MAX_SLAB_GROWTH_KB" in
    ''|*[!0-9]*) test_result_finish FAIL "--max-slab-growth-kb must be a number, got '$MAX_SLAB_GROWTH_KB'" ;;
esac
[ "$MAX_SLAB_GROWTH_KB" -ge 0 ] || test_result_finish FAIL "--max-slab-growth-kb must be at least 0, got $MAX_SLAB_GROWTH_KB"
case "$MAX_KERNEL_GROWTH_KB" in
    ''|*[!0-9]*) test_result_finish FAIL "--max-kernel-growth-kb must be a number, got '$MAX_KERNEL_GROWTH_KB'" ;;
esac
[ "$MAX_KERNEL_GROWTH_KB" -ge 0 ] || test_result_finish FAIL "--max-kernel-growth-kb must be at least 0, got $MAX_KERNEL_GROWTH_KB"
case "$MAX_TASK_GROWTH" in
    ''|*[!0-9]*) test_result_finish FAIL "--max-task-growth must be a number, got '$MAX_TASK_GROWTH'" ;;
esac
[ "$MAX_TASK_GROWTH" -ge 0 ] || test_result_finish FAIL "--max-task-growth must be at least 0, got $MAX_TASK_GROWTH"
if [ "$ITERATIONS" -eq 0 ] && [ "$DURATION" -eq 0 ]; then
    test_result_finish FAIL "--iterations and --duration are both 0, set at least one limit"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat readlink wc sort; then
    test_result_finish SKIP "Image-provided utilities for remote ETM validation are unavailable (awk od cat readlink wc sort)"
fi
# Seed the wall clock before the first evidence and log line.
cre_clock_prepare
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
ETR_RESTORE="$OUT_DIR/etr-restore.txt"
: >"$ETR_RESTORE" || test_result_finish FAIL "Cannot write $ETR_RESTORE"

# suite_cleanup
# Replaced by suites that own more state than ETR buffer sizes.
# shellcheck disable=SC2317
suite_cleanup() {
    return 0
}
# cleanup
# Restore every control this test changed.
cleanup() {
    cl_rc=0
    suite_cleanup || cl_rc=1
    coresight_etr_restore_buffers "$ETR_RESTORE" || {
        log_fail "Could not restore the ETR buffer settings recorded in $ETR_RESTORE"
        cl_rc=1
    }
    if [ "$cl_rc" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    fi
    return "$cl_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "$TESTNAME interrupted, inspect $OUT_DIR"' HUP INT TERM

log_info "[env] test $TESTNAME, build requirement: debug (CoreSight remote ETM driver is a posted/downstream series)"
coresight_log_environment
LOG_MARK=$(kernel_log_mark || printf '0\n')
cre_select "$OUT_DIR" "$DSP_FILTER"

# Another owner's session is checked before any sink setting is changed.
reason=$(cre_idle_check) || test_result_finish SKIP "$reason"
n_targets=0
: >"$OUT_DIR/ready.txt"
while IFS='|' read -r dev dsp sink rp; do
    reason=$(cre_target_gate "$dsp" "$rp" "$sink")
    grc=$?
    case "$grc" in
        0)
            cre_set_buffer "$sink" "$BUFFER_SIZE" "$ETR_RESTORE" || { test_result_record FAIL "${sink##*/} rejected buffer_size=$BUFFER_SIZE"; continue; }
            printf '%s|%s|%s|%s\n' "$dev" "$dsp" "$sink" "$rp" >>"$OUT_DIR/ready.txt"
            n_targets=$((n_targets + 1))
            ;;
        4) test_result_record SKIP "$dev ($dsp): $reason" ;;
        *) test_result_record FAIL "$dev ($dsp): $reason" ;;
    esac
done <"$OUT_DIR/targets.txt"
[ "$n_targets" -gt 0 ] || test_result_finish_skip_unless_failed "No remote ETM with a running processor and a reachable sink"

log_info "Stability: $n_targets remote ETM(s), ${CAPTURE_SECS}s per capture, limits iterations=$ITERATIONS duration=${DURATION}s"
BASE=$(system_resource_snapshot)
log_info "Resources at start: $BASE"
printf 'iteration\tdevice\tresult\tbytes\ttrace_id\tfile_handles\tsunreclaim_kb\ttasks\n' >"$OUT_DIR/iterations.tsv"
CAP="$OUT_DIR/capture"
START=$(get_monotonic_seconds)
FIRST_FAIL=""
i=0
while :; do
    if [ "$ITERATIONS" -gt 0 ] && [ "$i" -ge "$ITERATIONS" ]; then
        break
    fi
    if [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - START)) -ge "$DURATION" ]; then
        break
    fi
    i=$((i + 1))
    IFS='|' read -r dev dsp sink rp <<EOF2
$(sed -n "$(((i - 1) % n_targets + 1))p" "$OUT_DIR/ready.txt")
EOF2
    rm -rf "$CAP"
    mkdir -p "$CAP" || test_result_finish FAIL "Cannot create $CAP"
    log_info "capture: $dev -> ${sink##*/} for ${CAPTURE_SECS}s, activity '${ACTIVITY_CMD:-none}' (iteration $i)"
    cre_capture "$dev" "$sink" "$CAP" "$CAPTURE_SECS" "$ACTIVITY_CMD" >"$CAP/capture.log" 2>&1
    rc=$?
    reason=""
    bytes=-
    id=-
    case "$rc" in
        0)
            bytes=$(cat "$CAP/remote-bytes.txt")
            id=$(cat "$CAP/traceid.txt")
            [ "$bytes" -gt 0 ] || reason="the capture holds no remote trace data (IDs: $(tr '\n' ';' <"$CAP/ids.txt"))"
            ;;
        4) reason="the route became busy: $(cre_fail_reason "$CAP" "$CAP/capture.log")" ;;
        *) reason="the capture failed: $(cre_fail_reason "$CAP" "$CAP/capture.log")" ;;
    esac
    if [ -z "$reason" ]; then
        if [ "$(cat "$CRE_ROOT/$dev/enable_source" 2>/dev/null)" != 0 ] || [ "$(cat "$sink/enable_sink" 2>/dev/null)" != 0 ]; then
            reason="$dev or ${sink##*/} is still enabled after the capture"
        elif [ "$rp" != - ]; then
            # The same states cre_target_gate accepts before the run.
            case "$(get_remoteproc_state "$rp" 2>/dev/null)" in
                running|attached) ;;
                *) reason="$dsp is $(get_remoteproc_state "$rp" 2>/dev/null || printf 'unreadable') after the capture, not running" ;;
            esac
        fi
    fi
    snap=""
    if [ -z "$reason" ] && [ $((i % HEALTH_EVERY)) -eq 0 ]; then
        snap=$(system_resource_snapshot)
        if ! growth=$(system_resource_growth "$BASE" "$snap" "$MAX_FILE_GROWTH" "$MAX_TASK_GROWTH" "$MAX_SLAB_GROWTH_KB" "$MAX_KERNEL_GROWTH_KB"); then
            reason="resources grew: $growth"
        fi
    fi
    state=ok
    [ -z "$reason" ] || state=FAIL
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$i" "$dev" "$state" "$bytes" "$id" \
        "$(system_resource_field "$snap" file_handles)" "$(system_resource_field "$snap" sunreclaim_kb)" "$(system_resource_field "$snap" tasks)" >>"$OUT_DIR/iterations.tsv"
    if [ -n "$reason" ]; then
        FIRST_FAIL=$i
        log_info "[CAPTURE] $i $dev FAIL bytes=$bytes trace_id=$id"
        cat "$CAP/capture.log"
        mv "$CAP" "$OUT_DIR/iteration-$i-failed" 2>/dev/null || true
        test_result_record FAIL "First failing capture $i of $dev ($dsp): $reason, see $OUT_DIR/iteration-$i-failed"
        break
    fi
    if [ "$i" -le 10 ] || [ $((i % HEALTH_EVERY)) -eq 0 ]; then
        log_info "[CAPTURE] $i $dev ok bytes=$bytes trace_id=$id${snap:+, $snap}"
    fi
done
ELAPSED=$(($(get_monotonic_seconds) - START))
END_SNAP=$(system_resource_snapshot)
log_info "Resources at end: $END_SNAP"
log_file_with_label iterations "$OUT_DIR/iterations.tsv" 30
if [ -z "$FIRST_FAIL" ]; then
    if [ "$i" -eq 0 ]; then
        test_result_record FAIL "No capture ran within the limits"
    else
        test_result_record PASS "$i enable/capture/disable cycles over $n_targets remote ETM(s) in ${ELAPSED}s, every capture held remote trace and released the source and sink"
        if growth=$(system_resource_growth "$BASE" "$END_SNAP" "$MAX_FILE_GROWTH" "$MAX_TASK_GROWTH" "$MAX_SLAB_GROWTH_KB" "$MAX_KERNEL_GROWTH_KB"); then
            test_result_record PASS "Resources stable across the run: $(system_resource_summary "$BASE" "$END_SNAP")"
        else
            test_result_record FAIL "Resources grew across the run: $growth"
        fi
    fi
fi
rm -rf "$CAP"
if ! cre_kernel_check "$LOG_MARK" "$OUT_DIR" "the stability run"; then
    test_result_record FAIL "Kernel logged CoreSight errors during the run, see $OUT_DIR/kernel-cs-faults.log: $(head -n 1 "$OUT_DIR/kernel-cs-faults.log")"
fi
test_result_finish
