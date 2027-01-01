#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Futex priority inheritance from user space (kernel/futex/pi.c,
# kernel/locking/rtmutex.c): a low SCHED_FIFO holder takes a FUTEX_LOCK_PI
# word, a medium SCHED_FIFO CPU hog on the same CPU starves it, then a high
# SCHED_FIFO waiter blocks in FUTEX_LOCK_PI. The holder must run boosted to
# the waiter's priority (its own /proc/<tid>/sched prio and /proc/<tid>/stat
# priority), hand the lock over so the futex word carries the waiter's TID,
# and drop back to its own priority after FUTEX_UNLOCK_PI; the waiter must
# get the lock within the bound. A relock by the owner returns EDEADLK, an
# unlock by a non-owner EPERM and a trylock of the held word EWOULDBLOCK.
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

TESTNAME="Lock_Futex_PI_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

CPU=auto
HOLD_MS=200
WAIT_BOUND_MS=3000
HOG_MAX_MS=5000

usage() {
    cat <<USAGE
Usage: $0 [options]

  --cpu N|auto        CPU the holder, hog and waiter share (default auto: the
                      highest CPU this process may run on)
  --hold-ms MS        Time the boosted holder keeps the lock (default $HOLD_MS)
  --wait-bound-ms MS  Longest acceptable FUTEX_LOCK_PI wait of the waiter,
                      --hold-ms plus a generic scheduling slack (default $WAIT_BOUND_MS)
  --hog-max-ms MS     Upper bound of the medium-priority CPU hog (default $HOG_MAX_MS)
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --cpu|--hold-ms|--wait-bound-ms|--hog-max-ms)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
            case "$1" in
                --cpu) CPU=$2 ;;
                --hold-ms) HOLD_MS=$2 ;;
                --wait-bound-ms) WAIT_BOUND_MS=$2 ;;
                --hog-max-ms) HOG_MAX_MS=$2 ;;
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

for spec in "--hold-ms:$HOLD_MS:1" "--wait-bound-ms:$WAIT_BOUND_MS:1" "--hog-max-ms:$HOG_MAX_MS:100"; do
    name=${spec%%:*}
    val=${spec#*:}
    lock_need_uint "$name" "${val%:*}" "${val#*:}" || test_result_finish FAIL "$LOCK_REASON"
done
case "$CPU" in
    auto|''|null) CPU_ARGS="" ;;
    *)
        lock_need_uint --cpu "$CPU" 0 || test_result_finish FAIL "$LOCK_REASON"
        CPU_ARGS="--cpu $CPU"
        ;;
esac
[ "$WAIT_BOUND_MS" -gt "$HOLD_MS" ] ||
    test_result_finish FAIL "--wait-bound-ms $WAIT_BOUND_MS must exceed --hold-ms $HOLD_MS, the holder keeps the lock that long"
[ "$HOG_MAX_MS" -gt "$WAIT_BOUND_MS" ] ||
    test_result_finish FAIL "--hog-max-ms $HOG_MAX_MS must exceed --wait-bound-ms $WAIT_BOUND_MS, the hog must outlast the waiter"

ensure_reasonable_clock || log_warn "Wall clock still unset; durations use the monotonic clock"
wait_for_time_sync || log_warn "Time is not synchronized; durations use the monotonic clock"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Kernel $(uname -r), cpu=${CPU}, hold ${HOLD_MS} ms, wait bound ${WAIT_BOUND_MS} ms (generic), hog bound ${HOG_MAX_MS} ms"

lock_client_prepare "$OUT_DIR"
case $? in
    0) ;;
    1|3) test_result_finish SKIP "$LOCK_REASON" ;;
    *) test_result_finish FAIL "$LOCK_REASON" ;;
esac
PI_PROBE=$(lock_kv "$LOCK_CLIENT_LOG" futex_pi)
if [ "$PI_PROBE" != yes ]; then
    PI_CONFIG=$(kernel_config_value CONFIG_FUTEX_PI 2>/dev/null) || PI_CONFIG="CONFIG_FUTEX_PI unreadable"
    case "$PI_CONFIG" in
        CONFIG_FUTEX_PI=y)
            test_result_finish FAIL "The kernel builds $PI_CONFIG but FUTEX_TRYLOCK_PI on a free word gave: $PI_PROBE"
            ;;
    esac
    test_result_finish SKIP "PI futexes are not available ($PI_CONFIG; FUTEX_TRYLOCK_PI: $PI_PROBE): kernel/futex/pi.c is built with CONFIG_FUTEX_PI (FUTEX && RT_MUTEXES)"
fi
log_info "sched_rt_runtime_us=$(cat /proc/sys/kernel/sched_rt_runtime_us 2>/dev/null || printf unknown) (RT throttling can delay, not break, the boost)"

MARK=$(kernel_log_mark || printf '0\n')
# Word splitting of CPU_ARGS is intended: empty or "--cpu N".
# shellcheck disable=SC2086
lock_client_run pi "$OUT_DIR" "$(((HOG_MAX_MS + WAIT_BOUND_MS) / 1000 + 60))" pi $CPU_ARGS \
    --hold-ms "$HOLD_MS" --wait-bound-ms "$WAIT_BOUND_MS" --hog-max-ms "$HOG_MAX_MS"
case "$LOCK_CLIENT_STATUS" in
    OK|FAIL) ;;
    UNAVAILABLE) test_result_finish SKIP "PI futex client: $LOCK_CLIENT_REASON" ;;
    *) test_result_finish FAIL "PI futex client ended $LOCK_CLIENT_STATUS: $LOCK_CLIENT_REASON" ;;
esac
lock_record_checks "$LOCK_CLIENT_LOG"
[ "$LOCK_CHECKS_SEEN" -eq 11 ] ||
    test_result_record FAIL "The PI futex client reported $LOCK_CHECKS_SEEN of 11 checks, see $LOCK_CLIENT_LOG"

lock_kernel_scan "$OUT_DIR/kernel-log" "$MARK"
case $? in
    0) test_result_record FAIL "Kernel logged $DMESG_ERROR_COUNT lock error line(s) or fault block(s) during the run, first: $DMESG_FIRST_ERROR" ;;
    1) test_result_record PASS "Kernel log clean of lock faults during the run" ;;
    *) log_warn "Kernel log unreadable (${DMESG_ACCESS_STATUS:-unknown}); the lock fault scan did not run" ;;
esac
test_result_finish
