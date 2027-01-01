#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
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
. "$TOOLS/lib_performance.sh"

TESTNAME="CPU_Hotplug_Batch_Stress"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

TEST_RUN_TIMEOUT="60"
TEST_RUN_EXERCISE="0"
TEST_RUN_ROUNDS="5"
TEST_RUN_LOAD_SECONDS="0"
TEST_RUN_RETRIES="3"
TEST_RUN_RETRY_DELAY="1"

# usage
# Show the suite options and safe defaults.
usage() {
    cat <<EOF
Usage: $0 [options]
Take every controllable secondary CPU offline together, keep the retained CPU
schedulable, bring them all back, and repeat, optionally under stress-ng load.
  --timeout <value> (default: 60, bounds each hotplug command)
  --exercise <value> (default: 0)
  --rounds <value> (default: 5)
  --load-seconds <value> (default: 0, stress-ng CPU load for that long when non-zero)
  --retries <value> (default: 3, offline attempts on EBUSY)
  --retry-delay <value> (default: 1, seconds between EBUSY attempts)
  --help
EOF
}

# parse_args <arguments>...
# Reject malformed overrides before runtime discovery or state changes.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_record FAIL "Missing value for $1"
            test_result_finish
        fi
        case "$2" in
            --*)
                test_result_record FAIL "Missing value for $1 before option=$2"
                test_result_finish
                ;;
        esac
        case "$1" in
            --timeout)
                TEST_RUN_TIMEOUT="$2"
                ;;
            --exercise)
                TEST_RUN_EXERCISE="$2"
                ;;
            --rounds)
                TEST_RUN_ROUNDS="$2"
                ;;
            --load-seconds)
                TEST_RUN_LOAD_SECONDS="$2"
                ;;
            --retries)
                TEST_RUN_RETRIES="$2"
                ;;
            --retry-delay)
                TEST_RUN_RETRY_DELAY="$2"
                ;;
            *)
                test_result_record FAIL "Unknown option: $1"
                test_result_finish
                ;;
        esac
        shift 2
    done
    if ! is_decimal_in_range "$TEST_RUN_TIMEOUT" 1 600; then
        test_result_record FAIL "Invalid value for --timeout: $TEST_RUN_TIMEOUT"
        test_result_finish
    fi
    if [ "$TEST_RUN_EXERCISE" != 0 ] && [ "$TEST_RUN_EXERCISE" != 1 ]; then
        test_result_record FAIL "Invalid value for --exercise: $TEST_RUN_EXERCISE"
        test_result_finish
    fi
    if ! is_decimal_in_range "$TEST_RUN_ROUNDS" 1 1000; then
        test_result_record FAIL "Invalid value for --rounds: $TEST_RUN_ROUNDS"
        test_result_finish
    fi
    if [ "$TEST_RUN_LOAD_SECONDS" != 0 ] && ! is_decimal_in_range "$TEST_RUN_LOAD_SECONDS" 1 86400; then
        test_result_record FAIL "Invalid value for --load-seconds: $TEST_RUN_LOAD_SECONDS"
        test_result_finish
    fi
    if ! is_decimal_in_range "$TEST_RUN_RETRIES" 1 20; then
        test_result_record FAIL "Invalid value for --retries: $TEST_RUN_RETRIES"
        test_result_finish
    fi
    if ! is_decimal_in_range "$TEST_RUN_RETRY_DELAY" 1 30; then
        test_result_record FAIL "Invalid value for --retry-delay: $TEST_RUN_RETRY_DELAY"
        test_result_finish
    fi
}

parse_args "$@"
test_run_start

# ---------- Runtime validation ----------
if [ "$TEST_RUN_EXERCISE" != 1 ]; then
    test_result_record SKIP "CPU state changes require --exercise 1"
    test_run_finish
