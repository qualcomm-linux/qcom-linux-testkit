#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    CDPATH='' cd "$(dirname "$0")" && pwd -P
)" || exit 1

INIT_ENV=""
SEARCH="$SCRIPT_DIR"
while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH") || exit 1
done

if [ -z "$INIT_ENV" ]; then
    printf '[ERROR] Could not find init_env (starting at %s)\n' "$SCRIPT_DIR" >&2
    exit 1
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV" || exit 1
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV" || exit 1
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh" || exit 1
# shellcheck disable=SC1091
. "$TOOLS/lib_strace.sh" || exit 1

TESTNAME="Strace_Filter_Validation"
RES_FILE="$PWD/${TESTNAME}.res"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

usage() {
    cat <<USAGE
Usage: $0 [options]
  --require-strace BOOL       fail instead of skip when strace is absent (default true)
  --timeout N                 bound in seconds for each traced command (default 30)
  -h, --help                  show this help
USAGE
}

REQUIRE_STRACE="true"
CASE_TIMEOUT="30"
SUITE_PIDS=""

while [ $# -gt 0 ]; do
    case "$1" in
        --require-strace)
            [ $# -ge 2 ] || test_result_finish FAIL "--require-strace requires a value"
            REQUIRE_STRACE=$2
            shift 2
            ;;
        --timeout)
            [ $# -ge 2 ] || test_result_finish FAIL "--timeout requires a value"
            CASE_TIMEOUT=$2
            shift 2
            ;;
        -h|--help)
            usage
            test_result_finish SKIP "help requested, nothing was run"
            ;;
        *)
            usage
            test_result_finish FAIL "Unknown option: $1"
            ;;
    esac
done
case "$CASE_TIMEOUT" in
    ''|*[!0-9]*) test_result_finish FAIL "--timeout must be an unsigned integer, got '$CASE_TIMEOUT'" ;;
esac

suite_cleanup() {
    for sc_pid in $SUITE_PIDS; do
        strace_stop "$sc_pid"
    done
    SUITE_PIDS=""
    strace_stop_sleeper
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=suite_cleanup

RUN_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Could not create a unique diagnostics directory"
WORK="$RUN_DIR/work"
mkdir -p "$WORK" || test_result_finish FAIL "Could not create $WORK"

capture_kernel_diagnostics() {
    scan_dmesg_errors "$RUN_DIR/kernel" "ptrace|strace" "" || true
    if [ "${DMESG_ACCESS_STATUS:-unavailable}" != "available" ]; then
        log_warn "Kernel-log diagnostics unavailable (status=${DMESG_ACCESS_STATUS:-unavailable})"
    fi
}

log_info "Starting $TESTNAME"
strace_prereq "$RUN_DIR" "$REQUIRE_STRACE"

# check_ok DESCRIPTION RC: record PASS/FAIL for a helper return code.
check_ok() {
    if [ "$2" -eq 0 ]; then
        test_result_record PASS "$1"
    else
        test_result_record FAIL "$1: $(strace_reason)"
    fi
}

TOKEN="flt_tok_$$"
LONGV="0123456789abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ-end_marker"
F="$WORK/f.txt"

# run_case NAME STRACE_ARGS...: trace the workload, set CASE_RC and CASE_LOG.
run_case() {
    rcn=$1
    shift
    CASE_LOG="$WORK/$rcn.log"
    rm -f "$CASE_LOG" "$F"
    log_info "case $rcn: strace -f -o $CASE_LOG $* -- sh -c 'echo $TOKEN > F; cat F > /dev/null'"
    CASE_RC=0
    strace_bounded "$CASE_TIMEOUT" "$WORK/$rcn.out" "$WORK/$rcn.err" \
        "$STRACE_BIN" -f -o "$CASE_LOG" "$@" -- sh -c "echo $TOKEN > $F; cat $F > /dev/null" || CASE_RC=$?
    CASE_SET=$(strace_syscall_set "$CASE_LOG")
    log_info "case $rcn: exit=$CASE_RC syscalls in log: ${CASE_SET:-none}"
}
has_sc() { case " $CASE_SET " in *" $1 "*) return 0 ;; esac; return 1; }

run_case only_openat -e trace=openat
if [ "$CASE_RC" -eq 0 ] && [ "$CASE_SET" = "openat " ]; then
    test_result_record PASS "trace=openat logs only openat"
else
    strace_dump LOG "$CASE_LOG" 8
    test_result_record FAIL "trace=openat: exit $CASE_RC, syscall set '$CASE_SET' (expected exactly 'openat')"
fi

run_case list -e trace=execve,write
if [ "$CASE_RC" -eq 0 ] && has_sc execve && has_sc write && ! has_sc openat && ! has_sc read; then
    test_result_record PASS "trace=execve,write logs both and nothing else"
else
    strace_dump LOG "$CASE_LOG" 8
    test_result_record FAIL "trace=execve,write: exit $CASE_RC, syscall set '$CASE_SET'"
fi

run_case negate -e 'trace=!write'
if [ "$CASE_RC" -eq 0 ] && has_sc execve && has_sc openat && ! has_sc write; then
    test_result_record PASS "trace=!write logs other syscalls and no write"
else
    strace_dump LOG "$CASE_LOG" 8
    test_result_record FAIL "trace=!write: exit $CASE_RC, syscall set '$CASE_SET' (write must be absent, execve/openat present)"
fi

run_case fileclass -e trace=file
if [ "$CASE_RC" -eq 0 ] && has_sc execve && has_sc openat && ! has_sc write; then
    test_result_record PASS "trace=file logs path-taking syscalls (execve, openat) and no write"
