#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TEST_NAME="checkGPDSPfirmware"
LAVA_CASE_ID="checkGPDSPfirmware"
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

fail_test() {
    test_result_record FAIL "$1"
    test_result_finish
    exit 0
}

if [ -d /sys/class/remoteproc ]; then
    REMOTEPROC_ROOT="/sys/class/remoteproc"
elif [ -d /sys/remoteproc ]; then
    REMOTEPROC_ROOT="/sys/remoteproc"
else
    fail_test "Remoteproc sysfs directory not found"
fi

if ! command -v tr >/dev/null 2>&1; then
    fail_test "tr command not found on the DUT"
fi

log_info "Starting $TEST_NAME"
log_info "Searching for remoteproc firmware entries matching 'gpdsp' under $REMOTEPROC_ROOT"

MATCHED_COUNT=0
FAILED_COUNT=0

for proc_dir in "$REMOTEPROC_ROOT"/remoteproc*; do
    [ -d "$proc_dir" ] || continue

    firmware_file="$proc_dir/firmware"
    state_file="$proc_dir/state"

    if [ ! -r "$firmware_file" ]; then
        log_info "Skipping $proc_dir: firmware attribute is unavailable"
        continue
    fi

    firmware=$(cat "$firmware_file" 2>/dev/null) || {
        log_info "Skipping $proc_dir: could not read firmware attribute"
        continue
    }

    firmware_lower=$(printf '%s' "$firmware" | tr '[:upper:]' '[:lower:]')

    case "$firmware_lower" in
        *gpdsp*)
            MATCHED_COUNT=$((MATCHED_COUNT + 1))
            ;;
        *)
            log_info "$proc_dir firmware does not match GPDSP: $firmware"
            continue
            ;;
    esac

    log_info "$proc_dir firmware: $firmware"

    if [ ! -r "$state_file" ]; then
        log_fail "$proc_dir state attribute is missing or unreadable"
        FAILED_COUNT=$((FAILED_COUNT + 1))
        continue
    fi

    state=$(cat "$state_file" 2>/dev/null) || {
        log_fail "Could not read state for $proc_dir"
        FAILED_COUNT=$((FAILED_COUNT + 1))
        continue
    }

    log_info "$proc_dir state: $state"

    if [ "$state" != "running" ]; then
        log_fail "$proc_dir uses GPDSP firmware but is not running (state: $state)"
        FAILED_COUNT=$((FAILED_COUNT + 1))
    else
        log_info "$proc_dir GPDSP firmware is running"
    fi
done

if [ "$MATCHED_COUNT" -eq 0 ]; then
    fail_test "No remoteproc firmware entry matching 'gpdsp' was found"
fi

if [ "$FAILED_COUNT" -gt 0 ]; then
    fail_test "$FAILED_COUNT of $MATCHED_COUNT matching GPDSP remoteproc entries were not running"
fi

log_info "Verified all $MATCHED_COUNT matching GPDSP remoteproc entries are running"
test_result_record PASS "All matching GPDSP firmware remoteproc entries are running"
test_result_finish