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
  --max-median-ms N   optional goal for the median latency in ms (default none: no goal)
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
# Seed the clock once before the first step, so the console timestamps are
# real time; durations and deadlines stay on the monotonic clock.
if ! ensure_reasonable_clock; then
    log_warn "system clock is still before 2020 after the RTC and build-time fallbacks: console timestamps are not wall-clock time"
fi
if ! wait_for_time_sync; then
    log_info "system clock not synchronized: it may still step at NTP sync, durations use get_monotonic_seconds/get_monotonic_ms"
fi
STATUS_OUT="$RESULTS_DIR/ostree_admin_status.txt"
CSV="$RESULTS_DIR/ostree_admin_status_kpi.csv"
log_info "KPI: ostree admin status latency, warmup=$WARMUP samples=$SAMPLES goal(median ms)=${MAX_MEDIAN_MS:-none}"
if [ "$SAMPLES" -lt 1 ]; then
    test_result_finish FAIL "--samples must be at least 1"
fi
log_info "each run: $OSTREE_BIN admin status (timeout 30s, poll 0.01s, output $STATUS_OUT; per-run lines are not repeated)"
n=0
while [ "$n" -lt "$WARMUP" ]; do
    ostree_run_status "$STATUS_OUT" 30 >/dev/null 2>&1
    n=$((n + 1))
done
VALUES_FILE="$RESULTS_DIR/ostree_admin_status_ms.txt"
printf 'sample,ms\n' >"$CSV"
: >"$VALUES_FILE"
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
    printf '%s\n' "$ms" >>"$VALUES_FILE"
    n=$((n + 1))
done
if ! STATS=$(numeric_min_median_max "$VALUES_FILE"); then
    test_result_finish FAIL "no latency sample was recorded in $VALUES_FILE"
fi
read -r NSAMP MIN MED MAX <<EOF
$STATS
EOF
log_info "statistics over $VALUES_FILE (numeric_min_median_max, median of an even count is the mean of the middle two): n=$NSAMP"
log_info "KPI table (unit ms, ostree admin status, 10 ms clock resolution, kernel $(uname -r)):"
log_info "metric | median | min | max | samples"
log_info "ostree_admin_status_latency | $MED | $MIN | $MAX | $SAMPLES"
printf 'median,%s\nmin,%s\nmax,%s\n' "$MED" "$MIN" "$MAX" >>"$CSV"
if [ -n "$MAX_MEDIAN_MS" ]; then
    if awk -v m="$MED" -v g="$MAX_MEDIAN_MS" 'BEGIN { exit !(m > g) }'; then
        test_result_finish FAIL "median latency ${MED} ms exceeds the supplied goal ${MAX_MEDIAN_MS} ms (min $MIN max $MAX)"
    fi
fi
test_result_record PASS "median ${MED} ms, min ${MIN} ms, max ${MAX} ms over $SAMPLES samples"
test_result_finish
