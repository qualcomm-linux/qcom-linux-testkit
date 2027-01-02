#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Mixed multi-process load on the kernel's sleeping locks and spinlocks, sized
# from the online CPU count, for one window:
#  - rename, link, cross-directory rename, unlink and atomic replace of each
#    worker's own files in shared directories (fs/namei.c lock_rename,
#    directory i_rwsem, s_vfs_rename_mutex, the dcache rename_lock);
#  - threads of one process mapping, faulting, verifying, zapping with
#    MADV_DONTNEED and unmapping anonymous memory while another thread reads
#    /proc/self/maps (mm/mmap_lock.c, per-VMA locks);
#  - pipe ping-pong pairs and PIPE_BUF-record fan-in (fs/pipe.c pipe->mutex);
#  - the futex mutex of Lock_Futex_Mutual_Exclusion_Validation at the same
#    time (kernel/futex).
# Every worker keeps its own invariant (file set and contents, memory
# contents, message and record order), no worker may stall, and the kernel
# log of the window must carry no hung task, soft or hard lockup, RCU stall,
# spinlock or rwsem debug report, lockdep report or BUG/WARNING in the lock
# code. The debug image (kernel/configs/debug.config) adds the detectors.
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

TESTNAME="Lock_Kernel_Paths_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

SECONDS_RUN=60
CPUS=auto
STALL_S=20
WAIT_BOUND_MS=10000

usage() {
    cat <<USAGE
Usage: $0 [options]

  --seconds S         Length of the load window (default $SECONDS_RUN)
  --cpus N|auto       Capacity the load is sized for (default auto: online CPUs).
                      Per CPU: one file worker, one memory thread, one pipe
                      fan-in writer and two futex workers; one pipe pair and
                      one memory process per two CPUs.
  --stall-s S         A worker without progress for this long is stalled, a
                      generic bound (default $STALL_S)
  --wait-bound-ms MS  Futex wait bound, as in the mutual exclusion suite
                      (default $WAIT_BOUND_MS)
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --seconds|--cpus|--stall-s|--wait-bound-ms)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
            case "$1" in
                --seconds) SECONDS_RUN=$2 ;;
                --cpus) CPUS=$2 ;;
                --stall-s) STALL_S=$2 ;;
                --wait-bound-ms) WAIT_BOUND_MS=$2 ;;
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

lock_count_default "$CPUS" 1 --cpus
CPUS=$LOCK_COUNT
CPUS_SOURCE=$LOCK_COUNT_SOURCE
for spec in "--seconds:$SECONDS_RUN:5" "--cpus:$CPUS:1" "--stall-s:$STALL_S:2" "--wait-bound-ms:$WAIT_BOUND_MS:1"; do
    name=${spec%%:*}
    val=${spec#*:}
    lock_need_uint "$name" "${val%:*}" "${val#*:}" || test_result_finish FAIL "$LOCK_REASON"
done
HALF=$(((CPUS + 1) / 2))
FS_WORKERS=$CPUS
MM_PROCS=$HALF
MM_THREADS=$(((CPUS + MM_PROCS - 1) / MM_PROCS))
PIPE_PAIRS=$HALF
PIPE_WRITERS=$CPUS
FUTEX_WORKERS=$((CPUS * 2))

ensure_reasonable_clock || log_warn "Wall clock still unset; durations use the monotonic clock"
wait_for_time_sync || log_warn "Time is not synchronized; durations use the monotonic clock"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Kernel $(uname -r), capacity $CPUS CPUs ($CPUS_SOURCE), window ${SECONDS_RUN} s, stall bound ${STALL_S} s (generic)"
log_info "Load: fs_workers=$FS_WORKERS mm_procs=$MM_PROCS x mm_threads=$MM_THREADS pipe_pairs=$PIPE_PAIRS pipe_writers=$PIPE_WRITERS futex_workers=$FUTEX_WORKERS"
lock_detector_inventory

lock_client_prepare "$OUT_DIR"
case $? in
    0) ;;
    1|3) test_result_finish SKIP "$LOCK_REASON" ;;
    *) test_result_finish FAIL "$LOCK_REASON" ;;
