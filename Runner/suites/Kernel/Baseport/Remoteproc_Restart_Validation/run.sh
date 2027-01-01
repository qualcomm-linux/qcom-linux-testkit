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
. "$TOOLS/lib_fastrpc.sh"

TESTNAME="Remoteproc_Restart_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

TEST_RUN_TIMEOUT="60"
TEST_RUN_EXERCISE="0"
TEST_RUN_PROCESSORS="auto"
TEST_RUN_SUBSYSTEM=""
TEST_RUN_ROUNDS="3"
TEST_RUN_STABLE_SECONDS="2"

# restart_bounded_state_change <label> <stop|start> <path>
# Run stop_remoteproc or start_remoteproc in a bounded child. The helper
# spends up to TEST_RUN_TIMEOUT on the state write and again on the state
# wait, so the outer bound is twice that plus a margin: a shorter one kills
# the helper before it prints why the state did not change (for example a
# stop the kernel ignores because another user still holds the processor).
restart_bounded_state_change() {
    rsc_inner=$TEST_RUN_TIMEOUT
    TEST_RUN_TIMEOUT=$((rsc_inner * 2 + 5))
    # shellcheck disable=SC2016 # Child positional arguments expand in the bounded shell.
    test_run_command "$1" sh -c \
        '
            . "$1"
            "$2_remoteproc" "$3" "$4"
        ' sh "$TOOLS/functestlib.sh" "$2" "$3" "$rsc_inner"
    rsc_rc=$?
    TEST_RUN_TIMEOUT=$rsc_inner
    return "$rsc_rc"
}

# usage
# Show the suite options and safe defaults.
usage() {
    cat <<EOF
Usage: $0 [options]
Repeated explicit remoteproc stop/start, RPMsg disappearance and complete driver/channel restoration.
  --timeout <value> (default: 60)
  --exercise <value> (default: 0)
  --processors <value> (default: auto)
  --subsystem <family|dsp> (default: unset, dsp selects all identified DSP families)
  --rounds <value> (default: 3)
  --stable-seconds <value> (default: 2, 0 disables the added stability interval)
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
            --processors)
                TEST_RUN_PROCESSORS="$2"
                ;;
            --subsystem)
                TEST_RUN_SUBSYSTEM="$2"
                ;;
            --rounds)
                TEST_RUN_ROUNDS="$2"
                ;;
            --stable-seconds)
                TEST_RUN_STABLE_SECONDS="$2"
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
    if ! {
        printf '%s\n' "$TEST_RUN_PROCESSORS" | awk '/^[A-Za-z0-9_.:@-]+(,[A-Za-z0-9_.:@-]+)*$/ {ok=1} END {exit !ok}'
    }; then
        test_result_record FAIL "Invalid value for --processors: $TEST_RUN_PROCESSORS"
        test_result_finish
    fi
    if ! is_decimal_in_range "$TEST_RUN_ROUNDS" 1 10; then
        test_result_record FAIL "Invalid value for --rounds: $TEST_RUN_ROUNDS"
        test_result_finish
    fi
    if [ -n "$TEST_RUN_SUBSYSTEM" ] && ! printf '%s\n' "$TEST_RUN_SUBSYSTEM" | \
        awk '/^[a-z]*dsp$/ {ok=1} END {exit !ok}'; then
        test_result_record FAIL "Invalid value for --subsystem: $TEST_RUN_SUBSYSTEM, use dsp or a DSP family such as adsp"
        test_result_finish
    fi
    if [ "$TEST_RUN_STABLE_SECONDS" != 0 ] &&
        ! is_decimal_in_range "$TEST_RUN_STABLE_SECONDS" 1 "$TEST_RUN_TIMEOUT"; then
        test_result_record FAIL "Invalid value for --stable-seconds: $TEST_RUN_STABLE_SECONDS, use 0 or an integer not exceeding --timeout"
        test_result_finish
    fi
}

parse_args "$@"
test_run_start
# Settle the wall clock once before the first step (RTC, then the kernel
# build time, then a running time sync) so the log timestamps match the
# job; durations stay on the monotonic clock, which NTP cannot step.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true
log_info "Restart selection processors=$TEST_RUN_PROCESSORS subsystem=${TEST_RUN_SUBSYSTEM:-unset} exercise=$TEST_RUN_EXERCISE stable_seconds=$TEST_RUN_STABLE_SECONDS"

# ---------- Runtime validation ----------
if [ "$TEST_RUN_EXERCISE" != 1 ] || {
    [ "$TEST_RUN_PROCESSORS" = auto ] && [ -z "${TEST_RUN_SUBSYSTEM:-}" ]
}; then
    test_result_record SKIP "DSP lifecycle changes require --exercise 1 and --subsystem or explicit --processors runtime names or owner IDs"
    test_run_finish
