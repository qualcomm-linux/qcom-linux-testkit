#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1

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
    echo "[ERROR] Could not find init_env, starting at $SCRIPT_DIR" >&2
    exit 1
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_systemctl_unit.sh"

TESTNAME="Systemctl_Enable_Disable_Stability"
RES_FILE="$PWD/${TESTNAME}.res"
RESULTS_DIR="$PWD/results/$TESTNAME"
CTL_TIMEOUT=20
ITERATIONS=20
DURATION=0
MAX_FD_GROWTH=0
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=scu_cleanup

usage() {
    cat <<'USAGE'
Usage: ./run.sh [options]
  --iterations N   cycles to run, 1-100000 (default 20)
  --duration SEC run for SEC seconds instead, 0 = use iterations (default 0)
  --max-fd-growth N  goal for PID 1 descriptor growth, 0 = report only (default 0)
  --ctl-timeout SEC   deadline of every systemctl call, 1-600 (default 20)
  -h, --help          show this help
USAGE
}

bad_option() {
    log_error "$1"
    usage >&2
    test_result_finish FAIL "$1"
}

need_value() {
    [ "$2" -ge 2 ] || bad_option "option $1 needs a value"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --iterations)
            need_value "$1" "$#"
            ITERATIONS=$2
            shift 2
            ;;
        --duration)
            need_value "$1" "$#"
            DURATION=$2
            shift 2
            ;;
        --max-fd-growth)
            need_value "$1" "$#"
            MAX_FD_GROWTH=$2
            shift 2
            ;;
        --ctl-timeout)
            need_value "$1" "$#"
            CTL_TIMEOUT=$2
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            bad_option "unknown option: $1"
            ;;
    esac
done

scu_uint_ok "$CTL_TIMEOUT" 1 600 || bad_option "--ctl-timeout must be 1-600, got '$CTL_TIMEOUT'"
scu_uint_ok "$ITERATIONS" 1 100000 || bad_option "--iterations must be 1-100000, got '$ITERATIONS'"
scu_uint_ok "$DURATION" 0 86400 || bad_option "--duration must be 0-86400, got '$DURATION'"
scu_uint_ok "$MAX_FD_GROWTH" 0 100000 || bad_option "--max-fd-growth must be 0-100000, got '$MAX_FD_GROWTH'"
log_info "Test: $TESTNAME on $(uname -n 2>/dev/null) kernel $(uname -r 2>/dev/null); systemctl: $(command -v systemctl 2>/dev/null)"
log_info "Parameters: ctl-timeout=$CTL_TIMEOUT iterations=$ITERATIONS duration=$DURATION max-fd-growth=$MAX_FD_GROWTH"

if ! scu_setup "$RESULTS_DIR" "$CTL_TIMEOUT"; then
    test_result_finish FAIL "cannot create the evidence directory $RESULTS_DIR"
fi
if ! scu_preflight; then
    test_result_finish SKIP "$SCU_SKIP_REASON"
fi
# Durations use the monotonic clock; settle the wall clock first so the
# console timestamps of the run are not stepped by an NTP sync mid-run.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"
log_info "systemd: $(systemctl --version 2>/dev/null | head -n 1)"

scu_new_unit stab
UNIT="$SCU_UNIT"
scu_create_unit "$UNIT" "$SCU_UNIT_DIR" install || test_result_finish FAIL "cannot create the test unit"
scu_expect_enabled "$UNIT" disabled "initial state" || test_result_finish FAIL "test unit is not disabled at start"

fds0=$(scu_pid1_fds)
mem0=$(sed -n 's/^MemAvailable:[[:space:]]*\([0-9]*\).*/\1/p' /proc/meminfo)
monotonic_ms_now
START_MS=$MONOTONIC_MS
log_info "Start: pid1 fds=${fds0:-n/a} MemAvailable=${mem0:-n/a} kB, mode: $(if [ "$DURATION" -gt 0 ]; then echo "duration ${DURATION}s"; else echo "iterations $ITERATIONS"; fi)"
log_info "iter | result | ms | pid1_fds | MemAvailable_kB"

i=1
done_iters=0
failed_iter=0
while :; do
    monotonic_ms_now
    it_t0=$MONOTONIC_MS
    if [ "$DURATION" -gt 0 ]; then
        [ $(( (it_t0 - START_MS) / 1000 )) -lt "$DURATION" ] || break
    else
        [ "$i" -le "$ITERATIONS" ] || break
    fi
    scu_cycle_once "iter$i"
    it_rc=$?
    monotonic_ms_now
    it_fds=$(scu_pid1_fds)
    it_mem=$(sed -n 's/^MemAvailable:[[:space:]]*\([0-9]*\).*/\1/p' /proc/meminfo)
    if [ "$it_rc" -eq 0 ]; then
        log_info "$i | ok | $((MONOTONIC_MS - it_t0)) | ${it_fds:-n/a} | ${it_mem:-n/a}"
    else
        log_info "$i | FAIL | $((MONOTONIC_MS - it_t0)) | ${it_fds:-n/a} | ${it_mem:-n/a}"
        failed_iter=$i
        test_result_record FAIL "first failing iteration is $i: $SCU_CYCLE_FAIL"
        break
    fi
    done_iters=$i
    i=$((i + 1))
    if [ "$i" -gt 100000 ]; then
        break
    fi
done

fds1=$(scu_pid1_fds)
mem1=$(sed -n 's/^MemAvailable:[[:space:]]*\([0-9]*\).*/\1/p' /proc/meminfo)
log_info "Completed iterations=$done_iters failed_iteration=$failed_iter pid1 fds ${fds0:-n/a} -> ${fds1:-n/a}, MemAvailable ${mem0:-n/a} -> ${mem1:-n/a} kB"
if [ "$done_iters" -eq 0 ] && [ "$failed_iter" -eq 0 ]; then
    test_result_record FAIL "no iteration ran (duration=$DURATION iterations=$ITERATIONS)"
fi
scu_expect_enabled "$UNIT" disabled "final state"
scu_expect_link "$UNIT" "$SCU_ETC_DIR" absent "final persistent link"
scu_expect_link "$UNIT" "$SCU_RUN_DIR" absent "final runtime link"
scu_expect_active "$UNIT" inactive dead "final activity"
pid1_name=$(cat /proc/1/comm 2>/dev/null)
if [ "${SCU_HOST_TEST:-0}" != 1 ] && [ "$pid1_name" != systemd ]; then
    test_result_record FAIL "PID 1 is '$pid1_name' after the run, expected systemd"
fi
if [ -n "$fds0" ] && [ -n "$fds1" ]; then
    growth=$((fds1 - fds0))
    if [ "$MAX_FD_GROWTH" -gt 0 ] && [ "$growth" -gt "$MAX_FD_GROWTH" ]; then
        test_result_record FAIL "PID 1 descriptor count grew by $growth ($fds0 -> $fds1), goal $MAX_FD_GROWTH"
    else
        log_info "PID 1 descriptor growth $growth (goal $MAX_FD_GROWTH, 0 = report only)"
    fi
fi

test_result_finish