esac

cleanup() {
    if [ -n "${FUTEX_PID:-}" ] && kill -0 "$FUTEX_PID" 2>/dev/null; then
        kill "$FUTEX_PID" 2>/dev/null
        wait "$FUTEX_PID" 2>/dev/null
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "Kernel lock path concurrency interrupted"' HUP INT TERM

MARK=$(kernel_log_mark || printf '0\n')
CLIENT_TIMEOUT=$((SECONDS_RUN + STALL_S + 90))
lock_client_start futex "$OUT_DIR" "$CLIENT_TIMEOUT" mutex --workers "$FUTEX_WORKERS" \
    --seconds "$SECONDS_RUN" --wait-bound-ms "$WAIT_BOUND_MS" --timeout "$((SECONDS_RUN + 60))" \
    --dir "$OUT_DIR/futex" --label futex
FUTEX_PID=$LOCK_CLIENT_PID
lock_client_run paths "$OUT_DIR" "$CLIENT_TIMEOUT" paths --dir "$OUT_DIR/paths" \
    --seconds "$SECONDS_RUN" --fs-workers "$FS_WORKERS" --mm-procs "$MM_PROCS" \
    --mm-threads "$MM_THREADS" --pipe-pairs "$PIPE_PAIRS" --pipe-writers "$PIPE_WRITERS" \
    --stall-s "$STALL_S"
PATHS_STATUS=$LOCK_CLIENT_STATUS
PATHS_REASON=$LOCK_CLIENT_REASON
PATHS_LOG=$LOCK_CLIENT_LOG
lock_client_finish futex "$OUT_DIR" "$FUTEX_PID" "$CLIENT_TIMEOUT"
FUTEX_PID=""
FUTEX_STATUS=$LOCK_CLIENT_STATUS
FUTEX_REASON=$LOCK_CLIENT_REASON
FUTEX_LOG=$LOCK_CLIENT_LOG

for group in paths futex; do
    if [ "$group" = paths ]; then
        st=$PATHS_STATUS; why=$PATHS_REASON; log=$PATHS_LOG; want=$((FS_WORKERS + MM_PROCS + PIPE_PAIRS + 1))
    else
        st=$FUTEX_STATUS; why=$FUTEX_REASON; log=$FUTEX_LOG; want=5
    fi
    case "$st" in
        OK|FAIL)
            lock_record_checks "$log" "$group/"
            [ "$LOCK_CHECKS_SEEN" -eq "$want" ] ||
                test_result_record FAIL "The $group client reported $LOCK_CHECKS_SEEN of $want checks, see $log"
            ;;
        UNAVAILABLE) test_result_finish SKIP "The $group load client: $why" ;;
        *) test_result_record FAIL "The $group load client ended $st: $why" ;;
    esac
done
log_info "Futex during the window: rounds=$(lock_kv "$FUTEX_LOG" futex_done) ops/s=$(lock_kv "$FUTEX_LOG" futex_ops_per_s) max_wait_ms=$(lock_kv "$FUTEX_LOG" futex_max_wait_ms)"

lock_kernel_scan "$OUT_DIR/kernel-log" "$MARK"
case $? in
    0) test_result_record FAIL "Kernel logged $DMESG_ERROR_COUNT lock error line(s) or fault block(s) during the load window (detectors: ${LOCK_DETECTORS:-none}), first: $DMESG_FIRST_ERROR" ;;
    1) test_result_record PASS "Kernel log of the load window is clean of hung tasks, lockups, RCU stalls and lock debug reports (detectors: ${LOCK_DETECTORS:-none})" ;;
    *) test_result_record FAIL "Kernel log unreadable (${DMESG_ACCESS_STATUS:-unknown}, see ${DMESG_ACCESS_LOG:-the kernel-log directory}); the lock fault assertion of the window cannot be evaluated" ;;
esac
test_result_finish
