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

TESTNAME="Strace_Error_Validation"
RES_FILE="$PWD/${TESTNAME}.res"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

usage() {
    cat <<USAGE
Usage: $0 [options]
  --require-strace BOOL       fail instead of skip when strace is absent (default true)
  --timeout N                 bound in seconds for each strace command (default 30)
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

MARK="$WORK/marker"

# expect_error NAME PATTERN STRACE_ARGS...: non-zero exit and PATTERN in stderr.
expect_error() {
    ee_name=$1
    ee_pat=$2
    shift 2
    rm -f "$MARK"
    log_info "case $ee_name: strace $*"
    ee_rc=0
    strace_bounded "$CASE_TIMEOUT" "$WORK/$ee_name.out" "$WORK/$ee_name.err" "$STRACE_BIN" "$@" || ee_rc=$?
    strace_dump "$ee_name-ERR" "$WORK/$ee_name.err" 4
    if [ "$ee_rc" -eq 124 ]; then
        test_result_record FAIL "$ee_name: strace hung (killed after ${CASE_TIMEOUT}s)"
    elif [ "$ee_rc" -eq 0 ]; then
        test_result_record FAIL "$ee_name: strace exit 0, a non-zero status was expected"
    elif ! grep -Eqi "$ee_pat" "$WORK/$ee_name.err" "$WORK/$ee_name.out"; then
        test_result_record FAIL "$ee_name: exit $ee_rc but no diagnostic matching '$ee_pat'"
    elif [ -e "$MARK" ]; then
        test_result_record FAIL "$ee_name: exit $ee_rc but the traced program ran (marker created)"
    else
        test_result_record PASS "$ee_name: exit $ee_rc with diagnostic matching '$ee_pat', program not run"
    fi
}

expect_error badsyscall 'invalid system call|unknown system call|invalid' -o "$WORK/x.log" -e trace=no_such_syscall_zz -- sh -c "echo x > $MARK"
expect_error badoutput 'No such file|cannot|Permission|Not a directory' -o "/nonexistent_dir_$$/x.log" -- sh -c "echo x > $MARK"
expect_error noprog 'No such file|Cannot find|not found|Can.t' -o "$WORK/np.log" -- "/nonexistent_dir_$$/prog"
expect_error badopt 'unrecognized|invalid|unknown|usage' --no-such-option-zz
expect_error nocmd 'usage|must have PROG|-p PID'
expect_error badsize 'invalid|argument|number' -s abc -o "$WORK/bs.log" -- sh -c "echo x > $MARK"
expect_error badpidarg 'invalid|process id|number' -p abc -o "$WORK/bp.log"

# A pid that is not in /proc: pid_max is at most 4194304.
ghost=4194303
while [ -e "/proc/$ghost" ] && [ "$ghost" -gt 4000000 ]; do
    ghost=$((ghost - 1))
done
expect_error ghostpid 'No such process|ESRCH|attach' -o "$WORK/gp.log" -p "$ghost"

# The traced program is untouched by a failing option: it must still run
# normally when strace is given valid options afterwards.
rm -f "$MARK"
rc=0
strace_bounded "$CASE_TIMEOUT" "$WORK/o" "$WORK/e" "$STRACE_BIN" -o "$WORK/ok.log" -- sh -c "echo x > $MARK" || rc=$?
if [ "$rc" -eq 0 ] && [ -s "$MARK" ]; then
    test_result_record PASS "strace still traces normally after the error cases"
else
    test_result_record FAIL "strace after error cases: exit $rc, marker present: $([ -e "$MARK" ] && echo yes || echo no)"
fi

capture_kernel_diagnostics
test_result_finish
