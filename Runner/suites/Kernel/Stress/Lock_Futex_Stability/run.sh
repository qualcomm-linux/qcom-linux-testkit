#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeat the futex mutual exclusion run of
# Lock_Futex_Mutual_Exclusion_Validation and the file lock run of
# Lock_File_Locks_Validation for --iterations rounds. Each round gets its own
# verdict: every client check passes, no /proc/locks entry outlives the round
# on the round's files, and the round's kernel log window carries no lock
# fault. The suite passes when every round is clean.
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

TESTNAME="Lock_Futex_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

ITERATIONS=10
WORKERS=auto
MUTEX_ITERATIONS=3000
FILE_ITERATIONS=200
WAIT_BOUND_MS=10000
ROUND_TIMEOUT=120

usage() {
    cat <<USAGE
Usage: $0 [options]

  --iterations N        Rounds of the futex and file lock runs (default $ITERATIONS)
  --workers N|auto      Processes in each run (default auto: 2 x online CPUs)
  --mutex-iterations M  Futex lock/increment/unlock rounds per worker (default $MUTEX_ITERATIONS)
  --file-iterations M   Locked file increments per worker and lock kind (default $FILE_ITERATIONS)
  --wait-bound-ms MS    Futex wait bound, a generic bound (default $WAIT_BOUND_MS)
  --round-timeout S     Limit for each client run (default $ROUND_TIMEOUT)
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--workers|--mutex-iterations|--file-iterations|--wait-bound-ms|--round-timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --workers) WORKERS=$2 ;;
                --mutex-iterations) MUTEX_ITERATIONS=$2 ;;
                --file-iterations) FILE_ITERATIONS=$2 ;;
                --wait-bound-ms) WAIT_BOUND_MS=$2 ;;
                --round-timeout) ROUND_TIMEOUT=$2 ;;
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
for spec in "--iterations:$ITERATIONS:1" "--workers:$WORKERS:2" "--mutex-iterations:$MUTEX_ITERATIONS:1" \
            "--file-iterations:$FILE_ITERATIONS:1" "--wait-bound-ms:$WAIT_BOUND_MS:1" \
            "--round-timeout:$ROUND_TIMEOUT:10"; do
    name=${spec%%:*}
    val=${spec#*:}
    lock_need_uint "$name" "${val%:*}" "${val#*:}" || test_result_finish FAIL "$LOCK_REASON"
done

ensure_reasonable_clock || log_warn "Wall clock still unset; durations use the monotonic clock"
wait_for_time_sync || log_warn "Time is not synchronized; durations use the monotonic clock"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Kernel $(uname -r), rounds=$ITERATIONS, workers=$WORKERS ($WORKERS_SOURCE), futex rounds/worker=$MUTEX_ITERATIONS, file increments/worker=$FILE_ITERATIONS, wait bound ${WAIT_BOUND_MS} ms (generic)"

lock_client_prepare "$OUT_DIR"
case $? in
    0) ;;
    1|3) test_result_finish SKIP "$LOCK_REASON" ;;
    *) test_result_finish FAIL "$LOCK_REASON" ;;
esac

START=$(get_monotonic_seconds)
clean_rounds=0
i=1
while [ "$i" -le "$ITERATIONS" ]; do
    rdir="$OUT_DIR/round$i"
    mkdir -p "$rdir" || test_result_finish FAIL "Cannot create $rdir"
    log_info "===== Round $i/$ITERATIONS ====="
    MARK=$(kernel_log_mark || printf '0\n')
    problems=""
    lock_client_run mutex "$rdir" "$((ROUND_TIMEOUT + 30))" mutex --workers "$WORKERS" \
        --iterations "$MUTEX_ITERATIONS" --wait-bound-ms "$WAIT_BOUND_MS" --timeout "$ROUND_TIMEOUT" \
        --dir "$rdir/mutex"
    case "$LOCK_CLIENT_STATUS" in
        OK|FAIL)
            lock_record_checks "$LOCK_CLIENT_LOG" "" count
            [ "$LOCK_CHECKS_FAILED" -eq 0 ] || problems="$problems; futex: $LOCK_CHECKS_FIRST_FAIL"
            [ "$LOCK_CHECKS_SEEN" -eq 5 ] || problems="$problems; futex: $LOCK_CHECKS_SEEN of 5 checks"
            mutex_note="futex counter $(lock_kv "$LOCK_CLIENT_LOG" mutex_counter)/$(lock_kv "$LOCK_CLIENT_LOG" mutex_expected) max_wait_ms=$(lock_kv "$LOCK_CLIENT_LOG" mutex_max_wait_ms)"
            ;;
        UNAVAILABLE) test_result_finish SKIP "Futex mutex client: $LOCK_CLIENT_REASON" ;;
        *) problems="$problems; futex client ended $LOCK_CLIENT_STATUS: $LOCK_CLIENT_REASON"; mutex_note="futex client $LOCK_CLIENT_STATUS" ;;
    esac
    lock_client_run filelocks "$rdir" "$((ROUND_TIMEOUT * 4 + 60))" filelocks --dir "$rdir/filelocks" \
        --workers "$WORKERS" --iterations "$FILE_ITERATIONS" --timeout "$ROUND_TIMEOUT"
    case "$LOCK_CLIENT_STATUS" in
        OK|FAIL)
            lock_record_checks "$LOCK_CLIENT_LOG" "" count
            want=17
            [ "$(lock_kv "$LOCK_CLIENT_LOG" filelocks_ofd)" = yes ] && want=27
            [ "$LOCK_CHECKS_FAILED" -eq 0 ] || problems="$problems; file locks: $LOCK_CHECKS_FIRST_FAIL"
            [ "$LOCK_CHECKS_SEEN" -eq "$want" ] || problems="$problems; file locks: $LOCK_CHECKS_SEEN of $want checks"
            file_note="file lock checks $((LOCK_CHECKS_SEEN - LOCK_CHECKS_FAILED))/$LOCK_CHECKS_SEEN"
            ;;
        UNAVAILABLE) test_result_finish SKIP "File lock client: $LOCK_CLIENT_REASON" ;;
        *) problems="$problems; file lock client ended $LOCK_CLIENT_STATUS: $LOCK_CLIENT_REASON"; file_note="file lock client $LOCK_CLIENT_STATUS" ;;
    esac
    lock_proc_locks_in_dir "$rdir/filelocks" "$rdir/leaked-locks.txt"
    case $? in
        0) problems="$problems; /proc/locks still holds $(wc -l <"$rdir/leaked-locks.txt" | tr -d ' ') lock(s) on the round's files: $(head -n 1 "$rdir/leaked-locks.txt")" ;;
        2) problems="$problems; /proc/locks or $rdir/filelocks unreadable after the round" ;;
    esac
    lock_kernel_scan "$rdir/kernel-log" "$MARK"
    case $? in
        0) problems="$problems; kernel logged $DMESG_ERROR_COUNT lock error line(s) or fault block(s), first: $DMESG_FIRST_ERROR" ;;
        2) log_warn "Round $i: kernel log unreadable (${DMESG_ACCESS_STATUS:-unknown}); the lock fault scan did not run" ;;
    esac
    if [ -z "$problems" ]; then
        clean_rounds=$((clean_rounds + 1))
        test_result_record PASS "Round $i/$ITERATIONS clean: $mutex_note, $file_note, no leaked /proc/locks entry"
    else
        test_result_record FAIL "Round $i/$ITERATIONS: ${problems#; }"
    fi
    i=$((i + 1))
done
log_info "Clean rounds: $clean_rounds/$ITERATIONS in $(($(get_monotonic_seconds) - START)) s"
test_result_finish
