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

TESTNAME="Strace_Concurrency"
RES_FILE="$PWD/${TESTNAME}.res"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

usage() {
    cat <<USAGE
Usage: $0 [options]
  --require-strace BOOL       fail instead of skip when strace is absent (default true)
  --workers N                 concurrent strace instances (2..8, bounded by nproc*2) (default 4)
  --timeout N                 bound in seconds for each phase (default 60)
  --attach-wait N             seconds to see a nanosleep record after attach (default 5)
  -h, --help                  show this help
USAGE
}

REQUIRE_STRACE="true"
WORKERS="4"
CASE_TIMEOUT="60"
ATTACH_WAIT_S="5"
SUITE_PIDS=""

while [ $# -gt 0 ]; do
    case "$1" in
        --require-strace)
            [ $# -ge 2 ] || test_result_finish FAIL "--require-strace requires a value"
            REQUIRE_STRACE=$2
            shift 2
            ;;
        --workers)
            [ $# -ge 2 ] || test_result_finish FAIL "--workers requires a value"
            WORKERS=$2
            shift 2
            ;;
        --timeout)
            [ $# -ge 2 ] || test_result_finish FAIL "--timeout requires a value"
            CASE_TIMEOUT=$2
            shift 2
            ;;
        --attach-wait)
            [ $# -ge 2 ] || test_result_finish FAIL "--attach-wait requires a value"
            ATTACH_WAIT_S=$2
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
case "$WORKERS" in
    ''|*[!0-9]*) test_result_finish FAIL "--workers must be an unsigned integer, got '$WORKERS'" ;;
esac
case "$CASE_TIMEOUT" in
    ''|*[!0-9]*) test_result_finish FAIL "--timeout must be an unsigned integer, got '$CASE_TIMEOUT'" ;;
esac
case "$ATTACH_WAIT_S" in
    ''|*[!0-9]*) test_result_finish FAIL "--attach-wait must be an unsigned integer, got '$ATTACH_WAIT_S'" ;;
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

ncpu=$(nproc 2>/dev/null || echo 1)
max=$((ncpu * 2))
[ "$max" -ge 2 ] || max=2
[ "$max" -le 8 ] || max=8
[ "$WORKERS" -ge 2 ] || test_result_finish FAIL "--workers must be at least 2"
[ "$WORKERS" -le "$max" ] || WORKERS=$max
log_info "workers=$WORKERS nproc=$ncpu"
LOAD_PIDS=""
base_fds=$(strace_fd_count)

# run_token_phase PHASE: WORKERS parallel traced token workloads.
run_token_phase() {
    rtp_phase=$1
    rtp_pids=""
    rtp_i=1
    while [ "$rtp_i" -le "$WORKERS" ]; do
        rtp_dir="$WORK/$rtp_phase/w$rtp_i"
        mkdir -p "$rtp_dir"
        (
            if strace_token_case "$rtp_dir" "tok_${rtp_phase}_${rtp_i}_$$" 60; then
                exit 0
            fi
            printf '%s\n' "$(strace_reason)" > "$rtp_dir/reason"
            exit 1
        ) &
        rtp_pids="$rtp_pids $!"
        rtp_i=$((rtp_i + 1))
    done
    SUITE_PIDS="$rtp_pids"
    rtp_i=1
    rtp_bad=0
    for rtp_p in $rtp_pids; do
        rtp_rc=0
        wait "$rtp_p" || rtp_rc=$?
        rtp_dir="$WORK/$rtp_phase/w$rtp_i"
        log_info "$rtp_phase worker $rtp_i pid=$rtp_p exit=$rtp_rc reason=$(cat "$rtp_dir/reason" 2>/dev/null)"
        if [ "$rtp_rc" -ne 0 ]; then
            rtp_bad=$((rtp_bad + 1))
            strace_dump "$rtp_phase-w$rtp_i" "$rtp_dir/trace.log" 8
        fi
        rtp_i=$((rtp_i + 1))
    done
    SUITE_PIDS=""
    # Isolation: a worker log must carry its own token and no other worker's.
    rtp_i=1
    while [ "$rtp_i" -le "$WORKERS" ]; do
        rtp_j=1
        while [ "$rtp_j" -le "$WORKERS" ]; do
            if [ "$rtp_i" -ne "$rtp_j" ] &&
               grep -qF "tok_${rtp_phase}_${rtp_j}_$$" "$WORK/$rtp_phase/w$rtp_i/trace.log" 2>/dev/null; then
                log_info "$rtp_phase: log of worker $rtp_i holds the token of worker $rtp_j"
                rtp_bad=$((rtp_bad + 1))
            fi
            rtp_j=$((rtp_j + 1))
        done
        rtp_i=$((rtp_i + 1))
    done
    return "$rtp_bad"
}

