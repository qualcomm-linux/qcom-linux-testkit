#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1
. "$SCRIPT_DIR/../../../init_env" || exit 1
. "$TOOLS/functestlib.sh" || exit 1
. "$TOOLS/lib_ostree.sh" || exit 1

TEST_NAME="OSTree_Booted_Deployment_Stability"
RES_FILE="$SCRIPT_DIR/$TEST_NAME.res"
RESULTS_DIR="$SCRIPT_DIR/results"
test_result_init "$TEST_NAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

ITERATIONS="20"
DURATION="0"

usage() {
    cat <<USAGE
Usage: $0 [--iterations N] [--duration N] [--help]
  --iterations N   status queries (default 20)
  --duration N   run for S seconds instead of a fixed count when above 0 (default 0)
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --iterations)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "--iterations needs a value"
            fi
            ITERATIONS="$2"
            shift 2
            ;;
        --duration)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "--duration needs a value"
            fi
            DURATION="$2"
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

case "$ITERATIONS" in
    ''|*[!0-9]*) test_result_finish FAIL "--iterations must be an unsigned integer, got '$ITERATIONS'" ;;
esac
case "$DURATION" in
    ''|*[!0-9]*) test_result_finish FAIL "--duration must be an unsigned integer, got '$DURATION'" ;;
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
# Leftover ostree processes are counted with pgrep; without it that check is
# omitted and the log says so.
HAVE_PGREP=0
if command -v pgrep >/dev/null 2>&1; then
    HAVE_PGREP=1
fi
count_ostree_procs() {
    if [ "$HAVE_PGREP" -eq 1 ]; then
        pgrep -x ostree 2>/dev/null | wc -l | tr -d ' '
    else
        echo 0
    fi
}
memavail() {
    awk '/^MemAvailable:/ { print $2 }' /proc/meminfo 2>/dev/null
}
PROCS0=$(count_ostree_procs)
MEM0=$(memavail)
if [ "$HAVE_PGREP" -eq 0 ]; then
    log_warn "pgrep not found: the leftover ostree process check is omitted, only status consistency is asserted"
fi
start=$(get_monotonic_seconds)
i=1
BASE_ID=""
BASE_VER=""
log_info "iterations=$ITERATIONS duration=${DURATION}s ostree_procs0=$PROCS0 MemAvailable0=${MEM0}kB"
log_info "each iteration: $OSTREE_BIN admin status (timeout 30s, output $STATUS_OUT; per-run lines are not repeated)"
log_info "iter | rc | booted | id | version | ostree_procs | MemAvailable_kB"
while :; do
    if [ "$DURATION" -gt 0 ]; then
        if [ $(($(get_monotonic_seconds) - start)) -ge "$DURATION" ]; then
            break
        fi
    elif [ "$i" -gt "$ITERATIONS" ]; then
        break
    fi
    ostree_run_status "$STATUS_OUT" 30 >/dev/null 2>&1
    ostree_parse_status "$STATUS_OUT" >/dev/null 2>&1
    procs=$(count_ostree_procs)
    mem=$(memavail)
    log_info "iter $i | $OSTREE_RC | $OSTREE_BOOTED_COUNT | $OSTREE_BOOTED_ID | $OSTREE_BOOTED_VERSION | $procs | $mem"
    if [ "$OSTREE_TIMED_OUT" -eq 1 ] || [ "$OSTREE_RC" -ne 0 ]; then
        log_file_with_label "OSTREE-ADMIN-STATUS" "$STATUS_OUT"
        test_result_finish FAIL "iteration $i: ostree admin status exit=$OSTREE_RC timed_out=$OSTREE_TIMED_OUT"
    fi
    if [ "$OSTREE_BOOTED_COUNT" -ne 1 ]; then
        log_file_with_label "OSTREE-ADMIN-STATUS" "$STATUS_OUT"
        test_result_finish FAIL "iteration $i: $OSTREE_BOOTED_COUNT booted deployments, expected 1"
    fi
    if [ -z "$BASE_ID" ]; then
        BASE_ID="$OSTREE_BOOTED_ID"
        BASE_VER="$OSTREE_BOOTED_VERSION"
    fi
    if [ "$OSTREE_BOOTED_ID" != "$BASE_ID" ] || [ "$OSTREE_BOOTED_VERSION" != "$BASE_VER" ]; then
        test_result_finish FAIL "iteration $i: booted deployment changed to $OSTREE_BOOTED_ID '$OSTREE_BOOTED_VERSION' from $BASE_ID '$BASE_VER'"
    fi
    if [ "$procs" -gt "$PROCS0" ]; then
        log_info "ostree processes now: $(pgrep -x -a ostree 2>/dev/null | tr '\n' ';')"
        test_result_finish FAIL "iteration $i: ostree process count grew from baseline $PROCS0 to $procs after the command returned"
    fi
    i=$((i + 1))
done
done_iters=$((i - 1))
if [ "$done_iters" -lt 1 ]; then
    test_result_finish FAIL "no iteration ran (duration ${DURATION}s, iterations $ITERATIONS)"
fi
log_info "MemAvailable ${MEM0}kB -> $(memavail)kB over $done_iters iterations (informational, system-wide)"
if [ "$HAVE_PGREP" -eq 1 ]; then
    test_result_record PASS "$done_iters iterations: one stable booted deployment $BASE_ID, no leftover ostree process"
else
    test_result_record PASS "$done_iters iterations: one stable booted deployment $BASE_ID (leftover process check omitted: no pgrep)"
fi
test_result_finish