fi
test_require_commands sort readlink awk cat tr find sleep sh sed grep || test_run_finish
remoteproc_resolve_selection || test_run_finish
fault_modules=$(remoteproc_fault_modules)
# Validate every selected instance before changing any processor.
while IFS='|' read -r path name firmware state owner; do
    if [ "$state" = attached ] || [ "$state" = detached ]; then
        test_result_record SKIP "Processor=$name is externally owned, state=$state cannot exercise Linux stop/start"
        continue
    fi
    if [ -z "$owner" ] || [ ! -d "$owner" ] || [ ! -w "$path/state" ]; then
        test_result_record FAIL "Selected processor=$name lacks a resolved owner or required lifecycle-control access, check sysfs access"
        continue
    fi
    # Readiness is the current state. Crashes retained since boot, such as
    # an earlier suite's deliberate injection, are not judged here, the
    # baseline window below fails a crash that happens during this run.
    if [ "$state" = crashed ] || ! wait_remoteproc_state "$path" running "$TEST_RUN_TIMEOUT" 1; then
        test_result_record FAIL "Selected processor=$name is not running within ${TEST_RUN_TIMEOUT}s, state=$(get_remoteproc_state "$path"), no bring-up attempted"
    fi
done <"$TEST_RUN_DIR/remoteprocs.selected"
[ "$TEST_RESULT_FAIL_COUNT" -eq 0 ] || test_run_finish
: >"$TEST_RUN_DIR/remoteprocs.changed"
# shellcheck disable=SC2034 # Consumed by test_run_cleanup in functestlib.sh.
TEST_RUN_CLEANUP=remoteproc_restore
while IFS='|' read -r path name firmware state owner; do
    if [ "$state" = attached ] || [ "$state" = detached ]; then
        continue
    fi
    state=$(get_remoteproc_state "$path")
    if [ "$state" != running ]; then
        test_result_record FAIL "Selected processor=$name lost running state before restart, state=$state"
        test_run_finish FAIL "Remoteproc_Restart_Validation could not complete, inspect artifacts=$TEST_RUN_DIR"
    fi
    crash_lines=$(remoteproc_crash_lines "${path##*/}" "$owner")
    round=1
    while [ "$round" -le "$TEST_RUN_ROUNDS" ]; do
        label="${path##*/}-round$round"
        before="$TEST_RUN_DIR/$label.channels-before"
        children="$TEST_RUN_DIR/$label.children-before"
        baseline_channels=""
        baseline_children=""
        if [ "$round" -gt 1 ]; then
            baseline_channels="$TEST_RUN_DIR/${path##*/}-initial-channels"
            baseline_children="$TEST_RUN_DIR/${path##*/}-initial-children"
        fi
        baseline_ok=1
        baseline_mark=$(kernel_log_mark) || baseline_mark=""
        if ! remoteproc_wait_restored "$path" "$baseline_channels" "$baseline_children" \
            "$label-baseline" 0 0 "$TEST_RUN_STABLE_SECONDS"; then
            baseline_ok=0
            test_result_record FAIL "Processor=$name baseline did not stabilize within ${TEST_RUN_TIMEOUT}s, no mutation allowed"
        fi
        test_kernel_window_check "$baseline_mark" "$label-baseline" "$fault_modules" "$crash_lines" || true
        if [ -r "$TEST_RUN_DIR/$label-baseline.kernel.log" ]; then
            child_status=0
            remoteproc_child_fault_scan "$TEST_RUN_DIR/$label-baseline.kernel.log" \
                "$TEST_RUN_DIR/$label-baseline.child-identities" "$TEST_RUN_DIR/$label-baseline" \
                "$label-baseline" || child_status=$?
            case "$child_status" in
                1)
                    test_result_record FAIL "Processor=$name has terminal child-driver faults before mutation: $(kernel_scan_first "$TEST_RUN_DIR/$label-baseline.child-errors.log")"
                    ;;
                2)
                    test_result_record FAIL "Cannot evaluate child-driver evidence during baseline stabilization for processor=$name"
                    ;;
            esac
        fi
        if [ "$baseline_ok" != 1 ] || [ "$TEST_RESULT_FAIL_COUNT" -ne 0 ]; then
            test_run_finish
        fi
        if ! {
            cat "$TEST_RUN_DIR/$label-baseline.channels-after" >"$before" &&
                cat "$TEST_RUN_DIR/$label-baseline.children-after" >"$children" &&
                cat "$TEST_RUN_DIR/$label-baseline.child-identities" >"$TEST_RUN_DIR/$label.child-identities-before"
        }; then
            test_run_finish FAIL "Cannot retain stable baseline for processor=$name"
        fi
        if [ "$round" = 1 ]; then
            if ! {
                cat "$before" >"$TEST_RUN_DIR/${path##*/}-initial-channels" &&
                    cat "$children" >"$TEST_RUN_DIR/${path##*/}-initial-children" &&
                    cat "$TEST_RUN_DIR/$label.child-identities-before" >"$TEST_RUN_DIR/${path##*/}-initial-child-identities"
            }; then
                test_run_finish FAIL "Cannot retain original cleanup baseline for processor=$name"
            fi
            printf '%s|%s|%s|%s|%s\n' "$path" "$name" "$firmware" "$state" "$owner" \
                >>"$TEST_RUN_DIR/remoteprocs.changed" ||
                test_run_finish FAIL "Cannot retain lifecycle ownership for processor=$name"
        fi
        fastrpc_client_processes >"$TEST_RUN_DIR/$label.fastrpc-before" || true
        round_mark=$(kernel_log_mark) || round_mark=""
        if ! restart_bounded_state_change "$label-stop" stop "$path"; then
            test_result_record FAIL "Processor=$name stop/offline failed, round=$round"
            test_run_finish FAIL "Remoteproc_Restart_Validation could not complete, inspect artifacts=$TEST_RUN_DIR"
        fi
        if ! remoteproc_wait_quiescent "$path" "$label" "$TEST_RUN_STABLE_SECONDS"; then
            test_run_finish FAIL "Processor=$name offline/RPMsg teardown did not stabilize, no functional start allowed, round=$round"
        fi
        test_result_record PASS "Processor=$name offline and channels removed stably, round=$round"
        if ! restart_bounded_state_change "$label-start" start "$path"; then
            test_result_record FAIL "Processor=$name start/running failed, round=$round"
            test_run_finish FAIL "Remoteproc_Restart_Validation could not complete, inspect artifacts=$TEST_RUN_DIR"
        fi
        if remoteproc_wait_restored "$path" "$before" "$children" "$label" 1 0 "$TEST_RUN_STABLE_SECONDS"; then
            if [ -s "$before" ]; then
                test_result_record PASS "Processor=$name channel names, counts and drivers restored, round=$round"
            else
                test_result_record SKIP "Processor=$name exposed no baseline RPMsg channels, channel restoration not exercised"
            fi
            test_result_record PASS "Processor=$name running after stop/start, round=$round"
            if [ -s "$children" ]; then
                test_result_record PASS "Processor=$name descendant bindings and registered endpoints restored, round=$round"
            else
                test_result_record SKIP "Processor=$name exposed no baseline descendant bindings/registered endpoints, child restoration not exercised"
            fi
            # shellcheck disable=SC2034 # Required by test_run_finish.
            TEST_RUN_VALIDATED=1
        else
            test_result_record FAIL "Processor=$name running state or channel/child restoration failed, round=$round artifacts=$TEST_RUN_DIR/$label.recovery.log"
        fi
        fastrpc_client_processes >"$TEST_RUN_DIR/$label.fastrpc-after" || true
        fastrpc_client_report "$TEST_RUN_DIR/$label.fastrpc-before" "$TEST_RUN_DIR/$label.fastrpc-after" \
            "the restart of processor=$name, round=$round"
        test_kernel_window_check "$round_mark" "$label" "$fault_modules" "$crash_lines" || true
        if [ -r "$TEST_RUN_DIR/$label.kernel.log" ]; then
            child_status=0
            if cat "$TEST_RUN_DIR/$label.child-identities-before" \
                "$TEST_RUN_DIR/$label.child-identities" >"$TEST_RUN_DIR/$label.child-identities-all"; then
                remoteproc_child_fault_scan "$TEST_RUN_DIR/$label.kernel.log" \
                    "$TEST_RUN_DIR/$label.child-identities-all" "$TEST_RUN_DIR/$label" "$label" || child_status=$?
            else
                child_status=2
            fi
            case "$child_status" in
                1)
                    test_result_record FAIL "Processor=$name has new terminal child-driver failures, round=$round: $(kernel_scan_first "$TEST_RUN_DIR/$label.child-errors.log")"
                    ;;
                2)
                    test_result_record FAIL "Cannot evaluate captured child-driver faults for processor=$name, round=$round"
                    ;;
            esac
            if [ "$child_status" != 2 ] && [ -s "$TEST_RUN_DIR/$label.child-diagnostics.log" ]; then
                log_warn "Processor=$name has child command/probe diagnostics, verdict uses terminal faults and endpoint restoration"
            fi
        fi
        round=$((round + 1))
    done
done <"$TEST_RUN_DIR/remoteprocs.selected"
test_run_finish