else
    strace_dump LOG "$CASE_LOG" 8
    test_result_record FAIL "trace=file: exit $CASE_RC, syscall set '$CASE_SET'"
fi

run_case none -e trace=none
if [ "$CASE_RC" -eq 0 ] && [ -z "$CASE_SET" ]; then
    test_result_record PASS "trace=none logs no syscall"
else
    strace_dump LOG "$CASE_LOG" 8
    test_result_record FAIL "trace=none: exit $CASE_RC, syscall set '$CASE_SET' (expected empty)"
fi

log_info "case status=failed"
if "$STRACE_BIN" -o /dev/null -e status=failed -- true >/dev/null 2>&1; then
    rc=0
    strace_bounded "$CASE_TIMEOUT" "$WORK/o" "$WORK/e" "$STRACE_BIN" -o "$WORK/failed.log" -e status=failed -- cat "/nonexistent_strace_$$" || rc=$?
    strace_dump FAILED-LOG "$WORK/failed.log" 8
    nrec=$(grep -cE '^[a-z_0-9]+\(' "$WORK/failed.log" 2>/dev/null)
    nbad=$(grep -E '^[a-z_0-9]+\(' "$WORK/failed.log" 2>/dev/null | grep -vcE '= -1 ')
    log_info "cat of a missing file exit=$rc records=${nrec:-0} records-without-error=${nbad:-0}"
    if [ "${nrec:-0}" -ge 1 ] && [ "${nbad:-1}" -eq 0 ] && grep -q ENOENT "$WORK/failed.log"; then
        test_result_record PASS "status=failed logs only failing calls and includes the ENOENT open"
    else
        test_result_record FAIL "status=failed: records=${nrec:-0}, non-failing=${nbad:-?}, ENOENT present: $(grep -c ENOENT "$WORK/failed.log" 2>/dev/null)"
    fi
else
    test_result_record SKIP "this strace build does not support -e status="
fi

log_info "case -s string limit"
for lim in 16 200; do
    rm -f "$F"
    rc=0
    strace_bounded "$CASE_TIMEOUT" "$WORK/o" "$WORK/e" "$STRACE_BIN" -f -s "$lim" -o "$WORK/s$lim.log" -e trace=write -- sh -c "echo $LONGV > $F" || rc=$?
    line=$(grep -F 'write(' "$WORK/s$lim.log" | grep -E 'end_marker|0123' | sed -n '1p')
    log_info "-s $lim exit=$rc record: $line"
    if [ "$lim" -eq 16 ]; then
        case "$line" in
            *end_marker*|'') test_result_record FAIL "-s 16 should truncate the string (record: '$line')" ;;
            *'"...'*|*'..., '*) test_result_record PASS "-s 16 truncates the write payload with an ellipsis" ;;
            *) test_result_record FAIL "-s 16 record has no truncation marker: '$line'" ;;
        esac
    else
        case "$line" in
            *"$LONGV"*) test_result_record PASS "-s 200 logs the full ${#LONGV}-byte payload" ;;
            *) test_result_record FAIL "-s 200 did not log the full payload: '$line'" ;;
        esac
    fi
done

run_case timing -T -tt -e trace=execve
if [ "$CASE_RC" -eq 0 ] && grep -Eq '[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\.[0-9]+' "$CASE_LOG" && grep -Eq '<[0-9]+\.[0-9]+>$' "$CASE_LOG"; then
    test_result_record PASS "-tt adds wall-clock stamps and -T adds a <duration>"
else
    strace_dump LOG "$CASE_LOG" 5
    test_result_record FAIL "-T/-tt: exit $CASE_RC, timestamp or duration missing in the log"
fi

log_info "case -ff per-process files"
rm -f "$WORK"/ff.log.*
rc=0
strace_bounded "$CASE_TIMEOUT" "$WORK/o" "$WORK/e" "$STRACE_BIN" -ff -o "$WORK/ff.log" -e trace=execve -- sh -c 'sh -c "exit 0"; sh -c "exit 0"' || rc=$?
nfiles=$(find "$WORK" -maxdepth 1 -name 'ff.log.*' | awk 'END { print NR }')
log_info "-ff exit=$rc files=$nfiles"
for ff in "$WORK"/ff.log.*; do
    [ -f "$ff" ] && log_info "$ff execve=$(grep -c 'execve(' "$ff")"
done
if [ "$rc" -eq 0 ] && [ "$nfiles" -ge 2 ]; then
    test_result_record PASS "-ff wrote one log per traced process ($nfiles files)"
else
    test_result_record FAIL "-ff: exit $rc and $nfiles per-process files (>=2 expected)"
fi

log_info "case fault injection (write -> EIO)"
if "$STRACE_BIN" -o /dev/null -e inject=write:error=EIO:when=999999 -- true >/dev/null 2>&1; then
    rm -f "$F"
    echo "$TOKEN" > "$F"
    rc=0
    strace_bounded "$CASE_TIMEOUT" "$WORK/inj.out" "$WORK/inj.err" "$STRACE_BIN" -f -o "$WORK/inj.log" -e trace=write -e inject=write:error=EIO -- sh -c "cat $F > /dev/null; echo rc=\$?" || rc=$?
    strace_dump INJ-LOG "$WORK/inj.log" 6
    strace_dump INJ-ERR "$WORK/inj.err" 4
    if grep -q 'EIO' "$WORK/inj.log"; then
        test_result_record PASS "inject=write:error=EIO made the traced writes fail with EIO in the log"
    else
        test_result_record FAIL "inject=write:error=EIO: no EIO record in the log (exit $rc)"
    fi
else
    test_result_record SKIP "this strace build does not support -e inject="
fi

capture_kernel_diagnostics
test_result_finish
