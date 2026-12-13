#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1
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

# shellcheck disable=SC1090
. "$INIT_ENV" || exit 1
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh" || exit 1

LAVA_CASE_ID="checkGPDSPfirmware"
TESTNAME="checkGPDSPfirmware"
RES_FILE="$PWD/$TESTNAME.res"

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1

if [ -d /sys/class/remoteproc ]; then
    REMOTEPROC_ROOT="/sys/class/remoteproc"
elif [ -d /sys/remoteproc ]; then
    REMOTEPROC_ROOT="/sys/remoteproc"
else
    test_result_finish FAIL "Remoteproc sysfs directory is unavailable"
fi

if ! command -v cat >/dev/null 2>&1; then
    test_result_finish FAIL "cat command not found on the DUT"
fi
if ! command -v tr >/dev/null 2>&1; then
    test_result_finish FAIL "tr command not found on the DUT"
fi

log_info "Starting $TESTNAME"
log_info "Searching $REMOTEPROC_ROOT for GPDSP remoteproc entries"

MATCH_COUNT=0

for proc_dir in "$REMOTEPROC_ROOT"/remoteproc*; do
    [ -d "$proc_dir" ] || continue

    remoteproc_name=""
    if [ -r "$proc_dir/name" ]; then
        remoteproc_name=$(cat "$proc_dir/name" 2>/dev/null) || remoteproc_name=""
    fi

    firmware=""
    firmware_readable=0
    if [ -r "$proc_dir/firmware" ]; then
        if firmware=$(cat "$proc_dir/firmware" 2>/dev/null); then
            firmware_readable=1
        fi
    fi

    name_lower=$(printf '%s' "$remoteproc_name" | tr '[:upper:]' '[:lower:]')
    firmware_lower=$(printf '%s' "$firmware" | tr '[:upper:]' '[:lower:]')

    name_matches=0
    case "$name_lower" in
        *gpdsp*) name_matches=1 ;;
    esac

    firmware_matches=0
    case "$firmware_lower" in
        *gpdsp*) firmware_matches=1 ;;
    esac

    if [ "$name_matches" -eq 0 ] && [ "$firmware_matches" -eq 0 ]; then
        continue
    fi

    MATCH_COUNT=$((MATCH_COUNT + 1))
    log_info "GPDSP candidate: $proc_dir (name: $remoteproc_name, firmware: $firmware)"

    if [ "$name_matches" -eq 1 ]; then
        if [ "$firmware_readable" -ne 1 ]; then
            test_result_record FAIL "$proc_dir is named as GPDSP but its firmware attribute is missing or unreadable"
        elif [ -z "$firmware" ]; then
            test_result_record FAIL "$proc_dir is named as GPDSP but its firmware attribute is empty"
        elif [ "$firmware_matches" -ne 1 ]; then
            test_result_record FAIL "$proc_dir is named as GPDSP but its firmware does not identify GPDSP"
        fi
    fi

    if [ ! -r "$proc_dir/state" ]; then
        test_result_record FAIL "$proc_dir matches GPDSP but its state attribute is missing or unreadable"
        continue
    fi

    if ! state=$(cat "$proc_dir/state" 2>/dev/null); then
        test_result_record FAIL "Could not read state from $proc_dir"
        continue
    fi

    log_info "$proc_dir state: $state"
    if [ "$state" = "running" ]; then
        test_result_record PASS "$proc_dir is running"
    else
        test_result_record FAIL "$proc_dir is not running (state: $state)"
    fi
done

if [ "$MATCH_COUNT" -eq 0 ]; then
    test_result_record FAIL "No remoteproc entry identified as GPDSP was found"
fi

test_result_finish
