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
# shellcheck disable=SC1091
. "$TOOLS/lib_logger.sh" || { log_error "Could not load lib_logger.sh"; exit 1; }

TESTNAME="syslog_logger"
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
LOGGING_DIAGNOSTICS_DIR="$RUN_DIR"
export LOGGING_DIAGNOSTICS_DIR

log_info "Starting $TESTNAME"

if ! command -v logger >/dev/null 2>&1 && pkg_check_dependencies_recover_enabled; then
    log_info "Attempting package-provider recovery for logger"
    pkg_ensure_command logger || true
fi

if ! command -v logger >/dev/null 2>&1; then
    test_result_record FAIL "logger command is not available on the DUT"
    test_result_finish
fi

if ! command -v awk >/dev/null 2>&1 && pkg_check_dependencies_recover_enabled; then
    log_info "Attempting package-provider recovery for awk"
    pkg_ensure_command awk || true
fi

if ! command -v awk >/dev/null 2>&1; then
    test_result_record FAIL "awk command is not available on the DUT"
    test_result_finish
fi

SYSLOG_TAG="qcom_syslog_logger"
if ! logging_emit_test_message "$SYSLOG_TAG" ""; then
    test_result_record FAIL "logger could not emit the per-run test message"
    test_result_finish
fi

log_info "Waiting up to 15 seconds for delivery to a configured file or journal sink"
if ! logging_verify_test_message_in_any_sink 15 1; then
    test_result_record FAIL "The per-run logger message was not delivered to a readable sink"
    test_result_finish
fi

test_result_record PASS "The complete per-run logger token reached $LOGGING_ACTIVE_SINK"
test_result_finish
