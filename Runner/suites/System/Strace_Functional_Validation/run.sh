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

TESTNAME="Strace_Functional_Validation"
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

TOKEN="strace_tok_$$_$(get_monotonic_seconds)"
log_info "case 1: execve/openat/write records for token $TOKEN"
rc=0
strace_token_case "$WORK/c1" "$TOKEN" "$CASE_TIMEOUT" || rc=$?
strace_dump TRACE "$WORK/c1/trace.log" 12
check_ok "traced shell logged execve of sh, openat O_WRONLY|O_CREAT of the file and a write of the token" "$rc"

log_info "case 2: -c summary"
mkdir -p "$WORK/c2"
rc=0
strace_bounded "$CASE_TIMEOUT" "$WORK/c2/stdout" "$WORK/c2/stderr" \
    "$STRACE_BIN" -c -f -o "$WORK/c2/summary.txt" -e trace=execve,openat,write -- \
    sh -c "echo $TOKEN > $WORK/c2/out.txt" || rc=$?
strace_dump SUMMARY "$WORK/c2/summary.txt" 15
if [ "$rc" -ne 0 ]; then
    test_result_record FAIL "strace -c exit $rc (0 expected)"
elif [ ! -s "$WORK/c2/summary.txt" ]; then
    test_result_record FAIL "strace -c wrote an empty summary"
else
    miss=""
    for sc in execve openat write; do
        calls=$(awk -v n="$sc" '$NF == n && $4 ~ /^[0-9]+$/ { print $4; exit }' "$WORK/c2/summary.txt")
        log_info "summary row $sc calls=${calls:-none}"
        if [ -z "$calls" ] || [ "$calls" -lt 1 ]; then
            miss="$miss $sc"
        fi
    done
    if [ -n "$miss" ]; then
        test_result_record FAIL "strace -c summary has no row with calls>=1 for:$miss"
    elif ! grep -Eq 'total$' "$WORK/c2/summary.txt"; then
        test_result_record FAIL "strace -c summary has no total row"
    else
        test_result_record PASS "strace -c printed a summary with execve, openat and write rows and a total"
    fi
    sum_exec=$(awk '$NF == "execve" && $4 ~ /^[0-9]+$/ { print $4; exit }' "$WORK/c2/summary.txt")
    log_cnt=$(grep -c 'execve(' "$WORK/c1/trace.log" 2>/dev/null)
    log_info "cross-check execve calls: summary=${sum_exec:-none} log=${log_cnt:-0}"
    if [ "${sum_exec:-x}" = "${log_cnt:-y}" ]; then
        test_result_record PASS "execve count in -c summary equals the record count in the -f log ($sum_exec)"
    else
        test_result_record FAIL "execve count differs: -c summary ${sum_exec:-none}, -f log ${log_cnt:-0}"
    fi
fi

log_info "case 3: exit status passthrough"
for want in 7 0 1 255; do
    rc=0
    strace_bounded "$CASE_TIMEOUT" "$WORK/o" "$WORK/e" "$STRACE_BIN" -f -o "$WORK/st.log" -- sh -c "exit $want" || rc=$?
    log_info "sh -c 'exit $want' traced => strace exit $rc"
    if [ "$rc" -eq "$want" ]; then
        test_result_record PASS "strace exit status $rc equals traced program status $want"
    else
        strace_dump STATUS-LOG "$WORK/st.log" 8
        test_result_record FAIL "strace exit status $rc differs from traced program status $want"
    fi
done

log_info "case 4: fatal signal passthrough"
rc_plain=0
strace_bounded "$CASE_TIMEOUT" "$WORK/o" "$WORK/e" sh -c 'kill -TERM $$' || rc_plain=$?
rc=0
strace_bounded "$CASE_TIMEOUT" "$WORK/o" "$WORK/e" "$STRACE_BIN" -f -o "$WORK/sig.log" -- sh -c 'kill -TERM $$' || rc=$?
log_info "untraced status=$rc_plain traced status=$rc"
strace_dump SIG-LOG "$WORK/sig.log" 8
if [ "$rc" -eq "$rc_plain" ] && grep -q 'killed by SIGTERM' "$WORK/sig.log"; then
    test_result_record PASS "program killed by SIGTERM: strace reports it in the log and ends with the same status $rc"
else
    test_result_record FAIL "signal death differs: untraced $rc_plain, traced $rc, killed-by record present: $(grep -c 'killed by SIGTERM' "$WORK/sig.log" 2>/dev/null)"
fi

capture_kernel_diagnostics
test_result_finish
