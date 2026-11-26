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
TESTNAME="journalctl_recent_boot_logs"
LAVA_CASE_ID="$TESTNAME"
RES_FILE="$INVOCATION_CWD/${TESTNAME}.res"
SERVICE_NAME="systemd-journald.service"
COMMAND_TIMEOUT=30
test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1

trap 'runner_finalize_interrupted_test 129' HUP
trap 'runner_finalize_interrupted_test 130' INT
trap 'runner_finalize_interrupted_test 143' TERM

RUN_DIR="$(test_create_run_directory "$INVOCATION_CWD/results/$TESTNAME")" || {
    test_result_record FAIL "Could not create a unique diagnostics directory under $INVOCATION_CWD/results"
    test_result_finish
}




run_bounded_command() {
    rbc_label="$1"
    rbc_output_file="$2"
    shift 2
    if ! run_with_bounded_timeout_log \
        "$COMMAND_TIMEOUT" "$rbc_label" "$rbc_output_file" "$@"; then
        test_result_record FAIL "$rbc_label failed or exceeded its ${COMMAND_TIMEOUT}-second deadline"
        test_result_finish
    fi
}

if ! command -v systemctl >/dev/null 2>&1; then
    test_result_record FAIL "systemctl command not found on the DUT"
    test_result_finish
fi

if ! command -v journalctl >/dev/null 2>&1; then
    test_result_record FAIL "journalctl command not found on the DUT"
    test_result_finish
fi

log_info "Starting $TESTNAME"
log_info "Checking systemd-journald status and journal retrieval"

# Test step 1.
run_bounded_command \
    "systemctl status systemd-journald" \
    "$RUN_DIR/systemd-journald-status.log" \
    systemctl status systemd-journald

# Test step 2.
run_bounded_command \
    "systemctl status systemd-journald.service" \
    "$RUN_DIR/systemd-journald-service-status.log" \
    systemctl status "$SERVICE_NAME"

run_bounded_command \
    "systemctl show $SERVICE_NAME" \
    "$RUN_DIR/systemd-journald-service-state.log" \
    systemctl show "$SERVICE_NAME" -p LoadState -p ActiveState -p SubState

SERVICE_LOAD_STATE=$(sed -n 's/^LoadState=//p' \
    "$RUN_DIR/systemd-journald-service-state.log" | head -n 1)
SERVICE_ACTIVE_STATE=$(sed -n 's/^ActiveState=//p' \
    "$RUN_DIR/systemd-journald-service-state.log" | head -n 1)

if [ "$SERVICE_LOAD_STATE" != loaded ]; then
    test_result_record FAIL "$SERVICE_NAME is not loaded (LoadState=${SERVICE_LOAD_STATE:-missing})"
    test_result_finish
fi

if [ "$SERVICE_ACTIVE_STATE" != active ]; then
    test_result_record FAIL "$SERVICE_NAME is not active (ActiveState=${SERVICE_ACTIVE_STATE:-missing})"
    test_result_finish
fi

log_info "$SERVICE_NAME is active"

# Test step 3. Limit the output while still retrieving recent boot logs.
run_bounded_command \
    "journalctl recent boot logs" \
    "$RUN_DIR/journalctl.log" \
    journalctl --boot --no-pager --lines=50

if grep -Fq "No journal files were found" "$RUN_DIR/journalctl.log"; then
    test_result_record FAIL "journalctl reports that no journal files were found"
    test_result_finish
fi

if grep -Fq -- "-- No entries --" "$RUN_DIR/journalctl.log"; then
    test_result_record FAIL "journalctl returned no log entries for this boot"
    test_result_finish
fi

if [ ! -s "$RUN_DIR/journalctl.log" ]; then
    test_result_record FAIL "journalctl produced empty output"
    test_result_finish
fi

log_info "Journal output retained in $RUN_DIR/journalctl.log"
log_info "Completed $TESTNAME"

test_result_record PASS \
    "$SERVICE_NAME is active and journalctl successfully retrieved current-boot logs"
test_result_finish
exit 0
