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

TESTNAME="check_busybox_binary"
RES_FILE="$PWD/${TESTNAME}.res"
LAVA_CASE_ID="$TESTNAME"
KERNEL_REGEX="busybox|busybox.nosuid"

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

if ! command -v readlink >/dev/null 2>&1; then
    fail_test "readlink command not found on the DUT"
fi

log_info "Starting $TESTNAME"
log_info "Checking for an executable BusyBox symlink to busybox.nosuid"

BUSYBOX_LINK=""
for candidate in /bin/busybox /usr/bin/busybox; do
    if [ ! -L "$candidate" ]; then
        if [ -e "$candidate" ]; then
            log_info "$candidate exists but is not a symbolic link"
        fi
        continue
    fi

    target=$(readlink "$candidate" 2>/dev/null) ||
        fail_test "Could not read the symlink target for $candidate"
    target_name=${target##*/}

    if [ "$target_name" != "busybox.nosuid" ]; then
        log_info "$candidate points to $target_name, not busybox.nosuid"
        continue
    fi
    if [ ! -f "$candidate" ] || [ ! -x "$candidate" ]; then
        log_info "$candidate does not resolve to an executable regular file"
        continue
    fi

    BUSYBOX_LINK="$candidate"
    log_info "Found executable BusyBox symlink at $candidate"
    break
done

if [ -z "$BUSYBOX_LINK" ]; then
    fail_test "No executable symlink to busybox.nosuid was found in /bin or /usr/bin"
fi

capture_kernel_diagnostics
test_result_record PASS "Executable BusyBox symlink to busybox.nosuid is present"
test_result_finish
