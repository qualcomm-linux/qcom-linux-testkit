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

TESTNAME="Remoteproc_Lifecycle_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

TEST_RUN_TIMEOUT="60"
TEST_RUN_PROCESSORS="auto"
TEST_RUN_OBSERVE_SECONDS="10"
TEST_RUN_BOOT_HISTORY="0"

# usage
# Show the suite options and safe defaults.
usage() {
    cat <<EOF
Usage: $0 [options]
Runtime remoteproc states held through an observation window with no crash
or remoteproc fault, optionally with no crash retained since boot.
  --timeout <value> (default: 60)
  --processors <value> (default: auto)
  --observe-seconds <value> (default: 10, at most --timeout)
  --boot-history <0|1> (default: 0, 1 also fails crashes retained since boot, run on a fresh boot)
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
            --processors)
                TEST_RUN_PROCESSORS="$2"
                ;;
            --observe-seconds)
                TEST_RUN_OBSERVE_SECONDS="$2"
                ;;
            --boot-history)
                TEST_RUN_BOOT_HISTORY="$2"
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
    if ! is_decimal_in_range "$TEST_RUN_OBSERVE_SECONDS" 1 "$TEST_RUN_TIMEOUT"; then
        test_result_record FAIL "Invalid value for --observe-seconds: $TEST_RUN_OBSERVE_SECONDS, use 1 to --timeout"
        test_result_finish
    fi
    if [ "$TEST_RUN_BOOT_HISTORY" != 0 ] && [ "$TEST_RUN_BOOT_HISTORY" != 1 ]; then
        test_result_record FAIL "Invalid value for --boot-history: $TEST_RUN_BOOT_HISTORY"
        test_result_finish
    fi
    if ! {
        printf '%s\n' "$TEST_RUN_PROCESSORS" | awk '/^[A-Za-z0-9_.:@-]+(,[A-Za-z0-9_.:@-]+)*$/ {ok=1} END {exit !ok}'
    }; then
        test_result_record FAIL "Invalid value for --processors: $TEST_RUN_PROCESSORS"
        test_result_finish
    fi
}

parse_args "$@"
test_run_start

# ---------- Runtime validation ----------
# Settle the wall clock once before the first step (RTC, then the kernel
# build time, then a running time sync), so package recovery over HTTPS and
# the log timestamps see a valid date; durations stay on the monotonic clock,
# since the wall clock can still step at NTP sync.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true
test_require_commands awk cat find grep readlink sleep sort tr || test_run_finish
mark=$(kernel_log_mark) || mark=""
if ! remoteproc_inventory; then
    test_result_record SKIP "No selected runtime remoteproc, check enabled DT and firmware"
    test_run_finish
fi
while IFS='|' read -r path name firmware state owner; do
    identifier="${path##*/} ($name, owner=${owner##*/})"
    case "$state" in
        running|attached)
            # shellcheck disable=SC2034 # Required by test_run_finish.
            TEST_RUN_VALIDATED=1
            test_result_record PASS "$identifier state=$state"
            ;;
        offline)
            if [ "$TEST_RUN_PROCESSORS" = auto ]; then
                test_result_record SKIP "$identifier is offline with unconfirmed lifecycle policy, use --processors to require it running"
            else
                test_result_record FAIL "$identifier was explicitly required but state=offline"
            fi
            ;;
        *)
            test_result_record FAIL "$identifier unexpected state=${state:-unreadable}"
            ;;
    esac
    log_info "[$identifier] firmware=$firmware runtime_owner=$owner"
done <"$TEST_RUN_DIR/remoteprocs.selected"

# The window starts at this suite's own mark, so a deliberate crash injected
# by an earlier suite in the same boot is not judged here.
log_info "Observing remoteproc states for ${TEST_RUN_OBSERVE_SECONDS}s"
elapsed=0
while [ "$elapsed" -lt "$TEST_RUN_OBSERVE_SECONDS" ]; do
    sleep 1
    elapsed=$((elapsed + 1))
    while IFS='|' read -r path name firmware state owner; do
        current=$(get_remoteproc_state "$path")
        if [ "$current" != "$state" ] && [ ! -e "$TEST_RUN_DIR/${path##*/}.changed" ]; then
            printf '%s after %ss\n' "$current" "$elapsed" >"$TEST_RUN_DIR/${path##*/}.changed"
            test_result_record FAIL "${path##*/} ($name) changed state from $state to ${current:-unreadable} after ${elapsed}s of observation"
        fi
    done <"$TEST_RUN_DIR/remoteprocs.selected"
done
crash_lines=""
while IFS='|' read -r path name firmware state owner; do
    crash_lines="${crash_lines:+$crash_lines|}$(remoteproc_crash_lines "${path##*/}" "$owner")"
done <"$TEST_RUN_DIR/remoteprocs.selected"
test_kernel_window_check "$mark" observation "$(remoteproc_fault_modules)" "$crash_lines" || true

if [ "$TEST_RUN_BOOT_HISTORY" = 1 ]; then
    if kernel_log_since 0 "$TEST_RUN_DIR/kernel-boot.log" 2>/dev/null; then
        while IFS='|' read -r path name firmware state owner; do
            identifier="${path##*/} ($name, owner=${owner##*/})"
            grep -F "${path##*/}: crash detected" "$TEST_RUN_DIR/kernel-boot.log" \
                >"$TEST_RUN_DIR/${path##*/}-crashes.log" 2>/dev/null || true
            kernel_scan_report "boot-history-${path##*/}" "$TEST_RUN_DIR/kernel-boot.log" \
                "$TEST_RUN_DIR/${path##*/}-crashes.log" "" \
                "boot-crash=line containing \"${path##*/}: crash detected\" in the kernel log retained since boot (window=${KERNEL_LOG_SINCE_STATUS:-unavailable})" \
                "none, every crash report of the processor counts" "boot-crash:"
            if [ -s "$TEST_RUN_DIR/${path##*/}-crashes.log" ]; then
                test_result_record FAIL "$identifier crashed since boot, including recovered crashes (--boot-history 1 expects a fresh boot): $(kernel_scan_first "$TEST_RUN_DIR/${path##*/}-crashes.log")"
            else
                test_result_record PASS "$identifier has no crash report retained since boot, kernel log window=${KERNEL_LOG_SINCE_STATUS:-unavailable}"
            fi
        done <"$TEST_RUN_DIR/remoteprocs.selected"
    else
        test_result_record SKIP "Boot crash history is unavailable, the kernel log is unreadable"
    fi
fi
test_run_finish
