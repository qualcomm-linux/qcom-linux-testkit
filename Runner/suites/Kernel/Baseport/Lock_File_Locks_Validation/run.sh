#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# File locks across processes (fs/locks.c): flock, POSIX fcntl and OFD locks.
# N processes (2 x online CPUs by default) increment a counter stored in a
# file under each lock kind, and under POSIX and OFD locks mixed (both live in
# the inode's POSIX list and conflict); the file must hold N x M. A held
# write range refuses overlapping read and write ranges, accepts the adjacent
# one, is reported by F_GETLK / F_OFD_GETLK and shows in /proc/locks; shared
# locks coexist and exclude a writer; flock and POSIX locks do not interact;
# every lock is released when its holder exits or is killed; closing another
# descriptor drops POSIX locks but not OFD locks; and a two-process POSIX
# cycle gets EDEADLK from posix_locks_deadlock() while /proc/locks shows the
# blocked request.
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

TESTNAME="Lock_File_Locks_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

WORKERS=auto
ITERATIONS=500
TIMEOUT=300

usage() {
    cat <<USAGE
Usage: $0 [options]

  --workers N|auto   Processes per counter round (default auto: 2 x online CPUs)
  --iterations M     Locked increments per process and round (default $ITERATIONS)
  --timeout S        Limit for each counter round (default $TIMEOUT)
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --workers|--iterations|--timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
            case "$1" in
                --workers) WORKERS=$2 ;;
                --iterations) ITERATIONS=$2 ;;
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
for spec in "--workers:$WORKERS:2" "--iterations:$ITERATIONS:1" "--timeout:$TIMEOUT:10"; do
    name=${spec%%:*}
    val=${spec#*:}
    lock_need_uint "$name" "${val%:*}" "${val#*:}" || test_result_finish FAIL "$LOCK_REASON"
done

ensure_reasonable_clock || log_warn "Wall clock still unset; durations use the monotonic clock"
wait_for_time_sync || log_warn "Time is not synchronized; durations use the monotonic clock"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Kernel $(uname -r), workers=$WORKERS ($WORKERS_SOURCE), iterations=$ITERATIONS, round timeout ${TIMEOUT} s, lock files on $(df -P "$OUT_DIR" 2>/dev/null | awk 'NR == 2 { print $1 " " $6 }')"
if [ ! -r /proc/locks ]; then
    test_result_finish SKIP "/proc/locks is not readable: fs/locks.c builds it with CONFIG_FILE_LOCKING and CONFIG_PROC_FS; kernel config $(kernel_config_value CONFIG_FILE_LOCKING 2>/dev/null || printf 'CONFIG_FILE_LOCKING unreadable')"
fi

lock_client_prepare "$OUT_DIR"
case $? in
    0) ;;
    1|3) test_result_finish SKIP "$LOCK_REASON" ;;
    *) test_result_finish FAIL "$LOCK_REASON" ;;
esac

MARK=$(kernel_log_mark || printf '0\n')
lock_client_run filelocks "$OUT_DIR" "$((TIMEOUT * 4 + 120))" filelocks --dir "$OUT_DIR/filelocks" \
    --workers "$WORKERS" --iterations "$ITERATIONS" --timeout "$TIMEOUT"
case "$LOCK_CLIENT_STATUS" in
    OK|FAIL) ;;
    UNAVAILABLE) test_result_finish SKIP "File lock client: $LOCK_CLIENT_REASON" ;;
    *) test_result_finish FAIL "File lock client ended $LOCK_CLIENT_STATUS: $LOCK_CLIENT_REASON" ;;
esac
lock_record_checks "$LOCK_CLIENT_LOG"
# flock and POSIX give 17 checks; OFD locks add 10 (skipped only off LP64).
EXPECTED=17
case "$(lock_kv "$LOCK_CLIENT_LOG" filelocks_ofd)" in
    yes) EXPECTED=27 ;;
    *) log_warn "OFD locks not exercised: $(lock_kv "$LOCK_CLIENT_LOG" filelocks_ofd)" ;;
esac
[ "$LOCK_CHECKS_SEEN" -eq "$EXPECTED" ] ||
    test_result_record FAIL "The file lock client reported $LOCK_CHECKS_SEEN of $EXPECTED checks, see $LOCK_CLIENT_LOG"

lock_kernel_scan "$OUT_DIR/kernel-log" "$MARK"
case $? in
    0) test_result_record FAIL "Kernel logged $DMESG_ERROR_COUNT lock error line(s) or fault block(s) during the run, first: $DMESG_FIRST_ERROR" ;;
    1) test_result_record PASS "Kernel log clean of lock faults during the run" ;;
    *) log_warn "Kernel log unreadable (${DMESG_ACCESS_STATUS:-unknown}); the lock fault scan did not run" ;;
esac
test_result_finish
