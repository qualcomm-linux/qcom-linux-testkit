#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TEST_NAME="ostree_binary_should_readonly"
LAVA_CASE_ID="ostree_binary_should_readonly"
TARGET_FILE="/usr/bin/ostree"
RES_FILE="$SCRIPT_DIR/${TEST_NAME}.res"

write_early_fail() {
    echo "$LAVA_CASE_ID FAIL" > "$RES_FILE"
    echo "[FAIL] $1" >&2
    exit 0
}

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
    write_early_fail "Could not find init_env, starting at $SCRIPT_DIR"
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup

fail_test() {
    test_result_record FAIL "$1"
    test_result_finish
}

if ! command -v ostree >/dev/null 2>&1; then
    test_result_finish SKIP "ostree not found in PATH; this is not an OSTree image"
fi

if [ ! -d /ostree ]; then
    test_result_finish SKIP "/ostree is missing; this image does not expose an OSTree deployment layout"
fi

if [ ! -e "$TARGET_FILE" ]; then
    test_result_finish SKIP "$TARGET_FILE is absent; this target does not provide the OSTree binary to check"
fi

if [ ! -f "$TARGET_FILE" ] || [ ! -x "$TARGET_FILE" ]; then
    fail_test "$TARGET_FILE exists but is not a regular executable file"
fi

if ! command -v findmnt >/dev/null 2>&1; then
    fail_test "findmnt command not found on the DUT"
fi

log_info "Starting $TEST_NAME"
log_info "Checking mount options for $TARGET_FILE"

TIMEOUT_LOG="$SCRIPT_DIR/${TEST_NAME}.timeout.log"
BOUNDED_TIMEOUT_EXPIRED=0
MOUNT_OPTIONS=$(run_with_bounded_timeout_capture 10 "$TIMEOUT_LOG" findmnt -n -T "$TARGET_FILE" -o OPTIONS 2>&1)
FINDMNT_STATUS=$?

if [ "$BOUNDED_TIMEOUT_EXPIRED" -eq 1 ]; then
    fail_test "findmnt exceeded the 10-second limit; see $TIMEOUT_LOG"
fi

if [ "$FINDMNT_STATUS" -ne 0 ]; then
    log_info "findmnt output: $MOUNT_OPTIONS"
    fail_test "Could not determine the mount options for $TARGET_FILE"
fi

MOUNT_OPTIONS=$(printf '%s' "$MOUNT_OPTIONS" | tr -d '\r')

if [ -z "$MOUNT_OPTIONS" ]; then
    fail_test "findmnt returned empty mount options for $TARGET_FILE"
fi

log_info "Mount options for $TARGET_FILE: $MOUNT_OPTIONS"

case ",$MOUNT_OPTIONS," in
    *,ro,*)
        case ",$MOUNT_OPTIONS," in
            *,rw,*)
                fail_test "Mount options for $TARGET_FILE contain both ro and rw (options: $MOUNT_OPTIONS)"
                ;;
        esac
        log_info "$TARGET_FILE is on a read-only filesystem"
        ;;
    *,rw,*)
        fail_test "$TARGET_FILE is on a writable filesystem (options: $MOUNT_OPTIONS)"
        ;;
    *)
        fail_test "Could not find an explicit ro or rw option for $TARGET_FILE (options: $MOUNT_OPTIONS)"
        ;;
esac

test_result_record PASS "$TARGET_FILE is on a read-only filesystem"
test_result_finish
