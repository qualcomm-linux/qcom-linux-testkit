#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Stability of the TraceNoC data path: repeat the TraceNoC-TPDM-Trace-Capture
# route test ITERATIONS times and require a PASS on every iteration, no new
# CoreSight kernel faults, no file descriptor leak and bounded memory drift.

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

TESTNAME="TraceNoC-Capture-Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ITERATIONS=${ITERATIONS:-5}
TPDM_SEL=""
MAX_MEM_DROP_KB=${MAX_MEM_DROP_KB:-}

usage() {
    cat <<EOF2
Usage: $0 [--iterations N] [--tpdm NAME] [--max-mem-drop-kb KB]

Debug build validation. Repeats the TraceNoC-TPDM-Trace-Capture route test.
  --iterations N        Repetitions (default 5, env ITERATIONS).
  --tpdm NAME           Forwarded to the capture test.
  --max-mem-drop-kb KB  Optional: FAIL when MemAvailable fell by more than KB
                        between the first and last iteration. Report only
                        when unset.
EOF2
}
while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--iterations needs a value"
            ITERATIONS=$2
            shift 2
            ;;
        --tpdm)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--tpdm needs a value"
            TPDM_SEL=$2
            shift 2
            ;;
        --max-mem-drop-kb)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--max-mem-drop-kb needs a value"
            MAX_MEM_DROP_KB=$2
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
case "$ITERATIONS" in
    ''|*[!0-9]*|0) test_result_finish FAIL "ITERATIONS must be a positive integer, got '$ITERATIONS'" ;;
esac
case "$MAX_MEM_DROP_KB" in
    *[!0-9]*) test_result_finish FAIL "MAX_MEM_DROP_KB must be a non-negative integer, got '$MAX_MEM_DROP_KB'" ;;
esac
case "$TPDM_SEL" in
    *[!A-Za-z0-9@,._-]*) test_result_finish FAIL "--tpdm must be a CoreSight device or DT node name, got '$TPDM_SEL'" ;;
esac

INNER_DIR="$SCRIPT_DIR/../TraceNoC-TPDM-Trace-Capture"
INNER_RES="$INNER_DIR/TraceNoC-TPDM-Trace-Capture.res"
[ -x "$INNER_DIR/run.sh" ] ||
    test_result_finish FAIL "Capture test $INNER_DIR/run.sh is missing or not executable"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep ls wc; then
    test_result_finish SKIP "Image-provided utilities are unavailable (awk grep ls wc)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
trap 'test_result_finish FAIL "TraceNoC stability run interrupted, evidence in $OUT_DIR"' HUP INT TERM

mem_avail() { awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null; }
slab_unrecl() { awk '/^SUnreclaim:/ { print $2 }' /proc/meminfo 2>/dev/null; }
fd_count() {
    set -- /proc/$$/fd/*
    echo "$#"
}

log_info "Selection: iterations=$ITERATIONS tpdm=${TPDM_SEL:-auto} max_mem_drop_kb=${MAX_MEM_DROP_KB:-report-only}"
LOG_MARK=$(kernel_log_mark || printf '0\n')
fd0=$(fd_count)
mem_first=""
slab_first=""
mem_last=""
slab_last=""
table="$OUT_DIR/iterations.txt"
printf '%s\n' "iter status mem_avail_kb sunreclaim_kb fds seconds" >"$table"
i=1
failed=0
while [ "$i" -le "$ITERATIONS" ]; do
    it_dir="$OUT_DIR/iter$i"
    mkdir -p "$it_dir" || test_result_finish FAIL "Cannot create $it_dir"
    rm -f "$INNER_RES"
    t0=$(date +%s)
    if [ -n "$TPDM_SEL" ]; then
        (cd "$it_dir" && "$INNER_DIR/run.sh" --tpdm "$TPDM_SEL") >"$it_dir/capture.log" 2>&1
    else
        (cd "$it_dir" && "$INNER_DIR/run.sh") >"$it_dir/capture.log" 2>&1
    fi
    rc=$?
    t1=$(date +%s)
    status=$(awk 'END { print $2 }' "$INNER_RES" 2>/dev/null)
    [ -n "$status" ] || status=NONE
    mem=$(mem_avail)
    slab=$(slab_unrecl)
    fds=$(fd_count)
    [ -n "$mem_first" ] || { mem_first=$mem; slab_first=$slab; }
    mem_last=$mem
    slab_last=$slab
    printf '%s %s %s %s %s %s\n' "$i" "$status" "${mem:-n/a}" "${slab:-n/a}" "$fds" "$((t1 - t0))" >>"$table"
    log_info "iteration $i/$ITERATIONS: rc=$rc status=$status MemAvailable=${mem:-n/a}kB SUnreclaim=${slab:-n/a}kB fds=$fds elapsed=$((t1 - t0))s"
    case "$status" in
        PASS) ;;
        SKIP)
            reason=$(grep -E 'SKIP' "$it_dir/capture.log" | tail -n 1)
            if [ "$i" -eq 1 ]; then
                test_result_finish SKIP "Capture test skipped on iteration 1, nothing to repeat: $reason"
            fi
            test_result_record FAIL "Iteration $i changed to SKIP after iteration $((i - 1)) passed (route disappeared or got busy): $reason"
            failed=1
            ;;
        *)
            reason=$(grep -E 'FAIL' "$it_dir/capture.log" | tail -n 1)
            test_result_record FAIL "Iteration $i of $ITERATIONS: capture test status $status (rc=$rc): $reason, see $it_dir/capture.log"
            log_file_with_label "capture-iter$i" "$it_dir/capture.log" 40
            failed=1
            ;;
    esac
    [ "$failed" -eq 0 ] || break
    if [ "$fds" -gt "$fd0" ]; then
        test_result_record FAIL "Iteration $i: shell open file descriptors grew from $fd0 to $fds"
        failed=1
        break
    fi
    i=$((i + 1))
done

log_info "Per-iteration table:"
cat "$table"
if [ "$failed" -eq 0 ]; then
    test_result_record PASS "TraceNoC capture passed on all $ITERATIONS iterations, file descriptors steady at $fd0"
fi
if [ -n "$mem_first" ] && [ -n "$mem_last" ]; then
    drop=$((mem_first - mem_last))
    slab_growth=$((${slab_last:-0} - ${slab_first:-0}))
    log_info "MemAvailable first=$mem_first last=$mem_last drop=${drop}kB, SUnreclaim growth=${slab_growth}kB"
    if [ -n "$MAX_MEM_DROP_KB" ] && [ "$drop" -gt "$MAX_MEM_DROP_KB" ]; then
        test_result_record FAIL "MemAvailable fell by ${drop}kB over $i iterations, above MAX_MEM_DROP_KB=$MAX_MEM_DROP_KB"
    fi
fi
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" ""; then
        test_result_record FAIL "Kernel logged CoreSight errors during $i iterations: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
        log_file_with_label "kernel-fault" "$OUT_DIR/kernel-faults.log" 40
    fi
else
    log_warn "Kernel log is unavailable, driver messages were not checked"
fi
test_result_finish
