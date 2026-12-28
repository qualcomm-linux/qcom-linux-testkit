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

TESTNAME="Strace_Attach_Validation"
RES_FILE="$PWD/${TESTNAME}.res"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

usage() {
    cat <<USAGE
Usage: $0 [options]
  --require-strace BOOL       fail instead of skip when strace is absent (default true)
  --attach-wait N             seconds to see a nanosleep record after attach (default 5)
  --detach-wait N             seconds for strace to exit after SIGTERM (default 5)
  --cycles N                  attach/detach cycles on the same process (default 3)
  -h, --help                  show this help
USAGE
}

REQUIRE_STRACE="true"
ATTACH_WAIT_S="5"
DETACH_WAIT_S="5"
ATTACH_CYCLES="3"
SUITE_PIDS=""

while [ $# -gt 0 ]; do
    case "$1" in
        --require-strace)
            [ $# -ge 2 ] || test_result_finish FAIL "--require-strace requires a value"
            REQUIRE_STRACE=$2
            shift 2
            ;;
        --attach-wait)
            [ $# -ge 2 ] || test_result_finish FAIL "--attach-wait requires a value"
            ATTACH_WAIT_S=$2
            shift 2
            ;;
        --detach-wait)
            [ $# -ge 2 ] || test_result_finish FAIL "--detach-wait requires a value"
            DETACH_WAIT_S=$2
            shift 2
            ;;
        --cycles)
            [ $# -ge 2 ] || test_result_finish FAIL "--cycles requires a value"
            ATTACH_CYCLES=$2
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
case "$ATTACH_WAIT_S" in
    ''|*[!0-9]*) test_result_finish FAIL "--attach-wait must be an unsigned integer, got '$ATTACH_WAIT_S'" ;;
esac
case "$DETACH_WAIT_S" in
    ''|*[!0-9]*) test_result_finish FAIL "--detach-wait must be an unsigned integer, got '$DETACH_WAIT_S'" ;;
esac
case "$ATTACH_CYCLES" in
    ''|*[!0-9]*) test_result_finish FAIL "--cycles must be an unsigned integer, got '$ATTACH_CYCLES'" ;;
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

if ! strace_attach_allowed; then
    test_result_finish SKIP "attach step not possible: $(strace_reason)"
fi
if ! strace_start_sleeper; then
    test_result_finish FAIL "$(strace_reason)"
fi
STRACE_CYCLE_DIR="$WORK/attach"
mkdir -p "$STRACE_CYCLE_DIR"
[ "$ATTACH_CYCLES" -ge 1 ] || test_result_finish FAIL "--cycles must be at least 1"

before=$(strace_tracer_pid "$STRACE_SLEEPER_PID")
log_info "TracerPid before attach: $before"
if [ "$before" != 0 ]; then
    test_result_finish FAIL "sleeper pid $STRACE_SLEEPER_PID already has TracerPid $before before any attach"
fi

i=1
while [ "$i" -le "$ATTACH_CYCLES" ]; do
    log_info "cycle $i/$ATTACH_CYCLES"
    rc=0
    strace_attach_cycle "$ATTACH_WAIT_S" "$DETACH_WAIT_S" || rc=$?
    strace_dump "CYCLE-$i" "$STRACE_CYCLE_DIR/attach.log" 6
    check_ok "cycle $i: attach shows nanosleep within ${ATTACH_WAIT_S}s, detach leaves the process running untraced" "$rc"
    [ "$rc" -eq 0 ] || break
    i=$((i + 1))
done

capture_kernel_diagnostics
test_result_finish
