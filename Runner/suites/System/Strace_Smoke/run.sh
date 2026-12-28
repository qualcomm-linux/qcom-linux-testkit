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

TESTNAME="Strace_Smoke"
RES_FILE="$PWD/${TESTNAME}.res"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

usage() {
    cat <<USAGE
Usage: $0 [options]
  --require-strace BOOL       fail instead of skip when strace is absent (default true)

  -h, --help                  show this help
USAGE
}

REQUIRE_STRACE="true"

SUITE_PIDS=""

while [ $# -gt 0 ]; do
    case "$1" in
        --require-strace)
            [ $# -ge 2 ] || test_result_finish FAIL "--require-strace requires a value"
            REQUIRE_STRACE=$2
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

log_info "Checking installed location"
case "$STRACE_BIN" in
    */bin/strace|*/sbin/strace)
        test_result_record PASS "strace installed at $STRACE_BIN"
        ;;
    *)
        test_result_record FAIL "strace found at unexpected location $STRACE_BIN (expected under /usr/bin)"
        ;;
esac

ver=$("$STRACE_BIN" -V 2>&1 | sed -n '1p')
log_info "strace -V => $ver"
case "$ver" in
    *strace*) test_result_record PASS "strace -V identifies itself: $ver" ;;
    *) test_result_record FAIL "strace -V printed no strace identification: '$ver'" ;;
esac

"$STRACE_BIN" -h >"$WORK/help.txt" 2>&1 || true
if grep -qi 'usage' "$WORK/help.txt"; then
    test_result_record PASS "strace -h prints usage"
else
    strace_dump HELP "$WORK/help.txt"
    test_result_record FAIL "strace -h printed no usage text"
fi

rc=0
strace_bounded 30 "$WORK/o" "$WORK/e" "$STRACE_BIN" -o "$WORK/true.log" -e trace=execve -- true || rc=$?
strace_dump TRUE-LOG "$WORK/true.log" 5
if [ "$rc" -eq 0 ] && grep -q 'execve(' "$WORK/true.log"; then
    test_result_record PASS "strace -- true exit 0 and logged an execve record"
else
    test_result_record FAIL "strace -- true exit $rc without an execve record"
fi

capture_kernel_diagnostics
test_result_finish
