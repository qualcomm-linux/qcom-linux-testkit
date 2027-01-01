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

TESTNAME="Remoteproc_Crash_Recovery_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

TEST_RUN_TIMEOUT="60"
TEST_RUN_EXERCISE="0"
TEST_RUN_PROCESSORS="auto"
TEST_RUN_SUBSYSTEM=""
TEST_RUN_ROUNDS="1"
TEST_RUN_STABLE_SECONDS="2"

# usage
# Show the suite options and safe defaults.
usage() {
    cat <<EOF
Usage: $0 [options]
Inject one synthetic remoteproc watchdog crash per round through debugfs and
validate automatic recovery with RPMsg and driver/endpoint restoration.
  --timeout <value> (default: 60)
  --exercise <value> (default: 0)
  --processors <value> (default: auto)
  --subsystem <family|dsp> (default: unset, dsp selects all identified DSP families)
  --rounds <value> (default: 1)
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
log_info "Crash selection processors=$TEST_RUN_PROCESSORS subsystem=${TEST_RUN_SUBSYSTEM:-unset} exercise=$TEST_RUN_EXERCISE stable_seconds=$TEST_RUN_STABLE_SECONDS"

# ---------- Runtime validation ----------
if [ "$TEST_RUN_EXERCISE" != 1 ] || {
    [ "$TEST_RUN_PROCESSORS" = auto ] && [ -z "${TEST_RUN_SUBSYSTEM:-}" ]
}; then
    test_result_record SKIP "DSP crash injection requires --exercise 1 and --subsystem or explicit --processors runtime names or owner IDs"
    test_run_finish
fi
test_require_commands sort readlink awk cat tr find sleep sh sed grep ls || test_run_finish
remoteproc_resolve_selection || test_run_finish
fault_modules=$(remoteproc_fault_modules)
# Validate every selected instance and its crash controls before any injection.
while IFS='|' read -r path name firmware state owner; do
    if [ "$state" = attached ] || [ "$state" = detached ]; then
        test_result_record SKIP "Processor=$name is externally owned, state=$state, Linux crash recovery does not apply"
        continue
    fi
    if [ -z "$owner" ] || [ ! -d "$owner" ]; then
        test_result_record FAIL "Selected processor=$name lacks a resolved owner, check sysfs access"
        continue
    fi
    if ! control=$(remoteproc_debugfs_path "$path") || [ ! -e "$control/crash" ]; then
        test_result_record SKIP "Processor=$name has no mounted debugfs crash capability, supply image-provided debugfs for crash coverage"
        continue
    elif [ "$(cat "$control/name" 2>/dev/null)" != "$name" ] || [ ! -w "$control/crash" ]; then
        test_result_record FAIL "Processor=$name debugfs identity or crash-control access cannot be validated"
        continue
    fi
    policy=$(remoteproc_policy "$path" recovery)
    policy_status=$?
    dump=$(remoteproc_policy "$path" coredump)
    dump_status=$?
    if [ "$policy_status" != 0 ] || [ "$dump_status" != 0 ] || {
        [ "$policy" != enabled ] && [ "$policy" != disabled ]
    } || {
        [ "$dump" != disabled ] && [ "$dump" != enabled ] && [ "$dump" != inline ]
    }; then
        test_result_record FAIL "Processor=$name recovery/coredump policy is unreadable or unknown, no injection allowed"
        continue
    fi
    log_info "Processor=$name crash_control=$control/crash recovery=$policy coredump=$dump"
    if [ "$policy" = disabled ] || [ "$dump" = inline ]; then
        test_result_record SKIP "Processor=$name automatic recovery cannot be exercised with recovery=$policy coredump=$dump, policies retained"
        continue
    fi
    # Readiness judges only this run's window. Crashes retained since boot,
    # such as an earlier deliberate injection, stay in the artifacts.
    ready_mark=$(kernel_log_mark) || ready_mark=""
    if [ -z "$ready_mark" ]; then
        test_result_record FAIL "Processor=$name crash testing requires a readable kernel log"
        continue
    fi
    if [ "$state" = crashed ] || ! wait_remoteproc_state "$path" running "$TEST_RUN_TIMEOUT" 1; then
        test_result_record FAIL "Processor=$name is not running before crash testing, no bring-up attempted"
    fi
    if ! test_kernel_window_check "$ready_mark" "${path##*/}-ready" "$fault_modules" \
        "$(remoteproc_crash_lines "${path##*/}" "$owner")"; then
        test_result_record FAIL "Processor=$name readiness lacks healthy kernel evidence"
    fi
    printf '%s|%s|%s\n' "$control" "$policy" "$dump" \
        >"$TEST_RUN_DIR/${path##*/}-crash-controls" ||
        test_run_finish FAIL "Cannot retain crash-control baseline under $TEST_RUN_DIR"
done <"$TEST_RUN_DIR/remoteprocs.selected"
[ "$TEST_RESULT_FAIL_COUNT" -eq 0 ] || test_run_finish
: >"$TEST_RUN_DIR/remoteprocs.changed"
# shellcheck disable=SC2034 # Consumed by test_run_cleanup in functestlib.sh.
TEST_RUN_CLEANUP=remoteproc_restore_after_crash
while IFS='|' read -r path name firmware state owner; do
    [ -s "$TEST_RUN_DIR/${path##*/}-crash-controls" ] || continue
    state=$(get_remoteproc_state "$path")
    if [ "$state" != running ]; then
        test_result_record FAIL "Selected processor=$name lost running state before injection, state=$state"
        test_run_finish
    fi
    IFS='|' read -r control policy dump \
        <"$TEST_RUN_DIR/${path##*/}-crash-controls" ||
        test_run_finish FAIL "Cannot read recorded crash controls for processor=$name"
    printf '%s|%s\n' "$policy" "$dump" \
        >"$TEST_RUN_DIR/${path##*/}-initial-controls" ||
        test_run_finish FAIL "Cannot retain owned recovery controls for processor=$name"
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
        baseline_mark=$(kernel_log_mark) || test_run_finish FAIL "Crash testing requires a readable kernel log before baseline stabilization"
        if ! remoteproc_wait_restored "$path" "$baseline_channels" "$baseline_children" \
            "$label-baseline" 0 0 "$TEST_RUN_STABLE_SECONDS"; then
            test_result_record FAIL "Processor=$name baseline did not stabilize within ${TEST_RUN_TIMEOUT}s, no injection allowed"
        fi
        if ! test_kernel_window_check "$baseline_mark" "$label-baseline" "$fault_modules" "$crash_lines"; then
            test_result_record FAIL "Processor=$name stable baseline lacks healthy kernel evidence"
        fi
        if [ -r "$TEST_RUN_DIR/$label-baseline.kernel.log" ]; then
            child_status=0
            remoteproc_child_fault_scan "$TEST_RUN_DIR/$label-baseline.kernel.log" \
                "$TEST_RUN_DIR/$label-baseline.child-identities" "$TEST_RUN_DIR/$label-baseline" \
                "$label-baseline" || child_status=$?
            case "$child_status" in
                1)
                    test_result_record FAIL "Processor=$name has terminal child-driver faults before injection: $(kernel_scan_first "$TEST_RUN_DIR/$label-baseline.child-errors.log")"
                    ;;
                2)
                    test_result_record FAIL "Cannot evaluate child-driver evidence during baseline stabilization for processor=$name"
                    ;;
            esac
        fi
        [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ] || test_run_finish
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
        fi
        if [ "$(get_remoteproc_state "$path")" != running ] ||
            [ "$(readlink -f "$path/device")" != "$owner" ] ||
            [ ! -L "$owner/driver" ] ||
            [ ! -d "$(readlink -f "$owner/driver")" ] ||
            [ "$(cat "$path/firmware")" != "$firmware" ] ||
            [ "$(cat "$control/name")" != "$name" ] ||
            [ "$(remoteproc_policy "$path" recovery)" != "$policy" ] ||
            [ "$(remoteproc_policy "$path" coredump)" != "$dump" ]; then
            test_run_finish FAIL "Processor=$name state, identity, firmware or recovery policy changed before injection"
        fi
        if [ "$round" = 1 ]; then
            printf '%s|%s|%s|%s|%s\n' "$path" "$name" "$firmware" "$state" "$owner" \
                >>"$TEST_RUN_DIR/remoteprocs.changed" ||
                test_run_finish FAIL "Cannot retain injection ownership for processor=$name"
            # shellcheck disable=SC2034 # Opt-in consumed by shared test_run_cleanup.
            TEST_RUN_CLEANUP_FAULT_MODULES="$fault_modules"
        fi
        fastrpc_client_processes >"$TEST_RUN_DIR/$label.fastrpc-before" || true
        crash_mark=$(kernel_log_mark) || test_run_finish FAIL "Crash testing requires a readable kernel log before injection"
        # Only one synthetic watchdog report, no firmware or IRQ crash
        # asserted. remoteproc_crash_recover waits for "handling crash" and
        # "is now up" of this instance with the state running again.
        recover_status=0
        remoteproc_crash_recover "$path" "$TEST_RUN_TIMEOUT" "$TEST_RUN_DIR/$label-crash.log" || recover_status=$?
        case "$recover_status" in
            0)
                log_info "Processor=$name reported recovery ${REMOTEPROC_RECOVERY_SECONDS}s after the injected crash, round=$round"
                ;;
            1)
                if kernel_blocked_tasks "$TEST_RUN_DIR/$label.blocked-tasks.log"; then
                    log_file_with_label DSP-BLOCKED-TASKS "$TEST_RUN_DIR/$label.blocked-tasks.log" 30
                fi
                test_result_record FAIL "Processor=$name did not log crash handling and boot with state running within ${TEST_RUN_TIMEOUT}s, round=$round artifact=$TEST_RUN_DIR/$label-crash.log"
                ;;
            *)
                ls -l "$control/crash" >"$TEST_RUN_DIR/$label.crash-control.log" 2>&1
                test_run_finish FAIL "Processor=$name crash injection failed (status=$recover_status: 2 control unavailable, 3 write or kernel log failure), round=$round artifact=$TEST_RUN_DIR/$label.crash-control.log"
                ;;
        esac
        recovered=0
        if [ "$recover_status" != 0 ]; then
            :
        elif remoteproc_wait_restored "$path" "$before" "$children" "$label" 1 1 "$TEST_RUN_STABLE_SECONDS"; then
            recovered=1
            if [ -s "$before" ]; then
                test_result_record PASS "Processor=$name channel names, counts and drivers restored, round=$round"
            else
                test_result_record SKIP "Processor=$name exposed no baseline RPMsg channels, channel restoration not exercised"
            fi
            test_result_record PASS "Processor=$name running after the injected crash, round=$round"
            if [ -s "$children" ]; then
                test_result_record PASS "Processor=$name descendant bindings and registered endpoints restored, round=$round"
            else
                test_result_record SKIP "Processor=$name exposed no baseline descendant bindings/registered endpoints, child restoration not exercised"
            fi
        else
            test_result_record FAIL "Processor=$name running state or channel/child restoration failed, round=$round artifacts=$TEST_RUN_DIR/$label.recovery.log"
        fi
        fastrpc_client_processes >"$TEST_RUN_DIR/$label.fastrpc-after" || true
        fastrpc_client_report "$TEST_RUN_DIR/$label.fastrpc-before" "$TEST_RUN_DIR/$label.fastrpc-after" \
            "the crash recovery of processor=$name, round=$round"
        # Fault blocks of the remoteproc and DSP client drivers FAIL, others
        # are warned. The crash sequence check below judges remoteproc crash
        # and error lines and system-wide panics, lockups and stalls.
        test_kernel_window_check "$crash_mark" "$label" "$fault_modules" || true
        if [ ! -r "$TEST_RUN_DIR/$label.kernel.log" ]; then
            test_result_record FAIL "Processor=$name crash window kernel log is unreadable, round=$round"
        elif ! remoteproc_check_crash_events "$path" "$name" "$TEST_RUN_DIR/$label.kernel.log" \
            "$TEST_RUN_DIR/$label.crash-events.log" "$TEST_RUN_DIR/$label.unexpected-faults.log" "$owner"; then
            test_result_record FAIL "Processor=$name lacks one confirmed crash/recovery/boot sequence or has unexpected remoteproc faults, round=$round: $(remoteproc_crash_reason "$TEST_RUN_DIR/$label.crash-events.log")"
        elif [ "$recovered" = 1 ]; then
            test_result_record PASS "Processor=$name one injected crash recovered automatically with complete runtime restoration, round=$round"
            # shellcheck disable=SC2034 # Required by test_run_finish.
            TEST_RUN_VALIDATED=1
        fi
        if [ "$(remoteproc_policy "$path" recovery)" != "$policy" ] ||
            [ "$(remoteproc_policy "$path" coredump)" != "$dump" ] ||
            [ "$(cat "$path/firmware")" != "$firmware" ]; then
            test_result_record FAIL "Processor=$name firmware or policies changed during crash recovery"
        fi
        if [ "$recover_status" != 0 ] && [ ! -e "$TEST_RUN_DIR/$label.child-identities" ]; then
            log_info "Processor=$name child-driver faults not evaluated, recovery did not complete, round=$round"
        elif [ -r "$TEST_RUN_DIR/$label.kernel.log" ]; then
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
        [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ] || test_run_finish
        round=$((round + 1))
    done
done <"$TEST_RUN_DIR/remoteprocs.selected"
test_run_finish
