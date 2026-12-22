#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# KPI of the TraceNoC data path: wall time of the whole TraceNoC-TPDM-Trace-Capture
# route test (DT scan, module load, capture), after WARMUP discarded runs, over SAMPLES measured runs.
# Reports median/min/max in seconds. MAX_MEDIAN_S is an optional goal.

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

TESTNAME="TraceNoC-Capture-KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

SAMPLES=${SAMPLES:-5}
WARMUP=${WARMUP:-1}
MAX_MEDIAN_S=${MAX_MEDIAN_S:-}
TPDM_SEL=""

usage() {
    cat <<EOF2
Usage: $0 [--samples N] [--warmup N] [--tpdm NAME] [--max-median-s S]

Debug build KPI: wall time (s) of one whole TraceNoC route test run.
  --samples N        Measured runs (default 5, env SAMPLES).
  --warmup N         Discarded runs first (default 1, env WARMUP).
  --max-median-s S   Optional goal: FAIL when the median exceeds S seconds.
EOF2
}
while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples) [ "$#" -ge 2 ] || test_result_finish FAIL "--samples needs a value"; SAMPLES=$2; shift 2 ;;
        --warmup) [ "$#" -ge 2 ] || test_result_finish FAIL "--warmup needs a value"; WARMUP=$2; shift 2 ;;
        --tpdm) [ "$#" -ge 2 ] || test_result_finish FAIL "--tpdm needs a value"; TPDM_SEL=$2; shift 2 ;;
        --max-median-s) [ "$#" -ge 2 ] || test_result_finish FAIL "--max-median-s needs a value"; MAX_MEDIAN_S=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
case "$SAMPLES" in ''|*[!0-9]*|0) test_result_finish FAIL "SAMPLES must be a positive integer, got '$SAMPLES'" ;; esac
case "$WARMUP" in ''|*[!0-9]*) test_result_finish FAIL "WARMUP must be a non-negative integer, got '$WARMUP'" ;; esac
if [ -n "$MAX_MEDIAN_S" ]; then
    if ! printf '%s\n' "$MAX_MEDIAN_S" | grep -Eq '^[0-9]+(\.[0-9]+)?$'; then
        test_result_finish FAIL "MAX_MEDIAN_S must be digits with an optional single fractional part, got '$MAX_MEDIAN_S'"
    fi
fi
ITERATIONS=$((SAMPLES + WARMUP))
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
trap 'test_result_finish FAIL "TraceNoC capture KPI run interrupted, evidence in $OUT_DIR"' HUP INT TERM

now_cs() { awk '{ printf "%d\n", $1 * 100 }' /proc/uptime 2>/dev/null; }

log_info "Selection: warmup=$WARMUP samples=$SAMPLES tpdm=${TPDM_SEL:-auto} max_median_s=${MAX_MEDIAN_S:-none} workload=TPDM integration_test capture through TraceNoC, debug build"
LOG_MARK=$(kernel_log_mark || printf '0\n')
table="$OUT_DIR/kpi-results.txt"
printf '%s\n' "run kind status seconds" >"$table"
: >"$OUT_DIR/samples.txt"
i=1
failed=0
while [ "$i" -le "$ITERATIONS" ]; do
    it_dir="$OUT_DIR/run$i"
    mkdir -p "$it_dir" || test_result_finish FAIL "Cannot create $it_dir"
    rm -f "$INNER_RES"
    t0=$(now_cs)
    if [ -n "$TPDM_SEL" ]; then
        (cd "$it_dir" && "$INNER_DIR/run.sh" --tpdm "$TPDM_SEL") >"$it_dir/capture.log" 2>&1
    else
        (cd "$it_dir" && "$INNER_DIR/run.sh") >"$it_dir/capture.log" 2>&1
    fi
    t1=$(now_cs)
    status=$(awk 'END { print $2 }' "$INNER_RES" 2>/dev/null)
    [ -n "$status" ] || status=NONE
    kind=sample
    [ "$i" -gt "$WARMUP" ] || kind=warmup
    secs=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.2f", (b - a) / 100 }')
    printf '%s %s %s %s\n' "$i" "$kind" "$status" "$secs" >>"$table"
    log_info "run $i/$ITERATIONS ($kind): status=$status route_test_s=${secs}s"
    case "$status" in
        PASS) [ "$kind" = sample ] && printf '%s\n' "$secs" >>"$OUT_DIR/samples.txt" ;;
        SKIP)
            reason=$(grep -E 'SKIP' "$it_dir/capture.log" | tail -n 1)
            [ "$i" -ne 1 ] || test_result_finish SKIP "Capture test skipped on run 1, nothing to measure: $reason"
            test_result_record FAIL "Run $i changed to SKIP after earlier runs passed: $reason"
            failed=1
            ;;
        *)
            reason=$(grep -E 'FAIL' "$it_dir/capture.log" | tail -n 1)
            test_result_record FAIL "Run $i: capture test status $status, measurement invalid: $reason, see $it_dir/capture.log"
            log_file_with_label "capture-run$i" "$it_dir/capture.log" 40
            failed=1
            ;;
    esac
    [ "$failed" -eq 0 ] || break
    i=$((i + 1))
done

log_info "KPI table (seconds, workload TraceNoC route test, debug build):"
cat "$table"
if [ "$failed" -eq 0 ]; then
    n=$(awk 'END { print NR }' "$OUT_DIR/samples.txt")
    if [ "$n" -ne "$SAMPLES" ]; then
        test_result_record FAIL "Collected $n valid samples, expected $SAMPLES"
    else
        sort -n "$OUT_DIR/samples.txt" | awk '{ v[NR] = $1 } END { printf "%s %s %s\n", v[int((NR + 1) / 2)], v[1], v[NR] }' >"$OUT_DIR/summary.txt"
        read -r med min max <"$OUT_DIR/summary.txt"
        log_info "route test duration seconds: median=$med min=$min max=$max samples=$n"
        cp "$table" "$OUT_DIR/kpi-table.txt"
        test_result_record PASS "TraceNoC route test duration over $n samples: median=${med}s min=${min}s max=${max}s"
        if [ -n "$MAX_MEDIAN_S" ] &&
           [ "$(awk -v m="$med" -v g="$MAX_MEDIAN_S" 'BEGIN { print (m > g) ? 1 : 0 }')" -eq 1 ]; then
            test_result_record FAIL "Median route test duration ${med}s exceeds goal MAX_MEDIAN_S=$MAX_MEDIAN_S"
        fi
    fi
fi
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" ""; then
        test_result_record FAIL "Kernel logged CoreSight errors during measurement: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
        log_file_with_label "kernel-fault" "$OUT_DIR/kernel-faults.log" 40
    fi
else
    log_warn "Kernel log is unavailable, driver messages were not checked"
fi
test_result_finish
