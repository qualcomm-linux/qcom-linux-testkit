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
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh" || { log_error "Could not load lib_pkg_provider.sh"; exit 1; }
TESTNAME="valgrind_tool"
LAVA_CASE_ID="$TESTNAME"
RES_FILE="$INVOCATION_CWD/${TESTNAME}.res"
test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1

trap 'runner_finalize_interrupted_test 129' HUP
trap 'runner_finalize_interrupted_test 130' INT
trap 'runner_finalize_interrupted_test 143' TERM

RUN_DIR="$(test_create_run_directory "$INVOCATION_CWD/results/$TESTNAME")" || {
    test_result_record FAIL "Could not create a unique diagnostics directory under $INVOCATION_CWD/results"
    test_result_finish
}




log_info "Starting $TESTNAME"
log_info "Checking whether the valgrind tool is available"

VALGRIND_PATH=$(command -v valgrind 2>/dev/null)

if [ -z "$VALGRIND_PATH" ] && pkg_check_dependencies_recover_enabled; then
    log_info "Attempting package-provider recovery for valgrind"
    pkg_ensure_command valgrind || true
    VALGRIND_PATH=$(command -v valgrind 2>/dev/null)
fi

if [ -z "$VALGRIND_PATH" ]; then
    test_result_record FAIL "valgrind command is not available on the DUT"
    test_result_finish
fi

log_info "valgrind is available at: $VALGRIND_PATH"

VALGRIND_OUTPUT="$RUN_DIR/${TESTNAME}.version.log"
if ! : > "$VALGRIND_OUTPUT"; then
    test_result_record FAIL "Could not create output file: $VALGRIND_OUTPUT"
    test_result_finish
fi

BOUNDED_TIMEOUT_EXPIRED=0
run_with_bounded_timeout 5 "$VALGRIND_PATH" --version > "$VALGRIND_OUTPUT" 2>&1
VALGRIND_STATUS=$?
log_file_with_label "VALGRIND-VERSION" "$VALGRIND_OUTPUT"

if [ "${BOUNDED_TIMEOUT_EXPIRED:-0}" -eq 1 ]; then
    test_result_record FAIL "valgrind --version exceeded its 5-second deadline"
    test_result_finish
fi

if [ "$VALGRIND_STATUS" -ne 0 ] || [ ! -s "$VALGRIND_OUTPUT" ]; then
    test_result_record FAIL "valgrind --version failed to report a usable installation (status=$VALGRIND_STATUS)"
    test_result_finish
fi

test_result_record PASS "valgrind launcher is available and reports its version"
test_result_finish