rc=0
run_token_phase plain || rc=$?
if [ "$rc" -eq 0 ]; then
    test_result_record PASS "$WORKERS concurrent strace instances each logged only their own token"
else
    test_result_record FAIL "$rc concurrent worker check(s) failed in the plain phase (see lines above)"
fi

log_info "exit status phase: $WORKERS tracers with distinct statuses"
pids=""
i=1
while [ "$i" -le "$WORKERS" ]; do
    (
        rc_w=0
        "$STRACE_BIN" -f -o "$WORK/st$i.log" -- sh -c "exit $((10 + i))" </dev/null >/dev/null 2>&1 || rc_w=$?
        exit "$rc_w"
    ) &
    pids="$pids $!"
    i=$((i + 1))
done
SUITE_PIDS="$pids"
i=1
bad=0
for p in $pids; do
    wrc=0
    wait "$p" || wrc=$?
    log_info "status worker $i expected=$((10 + i)) got=$wrc"
    [ "$wrc" -eq $((10 + i)) ] || bad=$((bad + 1))
    i=$((i + 1))
done
SUITE_PIDS=""
if [ "$bad" -eq 0 ]; then
    test_result_record PASS "each concurrent strace returned its own program's exit status"
else
    test_result_record FAIL "$bad concurrent strace instances returned the wrong exit status"
fi

log_info "loaded phase: $ncpu busy loops in the background"
i=0
while [ "$i" -lt "$ncpu" ]; do
    sh -c 'while :; do :; done' </dev/null >/dev/null 2>&1 &
    LOAD_PIDS="$LOAD_PIDS $!"
    i=$((i + 1))
done
SUITE_PIDS="$LOAD_PIDS"
rc=0
run_token_phase loaded || rc=$?
for p in $LOAD_PIDS; do
    strace_stop "$p"
done
LOAD_PIDS=""
SUITE_PIDS=""
if [ "$rc" -eq 0 ]; then
    test_result_record PASS "$WORKERS concurrent strace instances stay correct under CPU load"
else
    test_result_record FAIL "$rc worker check(s) failed under CPU load"
fi

log_info "second tracer on a traced pid"
if strace_attach_allowed; then
    strace_start_sleeper || test_result_finish FAIL "$(strace_reason)"
    "$STRACE_BIN" -f -o "$WORK/a.log" -p "$STRACE_SLEEPER_PID" </dev/null >/dev/null 2>"$WORK/a.err" &
    apid=$!
    SUITE_PIDS="$apid"
    if strace_wait_grep "$WORK/a.log" nanosleep "$ATTACH_WAIT_S"; then
        brc=0
        strace_bounded 15 "$WORK/b.out" "$WORK/b.err" "$STRACE_BIN" -f -o "$WORK/b.log" -p "$STRACE_SLEEPER_PID" || brc=$?
        strace_dump B-ERR "$WORK/b.err" 4
        tracer=$(strace_tracer_pid "$STRACE_SLEEPER_PID")
        log_info "second tracer exit=$brc TracerPid=$tracer first tracer pid=$apid"
        if [ "$brc" -ne 0 ] && [ "$brc" -ne 124 ] && grep -qi 'not permitted\|EPERM\|attach' "$WORK/b.err" && [ "$tracer" = "$apid" ]; then
            test_result_record PASS "second tracer refused (exit $brc) and the first tracer still owns the process"
        else
            test_result_record FAIL "second tracer: exit $brc, TracerPid $tracer (expected refusal with the first tracer $apid kept)"
        fi
    else
        strace_dump A-ERR "$WORK/a.err" 4
        test_result_record FAIL "first tracer saw no nanosleep within ${ATTACH_WAIT_S}s"
    fi
    strace_stop "$apid"
    SUITE_PIDS=""
    after=$(strace_tracer_pid "$STRACE_SLEEPER_PID")
    if [ "$after" = 0 ] && strace_pid_alive "$STRACE_SLEEPER_PID"; then
        test_result_record PASS "after the tracers ended the sleeper is untraced and alive"
    else
        test_result_record FAIL "after the tracers ended: TracerPid=$after alive=$(strace_pid_alive "$STRACE_SLEEPER_PID" && echo yes || echo no)"
    fi
else
    test_result_record SKIP "second-tracer case not possible: $(strace_reason)"
fi

end_fds=$(strace_fd_count)
stray=$(strace_child_count)
log_info "health: fds before=$base_fds after=$end_fds stray strace children=$stray"
if [ "$stray" -eq 0 ]; then
    test_result_record PASS "no strace process left running"
else
    test_result_record FAIL "$stray strace processes are still running after the suite phases"
fi

capture_kernel_diagnostics
test_result_finish
