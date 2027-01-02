#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1
. "$SCRIPT_DIR/../../../init_env" || exit 1
. "$TOOLS/functestlib.sh" || exit 1
. "$TOOLS/lib_ostree.sh" || exit 1

TEST_NAME="OSTree_Booted_Deployment_KPI"
RES_FILE="$SCRIPT_DIR/$TEST_NAME.res"
RESULTS_DIR="$SCRIPT_DIR/results"
test_result_init "$TEST_NAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

SAMPLES="10"
WARMUP="2"
MAX_MEDIAN_MS=""

usage() {
    cat <<USAGE
Usage: $0 [--samples N] [--warmup N] [--max-median-ms N] [--help]
  --samples N   measured samples (default 10)
  --warmup N   discarded warm-up runs (default 2)
  --max-median-ms N   optional goal for the median latency in ms (default )
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --samples)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "--samples needs a value"
            fi
            SAMPLES="$2"
            shift 2
            ;;
        --warmup)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "--warmup needs a value"
            fi
            WARMUP="$2"
            shift 2
            ;;
        --max-median-ms)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "--max-median-ms needs a value"
            fi
            MAX_MEDIAN_MS="$2"
            shift 2
            ;;
        -h|--help)
            usage
            test_result_finish SKIP "usage requested, no test run"
            ;;
        *)
            usage
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

case "$SAMPLES" in
    ''|*[!0-9]*) test_result_finish FAIL "--samples must be an unsigned integer, got '$SAMPLES'" ;;
esac
case "$WARMUP" in
    ''|*[!0-9]*) test_result_finish FAIL "--warmup must be an unsigned integer, got '$WARMUP'" ;;
esac
case "$MAX_MEDIAN_MS" in
    *[!0-9]*) test_result_finish FAIL "--max-median-ms must be an unsigned integer, got '$MAX_MEDIAN_MS'" ;;
esac

log_info "Starting $TEST_NAME"
log_info "Host: $(uname -a 2>/dev/null)"
if ! mkdir -p "$RESULTS_DIR"; then
    test_result_finish FAIL "cannot create results directory $RESULTS_DIR"
fi
ostree_prereq_or_skip
STATUS_OUT="$RESULTS_DIR/ostree_admin_status.txt"
CSV="$RESULTS_DIR/ostree_admin_status_kpi.csv"
log_info "KPI: ostree admin status latency, warmup=$WARMUP samples=$SAMPLES goal(median ms)=${MAX_MEDIAN_MS:-none}"
if [ "$SAMPLES" -lt 1 ]; then
    test_result_finish FAIL "--samples must be at least 1"
fi
n=0
while [ "$n" -lt "$WARMUP" ]; do
    ostree_run_status "$STATUS_OUT" 30 >/dev/null 2>&1
    n=$((n + 1))
done
printf 'sample,ms\n' >"$CSV"
VALUES=""
n=1
while [ "$n" -le "$SAMPLES" ]; do
    # The library times the command alone, with 10 ms bounded-timeout polls,
    # so neither a one-second poll nor the logging lands in the sample.
    ostree_run_status "$STATUS_OUT" 30 0.01 >/dev/null 2>&1
    ostree_parse_status "$STATUS_OUT" >/dev/null 2>&1
    if [ "$OSTREE_TIMED_OUT" -eq 1 ] || [ "$OSTREE_RC" -ne 0 ] || [ "$OSTREE_BOOTED_COUNT" -ne 1 ]; then
        log_file_with_label "OSTREE-ADMIN-STATUS" "$STATUS_OUT"
        test_result_finish FAIL "sample $n invalid: exit=$OSTREE_RC timed_out=$OSTREE_TIMED_OUT booted=$OSTREE_BOOTED_COUNT"
    fi
    case "$OSTREE_STATUS_MS" in
        ''|*[!0-9]*) test_result_finish FAIL "sample $n has no duration: the monotonic clock (get_monotonic_ms) is unavailable" ;;
    esac
    ms=$OSTREE_STATUS_MS
    printf '%s,%s\n' "$n" "$ms" >>"$CSV"
    log_info "sample $n: ${ms} ms"
    VALUES="$VALUES $ms"
    n=$((n + 1))
done
# shellcheck disable=SC2086 # VALUES is a list of integers
MED=$(ostree_median $VALUES)
# shellcheck disable=SC2086
MIN=$(printf '%s\n' $VALUES | sort -n | head -n 1)
# shellcheck disable=SC2086
MAX=$(printf '%s\n' $VALUES | sort -n | tail -n 1)
log_info "KPI table (unit ms, ostree admin status, 10 ms clock resolution, kernel $(uname -r)):"
log_info "metric | median | min | max | samples"
log_info "ostree_admin_status_latency | $MED | $MIN | $MAX | $SAMPLES"
printf 'median,%s\nmin,%s\nmax,%s\n' "$MED" "$MIN" "$MAX" >>"$CSV"
if [ -n "$MAX_MEDIAN_MS" ]; then
    if [ "$MED" -gt "$MAX_MEDIAN_MS" ]; then
        test_result_finish FAIL "median latency ${MED} ms exceeds the supplied goal ${MAX_MEDIAN_MS} ms (min $MIN max $MAX)"
    fi
fi
test_result_record PASS "median ${MED} ms, min ${MIN} ms, max ${MAX} ms over $SAMPLES samples"
test_result_finish
