#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd)" || exit 1
INVOCATION_CWD="$PWD"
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
    echo "[ERROR] Could not find init_env, starting at $SCRIPT_DIR" >&2
    exit 1
fi

if [ "${__INIT_ENV_LOADED:-}" != "1" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV" || {
        echo "[ERROR] Could not load init_env: $INIT_ENV" >&2
        exit 1
    }
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh" || {
    echo "[ERROR] Could not load functestlib.sh" >&2
    exit 1
}
TESTNAME="core_dump_ulimit"
LAVA_CASE_ID="$TESTNAME"
RES_FILE="$INVOCATION_CWD/${TESTNAME}.res"
test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1

trap 'runner_finalize_interrupted_test 129' HUP
trap 'runner_finalize_interrupted_test 130' INT
trap 'runner_finalize_interrupted_test 143' TERM




log_info "Starting $TESTNAME"
log_info "Checking the DUT shell core-dump size limit with ulimit -c"

# Linux /bin/sh implementations used by the DUT expose this shell builtin.
# shellcheck disable=SC3045
CORE_LIMIT=$(ulimit -c 2>&1)
ULIMIT_STATUS=$?

if [ "$ULIMIT_STATUS" -ne 0 ]; then
    log_info "ulimit output: $CORE_LIMIT"
    test_result_record FAIL "Failed to read the core-dump size limit with ulimit -c"
    test_result_finish
fi

CORE_LIMIT=$(
    printf '%s\n' "$CORE_LIMIT" |
        tr -d '\r' |
        sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
)

log_info "ulimit -c output: $CORE_LIMIT"

if [ "$CORE_LIMIT" != "unlimited" ]; then
    test_result_record FAIL "Expected core-dump size limit 'unlimited', got '$CORE_LIMIT'"
    test_result_finish
fi

log_info "Completed $TESTNAME"
test_result_record PASS "Core-dump size limit is unlimited in the DUT test shell"
test_result_finish
