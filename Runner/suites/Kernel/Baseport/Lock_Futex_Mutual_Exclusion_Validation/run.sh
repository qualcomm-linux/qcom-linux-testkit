#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Futex mutual exclusion from user space: N processes (2 x online CPUs by
# default) each run M times "lock; non-atomic read-modify-write of a shared
# counter; unlock" with a lock word in a MAP_SHARED mapping that sleeps in
# FUTEX_WAIT and wakes with FUTEX_WAKE (kernel/futex/waitwake.c). The counter
# must equal N x M, no two workers may hold the lock at once, no wait may
# exceed the bound, and every waiter must return: no waiter sleeps while the
# word is free, and every FUTEX_WAIT that returned 0 matches a waiter that a
# FUTEX_WAKE dequeued.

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
. "$TOOLS/lib_lock.sh"

TESTNAME="Lock_Futex_Mutual_Exclusion_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

WORKERS=auto
ITERATIONS=10000
WAIT_BOUND_MS=10000
TIMEOUT=300

usage() {
    cat <<USAGE
Usage: $0 [options]

  --workers N|auto     Worker processes (default auto: 2 x online CPUs)
  --iterations M       Lock/increment/unlock rounds per worker (default $ITERATIONS)
  --wait-bound-ms MS   Longest acceptable wait for the lock, a generic bound
                       for a lost wakeup or starvation (default $WAIT_BOUND_MS)
  --timeout S          Limit for the whole run (default $TIMEOUT)
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --workers|--iterations|--wait-bound-ms|--timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
            case "$1" in
                --workers) WORKERS=$2 ;;
                --iterations) ITERATIONS=$2 ;;
                --wait-bound-ms) WAIT_BOUND_MS=$2 ;;
                --timeout) TIMEOUT=$2 ;;
            esac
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

lock_count_default "$WORKERS" 2 --workers
WORKERS=$LOCK_COUNT
WORKERS_SOURCE=$LOCK_COUNT_SOURCE
for spec in "--workers:$WORKERS:2" "--iterations:$ITERATIONS:1" "--wait-bound-ms:$WAIT_BOUND_MS:1" \
            "--timeout:$TIMEOUT:10"; do
    name=${spec%%:*}
    val=${spec#*:}
    lock_need_uint "$name" "${val%:*}" "${val#*:}" || test_result_finish FAIL "$LOCK_REASON"
done

ensure_reasonable_clock || log_warn "Wall clock still unset; durations use the monotonic clock"
wait_for_time_sync || log_warn "Time is not synchronized; durations use the monotonic clock"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Kernel $(uname -r), machine $(uname -m), workers=$WORKERS ($WORKERS_SOURCE), iterations=$ITERATIONS, wait bound ${WAIT_BOUND_MS} ms (generic), timeout ${TIMEOUT} s"

lock_client_prepare "$OUT_DIR"
case $? in
    0) ;;
    1|3) test_result_finish SKIP "$LOCK_REASON" ;;
    *) test_result_finish FAIL "$LOCK_REASON" ;;
esac

MARK=$(kernel_log_mark || printf '0\n')
lock_client_run mutex "$OUT_DIR" "$((TIMEOUT + 60))" mutex --workers "$WORKERS" \
    --iterations "$ITERATIONS" --wait-bound-ms "$WAIT_BOUND_MS" --timeout "$TIMEOUT" \
    --dir "$OUT_DIR/mutex"
case "$LOCK_CLIENT_STATUS" in
    OK|FAIL) ;;
    UNAVAILABLE) test_result_finish SKIP "Futex mutex client: $LOCK_CLIENT_REASON" ;;
    *) test_result_finish FAIL "Futex mutex client ended $LOCK_CLIENT_STATUS: $LOCK_CLIENT_REASON" ;;
esac
lock_record_checks "$LOCK_CLIENT_LOG"
[ "$LOCK_CHECKS_SEEN" -eq 5 ] ||
    test_result_record FAIL "The futex mutex client reported $LOCK_CHECKS_SEEN of 5 checks, see $LOCK_CLIENT_LOG"
log_info "Result: counter=$(lock_kv "$LOCK_CLIENT_LOG" mutex_counter)/$(lock_kv "$LOCK_CLIENT_LOG" mutex_expected) ops/s=$(lock_kv "$LOCK_CLIENT_LOG" mutex_ops_per_s) contended=$(lock_kv "$LOCK_CLIENT_LOG" mutex_contended) max_wait_ms=$(lock_kv "$LOCK_CLIENT_LOG" mutex_max_wait_ms) p99_wait_us=$(lock_kv "$LOCK_CLIENT_LOG" mutex_p99_wait_us) test-and-set=$(lock_kv "$LOCK_CLIENT_LOG" mutex_tas)"

lock_kernel_scan "$OUT_DIR/kernel-log" "$MARK"
case $? in
    0) test_result_record FAIL "Kernel logged $DMESG_ERROR_COUNT lock error line(s) or fault block(s) during the run, first: $DMESG_FIRST_ERROR" ;;
    1) test_result_record PASS "Kernel log clean of lock faults during the run" ;;
    *) log_warn "Kernel log unreadable (${DMESG_ACCESS_STATUS:-unknown}); the lock fault scan did not run" ;;
esac
test_result_finish
