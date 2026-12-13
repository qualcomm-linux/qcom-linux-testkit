#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"

TEST_NAME="checkCDSPfirmware"
LAVA_CASE_ID="checkCDSPfirmware"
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
    fail_test "Remoteproc sysfs directory is unavailable"
fi

if ! command -v cat >/dev/null 2>&1; then
    fail_test "cat command not found on the DUT"
fi

if ! command -v grep >/dev/null 2>&1; then
    fail_test "grep command not found on the DUT"
fi

log_info "Starting $TEST_NAME"
log_info "Searching $REMOTEPROC_ROOT for CDSP remoteproc entries"

MATCH_COUNT=0
FAIL_COUNT=0

for proc_dir in "$REMOTEPROC_ROOT"/remoteproc*; do
    [ -d "$proc_dir" ] || continue
    [ -r "$proc_dir/firmware" ] || continue

    firmware=$(cat "$proc_dir/firmware" 2>/dev/null) || {
        log_info "Could not read firmware from $proc_dir; skipping entry"
        continue
    }

    remoteproc_name=""
    if [ -r "$proc_dir/name" ]; then
        remoteproc_name=$(cat "$proc_dir/name" 2>/dev/null || true)
    fi

    # Match CDSP by the remoteproc name or its configured firmware path.
    if ! printf '%s\n%s\n' "$remoteproc_name" "$firmware" |
        grep -qi 'cdsp'; then
        continue
    fi

    MATCH_COUNT=$((MATCH_COUNT + 1))

    if [ ! -r "$proc_dir/state" ]; then
        log_fail "$proc_dir matches CDSP, but its state cannot be read"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        continue
    fi

    state=$(cat "$proc_dir/state" 2>/dev/null) || {
        log_fail "Could not read state from $proc_dir"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        continue
    }

    log_info "CDSP entry: $proc_dir"
    log_info "Remoteproc name: ${remoteproc_name:-unavailable}"
    log_info "Firmware: $firmware"
    log_info "State: $state"

    if [ "$state" = "running" ]; then
        log_info "$proc_dir is running"
    else
        log_fail "$proc_dir is not running (state: $state)"
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
done

if [ "$MATCH_COUNT" -eq 0 ]; then
    fail_test "No remoteproc entry identified as CDSP was found"
fi

if [ "$FAIL_COUNT" -ne 0 ]; then
    fail_test "$FAIL_COUNT of $MATCH_COUNT CDSP remoteproc entries are not running"
fi

log_pass "$LAVA_CASE_ID: all $MATCH_COUNT identified CDSP remoteproc entries are running"
test_result_record PASS "All identified CDSP remoteproc entries are running"
test_result_finish