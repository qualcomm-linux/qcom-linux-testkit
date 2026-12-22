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

TESTNAME="CheckWatchdogRunning"
RES_FILE="$PWD/${TESTNAME}.res"
LAVA_CASE_ID="$TESTNAME"
KERNEL_REGEX="msm_watchdog|watchdog"

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

RUN_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Could not create a unique diagnostics directory"

capture_kernel_diagnostics() {
    scan_dmesg_errors "$RUN_DIR/kernel" "$KERNEL_REGEX" "" || true
    if [ "${DMESG_ACCESS_STATUS:-unavailable}" != "available" ]; then
        log_warn "Kernel-log diagnostics unavailable (status=${DMESG_ACCESS_STATUS:-unavailable}); see $RUN_DIR/kernel/dmesg_access.log"
    fi
}

fail_test() {
    capture_kernel_diagnostics
    test_result_finish FAIL "$1"
}

log_info "Starting $TESTNAME"
log_info "Checking for a root-owned msm_watchdog process or a registered watchdog device"

PROC_AVAILABLE=1
if [ ! -r /proc/self/status ]; then
    PROC_AVAILABLE=0
    log_warn "/proc is unavailable or unreadable; checking the registered watchdog device interface instead"
fi

WATCHDOG_PID=""
WATCHDOG_NONROOT=0
WATCHDOG_UNVERIFIABLE=0

if [ "$PROC_AVAILABLE" -eq 1 ]; then
for proc_dir in /proc/[0-9]*; do
    [ -d "$proc_dir" ] || continue
    [ -r "$proc_dir/comm" ] || continue

    process_name=""
    IFS= read -r process_name < "$proc_dir/comm" || continue
    case "$process_name" in
        "[msm_watchdog]") process_name="msm_watchdog" ;;
    esac
    [ "$process_name" = "msm_watchdog" ] || continue

    pid=${proc_dir#/proc/}
    if [ ! -r "$proc_dir/status" ]; then
        # A process may exit after comm was read; only retain uncertainty if
        # its /proc entry still exists.
        if [ -d "$proc_dir" ]; then
            WATCHDOG_UNVERIFIABLE=1
        fi
        continue
    fi

    uid_field=""
    real_uid=""
    effective_uid=""
    saved_uid=""
    fs_uid=""
    while read -r uid_field real_uid effective_uid saved_uid fs_uid; do
        [ "$uid_field" = "Uid:" ] && break
    done < "$proc_dir/status"

    if [ "$uid_field" != "Uid:" ]; then
        if [ -d "$proc_dir" ]; then
            WATCHDOG_UNVERIFIABLE=1
        fi
        continue
    fi
    case "$real_uid:$effective_uid:$saved_uid:$fs_uid" in
        *[!0-9:]*|:*|*::|*:)
            if [ -d "$proc_dir" ]; then
                WATCHDOG_UNVERIFIABLE=1
            fi
            continue
            ;;
    esac

    # Ignore a process that exited while its status was being inspected.
    [ -d "$proc_dir" ] || continue

    if [ "$effective_uid" = "0" ]; then
        WATCHDOG_PID="$pid"
        break
    fi
    WATCHDOG_NONROOT=1
done
fi

if [ -n "$WATCHDOG_PID" ]; then
    log_info "Found msm_watchdog with effective UID 0 and PID $WATCHDOG_PID"
    capture_kernel_diagnostics
    test_result_record PASS "An msm_watchdog process with effective UID 0 is running"
    test_result_finish
fi

WATCHDOG_PROVIDER_COUNT=0
WATCHDOG_PROVIDER_READY=0
for provider in $(watchdog_sysfs_dirs); do
    WATCHDOG_PROVIDER_COUNT=$((WATCHDOG_PROVIDER_COUNT + 1))
    if node=$(watchdog_provider_node "$provider"); then
        identity=$(kernel_attribute_value "$provider/identity") || identity="unknown"
        WATCHDOG_PROVIDER_READY=$((WATCHDOG_PROVIDER_READY + 1))
        log_info "Found registered watchdog provider '$identity' at $node"
    else
        log_warn "Registered watchdog ${provider##*/} lacks a readable identity or character device"
    fi
done

if [ "$WATCHDOG_PROVIDER_READY" -gt 0 ]; then
    capture_kernel_diagnostics
    test_result_record PASS "A registered watchdog provider with a character device is available"
    test_result_finish
fi

if [ "$PROC_AVAILABLE" -eq 0 ]; then
    fail_test "Could not inspect /proc and no usable registered watchdog provider was found"
fi
if [ "$WATCHDOG_UNVERIFIABLE" -eq 1 ]; then
    fail_test "Found msm_watchdog but could not verify its effective UID, and no usable watchdog device was found"
fi
if [ "$WATCHDOG_NONROOT" -eq 1 ]; then
    fail_test "msm_watchdog was found, but no instance is root-owned and no usable watchdog device was found"
fi
if [ "$WATCHDOG_PROVIDER_COUNT" -gt 0 ]; then
    fail_test "Registered watchdog provider(s) were found, but none had a readable identity and character device"
fi

capture_kernel_diagnostics
test_result_finish SKIP "No msm_watchdog process or registered watchdog provider is available on this DUT"
