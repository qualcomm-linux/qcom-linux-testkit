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

TESTNAME="Strace_Stability"
RES_FILE="$PWD/${TESTNAME}.res"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

usage() {
    cat <<USAGE
Usage: $0 [options]
  --require-strace BOOL       fail instead of skip when strace is absent (default true)
  --iterations N              traced run iterations (default 40)
  --duration N                seconds to keep iterating (0 uses only --iterations); first limit reached ends the run (default 0)
  --attach-cycles N           attach/detach cycles after the run loop (needs attach permission) (default 5)
  --timeout N                 bound in seconds for each traced command (default 30)
  -h, --help                  show this help
USAGE
}

REQUIRE_STRACE="true"
ITERATIONS="40"
DURATION="0"
ATTACH_CYCLES="5"
CASE_TIMEOUT="30"
SUITE_PIDS=""

while [ $# -gt 0 ]; do
    case "$1" in
        --require-strace)
            [ $# -ge 2 ] || test_result_finish FAIL "--require-strace requires a value"
            REQUIRE_STRACE=$2
            shift 2
            ;;
        --iterations)
            [ $# -ge 2 ] || test_result_finish FAIL "--iterations requires a value"
            ITERATIONS=$2
            shift 2
            ;;
        --duration)
            [ $# -ge 2 ] || test_result_finish FAIL "--duration requires a value"
            DURATION=$2
            shift 2
            ;;
        --attach-cycles)
            [ $# -ge 2 ] || test_result_finish FAIL "--attach-cycles requires a value"
            ATTACH_CYCLES=$2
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
case "$ITERATIONS" in
    ''|*[!0-9]*) test_result_finish FAIL "--iterations must be an unsigned integer, got '$ITERATIONS'" ;;
esac
case "$DURATION" in
    ''|*[!0-9]*) test_result_finish FAIL "--duration must be an unsigned integer, got '$DURATION'" ;;
esac
case "$ATTACH_CYCLES" in
    ''|*[!0-9]*) test_result_finish FAIL "--attach-cycles must be an unsigned integer, got '$ATTACH_CYCLES'" ;;
esac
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

[ "$ITERATIONS" -ge 1 ] || test_result_finish FAIL "--iterations must be at least 1"
start_s=$(get_monotonic_seconds)
fd0=$(strace_fd_count)
log_info "iterations=$ITERATIONS duration=${DURATION}s attach_cycles=$ATTACH_CYCLES fds at start=$fd0"
i=1
fails=0
while [ "$i" -le "$ITERATIONS" ]; do
    if [ "$DURATION" -gt 0 ] && [ $(( $(get_monotonic_seconds) - start_s )) -ge "$DURATION" ]; then
        log_info "duration ${DURATION}s reached after $((i - 1)) iterations"
        break
    fi
    t0=$(get_monotonic_ms)
    rc=0
    strace_token_case "$WORK/it" "stab_${i}_$$" "$CASE_TIMEOUT" || rc=$?
    want=$((i % 200))
    src=0
    strace_bounded "$CASE_TIMEOUT" "$WORK/o" "$WORK/e" "$STRACE_BIN" -f -o "$WORK/it/st.log" -- sh -c "exit $want" || src=$?
    t1=$(get_monotonic_ms)
    log_info "iter $i/$ITERATIONS token=$([ "$rc" -eq 0 ] && echo ok || echo BAD) status want=$want got=$src ms=$((t1 - t0)) fds=$(strace_fd_count) strace_children=$(strace_child_count)"
    if [ "$rc" -ne 0 ]; then
        strace_dump "ITER-$i" "$WORK/it/trace.log" 10
        test_result_record FAIL "iteration $i: $(strace_reason)"
        fails=$((fails + 1))
        break
    fi
    if [ "$src" -ne "$want" ]; then
        test_result_record FAIL "iteration $i: strace exit status $src, expected $want"
        fails=$((fails + 1))
        break
    fi
    i=$((i + 1))
done
done_iters=$((i - 1))
[ "$fails" -eq 0 ] || done_iters=$i
if [ "$fails" -eq 0 ]; then
    test_result_record PASS "$done_iters traced runs verified (records and exit status each time)"
fi

fd1=$(strace_fd_count)
stray=$(strace_child_count)
log_info "health after loop: fds $fd0 -> $fd1, stray strace children=$stray"
if [ "$fd1" -le $((fd0 + 2)) ]; then
    test_result_record PASS "descriptor count steady ($fd0 -> $fd1)"
else
    test_result_record FAIL "descriptor count grew from $fd0 to $fd1 across $done_iters iterations"
fi
if [ "$stray" -eq 0 ]; then
    test_result_record PASS "no strace process left running"
else
    test_result_record FAIL "$stray strace processes still running after the loop"
fi

if [ "$ATTACH_CYCLES" -gt 0 ]; then
    if strace_attach_allowed; then
        STRACE_CYCLE_DIR="$WORK/attach"
        mkdir -p "$STRACE_CYCLE_DIR"
        strace_start_sleeper || test_result_finish FAIL "$(strace_reason)"
        c=1
        while [ "$c" -le "$ATTACH_CYCLES" ]; do
            rc=0
            strace_attach_cycle 5 5 || rc=$?
            if [ "$rc" -ne 0 ]; then
                test_result_record FAIL "attach cycle $c/$ATTACH_CYCLES: $(strace_reason)"
                break
            fi
            c=$((c + 1))
        done
        if [ "$c" -gt "$ATTACH_CYCLES" ]; then
            test_result_record PASS "$ATTACH_CYCLES attach/detach cycles left the sleeper alive and untraced"
        fi
    else
        test_result_record SKIP "attach cycles not possible: $(strace_reason)"
    fi
fi
log_info "elapsed $(( $(get_monotonic_seconds) - start_s ))s"

capture_kernel_diagnostics
test_result_finish