fi
# Settle the wall clock once before the first step (RTC, then the kernel
# build time, then a running time sync), so package recovery over HTTPS and
# the log timestamps see a valid date; durations stay on the monotonic clock,
# since the wall clock can still step at NTP sync.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true
test_require_commands taskset awk sed sort tr || test_run_finish
# shellcheck disable=SC2034 # Read by the shared cpu_hotplug_restore helper.
TEST_RUN_INITIAL_CPUS=$(get_online_cpus)
allowed=$(cpu_allowed_cpus)
anchor=$(printf '%s\n' "$allowed" | head -n 1)
if [ -z "$anchor" ]; then
    test_result_record SKIP "No permitted online CPU can be retained during hotplug"
    test_run_finish
fi
targets=""
for cpu in $allowed; do
    [ "$cpu" != "$anchor" ] || continue
    if [ -w "$(cpu_hotplug_control_file "$cpu")" ]; then
        targets="$targets $cpu"
    fi
done
targets=${targets# }
if [ -z "$targets" ]; then
    test_result_record SKIP "No secondary online CPU has a writable hotplug control"
    test_run_finish
fi
log_info "Retained CPU$anchor, batch CPUs: $targets"
cpu_hotplug_reset_registry
# shellcheck disable=SC2034 # Consumed by test_run_cleanup in functestlib.sh.
TEST_RUN_CLEANUP=cpu_hotplug_restore
if [ "$TEST_RUN_LOAD_SECONDS" -gt 0 ]; then
    test_require_commands stress-ng || test_run_finish
    log_info "[LOAD] command=stress-ng --cpu 0 --timeout ${TEST_RUN_LOAD_SECONDS}s --metrics-brief, output=$TEST_RUN_DIR/hotplug-load.log"
    stress-ng --cpu 0 --timeout "${TEST_RUN_LOAD_SECONDS}s" --metrics-brief \
        >"$TEST_RUN_DIR/hotplug-load.log" 2>&1 &
    TEST_RUN_LOAD_PIDS=$!
    sleep 1
    if ! kill -0 "$TEST_RUN_LOAD_PIDS" 2>/dev/null; then
        test_run_finish FAIL "stress-ng load exited before batch hotplug started, artifact=$TEST_RUN_DIR/hotplug-load.log"
    fi
fi
round=1
while [ "$round" -le "$TEST_RUN_ROUNDS" ]; do
    mark=$(kernel_log_mark 2>/dev/null) || mark=""
    start_ms=$(get_monotonic_ms)
    # A redirect, not a command substitution, keeps the cleanup registry of
    # offlined CPUs in this shell.
    status=0
    for cpu in $targets; do
        rm -f "$TEST_RUN_DIR/cpu$cpu-offline.log"
    done
    log_info "[HOTPLUG] round $round command: echo 0 > /sys/devices/system/cpu/cpuN/online for CPUs $targets in that order, keeping each offline, EBUSY retried up to $TEST_RUN_RETRIES times ${TEST_RUN_RETRY_DELAY}s apart"
    # shellcheck disable=SC2086 # One CPU number per word.
    cpu_hotplug_batch_offline "$TEST_RUN_DIR" "$TEST_RUN_RETRIES" "$TEST_RUN_RETRY_DELAY" $targets \
        >"$TEST_RUN_DIR/round$round-batch.txt" || status=$?
    summary=$(cat "$TEST_RUN_DIR/round$round-batch.txt")
    offline_ms=$(($(get_monotonic_ms) - start_ms))
    offline=$(printf '%s\n' "$summary" | sed -n 's/.*offline=\([^ ]*\).*/\1/p')
    busy=$(printf '%s\n' "$summary" | sed -n 's/.*busy=\([^ ]*\).*/\1/p')
    failed=$(printf '%s\n' "$summary" | sed -n 's/.*failed=\([^ ]*\).*/\1/p')
    log_info "Round $round batch offline: $summary in ${offline_ms} ms"
    for cpu in $targets; do
        log_file_with_label "HOTPLUG-CPU$cpu" "$TEST_RUN_DIR/cpu$cpu-offline.log" 20
    done
    if [ "$status" -ne 0 ]; then
        test_run_finish FAIL "Round $round: CPU$failed offline failed or did not read back offline with CPUs $offline already offline, artifact=$TEST_RUN_DIR/cpu$failed-offline.log"
    fi
    if [ "$offline" = none ]; then
        test_result_record SKIP "Round $round: every batch CPU kept returning EBUSY ($busy), the batch state was not reached"
    else
        online_now=$(get_online_cpus | tr '\n' ' ')
        if ! cpu_hotplug_in_online_mask "$anchor" || [ "$(cpu_hotplug_read_state "$anchor")" = 0 ]; then
            test_run_finish FAIL "Round $round: retained CPU$anchor left the online mask with CPUs $offline offline"
        fi
        if ! cpu_is_schedulable "$anchor"; then
            test_run_finish FAIL "Round $round: a task pinned to retained CPU$anchor cannot run with CPUs $offline offline, online=$online_now"
        fi
        if [ "$busy" != none ]; then
            log_warn "Round $round: CPUs $busy kept returning EBUSY and stayed online, the batch covered CPUs $offline"
        fi
        test_result_record PASS "Round $round: CPUs $offline offline together in ${offline_ms} ms, retained CPU$anchor schedulable, online=$online_now"
    fi
    start_ms=$(get_monotonic_ms)
    for cpu in $(printf '%s\n' "$offline" | tr ',' ' '); do
        [ "$cpu" != none ] || continue
        if ! cpu_hotplug_transition "$cpu" 1 "round$round-cpu$cpu-online"; then
            test_run_finish FAIL "Round $round: CPU$cpu did not come back online and schedulable after the batch"
        fi
    done
    online_ms=$(($(get_monotonic_ms) - start_ms))
    if [ "$(get_online_cpus)" != "$TEST_RUN_INITIAL_CPUS" ]; then
        test_run_finish FAIL "Round $round: online mask $(get_online_cpus | tr '\n' ' ')differs from the initial $(printf '%s\n' "$TEST_RUN_INITIAL_CPUS" | tr '\n' ' ')after the batch online"
    fi
    if [ "$offline" != none ]; then
        # shellcheck disable=SC2034 # Required by test_run_finish.
        TEST_RUN_VALIDATED=1
        test_result_record PASS "Round $round: CPUs $offline back online and schedulable in ${online_ms} ms, initial online mask restored"
    fi
    if [ -n "$mark" ] && kernel_log_since "$mark" "$TEST_RUN_DIR/kernel-round$round.log" 2>/dev/null; then
        scan_status=0
        cpu_hotplug_scan_kernel_faults "$TEST_RUN_DIR/kernel-round$round.log" \
            "$TEST_RUN_DIR/kernel-faults-round$round.log" "$TEST_RUN_DIR/kernel-other-round$round.log" || scan_status=$?
        kernel_scan_report "round$round" "$TEST_RUN_DIR/kernel-round$round.log" \
            "$TEST_RUN_DIR/kernel-faults-round$round.log" "$TEST_RUN_DIR/kernel-other-round$round.log" \
            "hotplug=CPU hotplug, PSCI or cpuidle failure message, lockup, stall or hung task report, or fault block on the hotplug, idle or bring-up path (cpu_hotplug_scan_kernel_faults)" \
            "unattributed=fault header of another path" "hotplug:" "unattributed:"
        if [ "$scan_status" -eq 0 ]; then
            test_result_record FAIL "Round $round: the kernel logged a hotplug, PSCI or idle fault: $(head -n 1 "$TEST_RUN_DIR/kernel-faults-round$round.log" | cut -c1-160), artifact=$TEST_RUN_DIR/kernel-faults-round$round.log"
        fi
        if [ -s "$TEST_RUN_DIR/kernel-other-round$round.log" ]; then
            log_warn "Round $round: kernel faults outside the hotplug and idle paths are not counted against hotplug: $(head -n 1 "$TEST_RUN_DIR/kernel-other-round$round.log")"
        fi
    else
        test_result_record SKIP "Round $round: the kernel log is unreadable, no hotplug fault verdict"
    fi
    round=$((round + 1))
done
if [ "$TEST_RUN_LOAD_SECONDS" -gt 0 ] && ! kill -0 "$TEST_RUN_LOAD_PIDS" 2>/dev/null; then
    test_result_record FAIL "stress-ng load ended before all rounds completed, increase --load-seconds, artifact=$TEST_RUN_DIR/hotplug-load.log"
fi
test_run_finish
