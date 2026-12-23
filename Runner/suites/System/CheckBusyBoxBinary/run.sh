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

log_info "Starting $TESTNAME"
log_info "Checking for an executable BusyBox binary (symlink or standalone)"

BUSYBOX_PATH=""
BUSYBOX_HELP="$RUN_DIR/busybox-help.log"
BUSYBOX_CANDIDATE_FOUND=0
find_busybox_binary() {
    for candidate in /bin/busybox /usr/bin/busybox /bin/busybox.nosuid /usr/bin/busybox.nosuid; do
        if [ ! -f "$candidate" ] || [ ! -x "$candidate" ]; then
            continue
        fi
        BUSYBOX_CANDIDATE_FOUND=1
        candidate_help=$("$candidate" --help 2>&1) || :
        case "$candidate_help" in
            *BusyBox*)
                BUSYBOX_PATH="$candidate"
                printf '%s\n' "$candidate_help" > "$BUSYBOX_HELP"
                return 0
                ;;
        esac
    done

    candidate=$(command -v busybox 2>/dev/null) || candidate=""
    if [ -n "$candidate" ] && [ -f "$candidate" ] && [ -x "$candidate" ]; then
        BUSYBOX_CANDIDATE_FOUND=1
        candidate_help=$("$candidate" --help 2>&1) || :
        case "$candidate_help" in
            *BusyBox*)
                BUSYBOX_PATH="$candidate"
                printf '%s\n' "$candidate_help" > "$BUSYBOX_HELP"
                return 0
                ;;
        esac
    fi
    return 1
}

find_busybox_binary
BUSYBOX_SEARCH_STATUS=$?
if [ "$BUSYBOX_SEARCH_STATUS" -ne 0 ]; then
    if [ "$BUSYBOX_CANDIDATE_FOUND" -eq 1 ]; then
        fail_test "An executable candidate was found but did not identify itself as BusyBox"
    fi
    case "${REQUIRE_BUSYBOX:-false}" in
        1|true|TRUE|yes|YES)
            fail_test "BusyBox is required by this plan but no executable binary was found"
            ;;
        *)
            test_result_finish SKIP "BusyBox is not installed on this DUT; set REQUIRE_BUSYBOX=true when this plan requires BusyBox"
            ;;
    esac
fi

if [ -L "$BUSYBOX_PATH" ]; then
    log_info "Found executable BusyBox symlink at $BUSYBOX_PATH"
else
    log_info "Found standalone BusyBox executable at $BUSYBOX_PATH"
fi
log_file_with_label_escaped BUSYBOX-HELP "$BUSYBOX_HELP"

if [ ! -s "$BUSYBOX_HELP" ]; then
    fail_test "BusyBox did not produce its help/version identification"
fi

capture_kernel_diagnostics
test_result_record PASS "An executable BusyBox binary is available at $BUSYBOX_PATH"
test_result_finish
