#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1
. "$SCRIPT_DIR/../../../init_env" || exit 1
. "$TOOLS/functestlib.sh" || exit 1
. "$TOOLS/lib_ostree.sh" || exit 1

TEST_NAME="OSTree_Booted_Deployment_Concurrency"
RES_FILE="$SCRIPT_DIR/$TEST_NAME.res"
RESULTS_DIR="$SCRIPT_DIR/results"
test_result_init "$TEST_NAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

WORKERS="auto"
ROUNDS="3"
TIMEOUT_S="60"

usage() {
    cat <<USAGE
Usage: $0 [--workers N] [--rounds N] [--timeout N] [--help]
  --workers N|auto   overlapping clients (default auto, or 0: one per online CPU,
                     2 to 8, the upper end a generic bound)
  --rounds N   rounds of overlapping clients (default 3)
  --timeout N   per-round deadline in seconds (default 60)
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --workers)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "--workers needs a value"
            fi
            WORKERS="$2"
            shift 2
            ;;
        --rounds)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "--rounds needs a value"
            fi
            ROUNDS="$2"
            shift 2
            ;;
        --timeout)
            if [ $# -lt 2 ]; then
                test_result_finish FAIL "--timeout needs a value"
            fi
            TIMEOUT_S="$2"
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

case "$WORKERS" in
    auto) ;;
    ''|*[!0-9]*) test_result_finish FAIL "--workers must be an unsigned integer, got '$WORKERS'" ;;
esac
case "$ROUNDS" in
    ''|*[!0-9]*) test_result_finish FAIL "--rounds must be an unsigned integer, got '$ROUNDS'" ;;
esac
case "$TIMEOUT_S" in
    ''|*[!0-9]*) test_result_finish FAIL "--timeout must be an unsigned integer, got '$TIMEOUT_S'" ;;
esac
if [ "$ROUNDS" -lt 1 ]; then
    test_result_finish FAIL "--rounds must be at least 1, got $ROUNDS"
fi
if [ "$TIMEOUT_S" -lt 1 ]; then
    test_result_finish FAIL "--timeout must be at least 1 s, got $TIMEOUT_S"
fi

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
BASE_OUT="$RESULTS_DIR/ostree_admin_status.txt"
ostree_run_status "$BASE_OUT" 30
if [ "$OSTREE_TIMED_OUT" -eq 1 ] || [ "$OSTREE_RC" -ne 0 ]; then
    test_result_finish FAIL "baseline ostree admin status failed (exit $OSTREE_RC, timed out $OSTREE_TIMED_OUT)"
fi
ostree_parse_status "$BASE_OUT"
if [ "$OSTREE_BOOTED_COUNT" -ne 1 ]; then
    test_result_finish FAIL "baseline lists $OSTREE_BOOTED_COUNT booted deployments, expected 1"
fi
BASE_ID="$OSTREE_BOOTED_ID"
BASE_VER="$OSTREE_BOOTED_VERSION"
if [ "$WORKERS" = auto ] || [ "$WORKERS" -eq 0 ]; then
    WORKERS_NPROC=$(nproc 2>/dev/null || echo 2)
    WORKERS=$WORKERS_NPROC
    if [ "$WORKERS" -gt 8 ]; then
        WORKERS=8
    fi
    WORKERS_SRC="auto: nproc=$WORKERS_NPROC, bounded to 2..8 (generic bound)"
else
    WORKERS_SRC="--workers"
fi
if [ "$WORKERS" -lt 2 ]; then
    WORKERS=2
    WORKERS_SRC="$WORKERS_SRC, raised to the 2 clients an overlap needs"
fi
log_info "workers=$WORKERS ($WORKERS_SRC) rounds=$ROUNDS timeout=${TIMEOUT_S}s baseline id=$BASE_ID version='$BASE_VER'"

round=1
while [ "$round" -le "$ROUNDS" ]; do
    PIDS=""
    log_info "round $round: starting $WORKERS background clients: $OSTREE_BIN admin status >$RESULTS_DIR/conc_r${round}_w<N>.out (deadline ${TIMEOUT_S}s)"
    w=1
    while [ "$w" -le "$WORKERS" ]; do
        f="$RESULTS_DIR/conc_r${round}_w${w}"
        : >"$f.out"
        : >"$f.rc"
        ( "$OSTREE_BIN" admin status >"$f.out" 2>&1; echo "$?" >"$f.rc" ) &
        PIDS="$PIDS $!"
        w=$((w + 1))
    done
    start=$(get_monotonic_seconds)
    while :; do
        pending=0
        w=1
        while [ "$w" -le "$WORKERS" ]; do
            if [ ! -s "$RESULTS_DIR/conc_r${round}_w${w}.rc" ]; then
                pending=$((pending + 1))
            fi
            w=$((w + 1))
        done
        [ "$pending" -eq 0 ] && break
        if [ $(($(get_monotonic_seconds) - start)) -ge "$TIMEOUT_S" ]; then
            for pid in $PIDS; do
                pkill -P "$pid" 2>/dev/null
                kill "$pid" 2>/dev/null
            done
            test_result_finish FAIL "round $round: $pending of $WORKERS concurrent ostree admin status clients still running after ${TIMEOUT_S}s (hang or lock contention)"
        fi
        sleep 1
    done
    for pid in $PIDS; do
        wait "$pid" 2>/dev/null
    done
    w=1
    while [ "$w" -le "$WORKERS" ]; do
        f="$RESULTS_DIR/conc_r${round}_w${w}"
        rc=$(cat "$f.rc")
        ostree_parse_status "$f.out"
        log_info "round=$round worker=$w rc=$rc booted=$OSTREE_BOOTED_COUNT id=$OSTREE_BOOTED_ID version='$OSTREE_BOOTED_VERSION'"
        if [ "$rc" != 0 ] || [ "$OSTREE_BOOTED_COUNT" -ne 1 ] || [ "$OSTREE_BOOTED_ID" != "$BASE_ID" ] || [ "$OSTREE_BOOTED_VERSION" != "$BASE_VER" ]; then
            log_file_tail_with_label "OSTREE-WORKER-r${round}-w${w}" "$f.out" 40
            test_result_finish FAIL "round $round worker $w: exit=$rc booted=$OSTREE_BOOTED_COUNT id=$OSTREE_BOOTED_ID version='$OSTREE_BOOTED_VERSION', expected exit 0, 1 booted, $BASE_ID, '$BASE_VER'"
        fi
        w=$((w + 1))
    done
    test_result_record PASS "round $round: $WORKERS overlapping clients agree on $BASE_ID"
    round=$((round + 1))
done
test_result_finish
