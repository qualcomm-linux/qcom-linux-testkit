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
    echo "[ERROR] Could not find init_env, starting at $SCRIPT_DIR" >&2
    exit 1
fi

# shellcheck disable=SC1090
. "$INIT_ENV" || exit 1
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh" || exit 1

TESTNAME="check_bluetooth_controller"
LAVA_CASE_ID="check_bluetooth_controller"
RES_FILE="$PWD/${TESTNAME}.res"
SERVICE_NAME="bluetooth.service"

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup
RUN_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || \
    test_result_finish FAIL "Could not create a unique diagnostics directory"

if ! systemd_service_is_applicable; then
    test_result_finish SKIP "$SYSTEMD_SERVICE_APPLICABILITY_REASON"
fi

log_info "Starting $TESTNAME"
log_info "Checking $SERVICE_NAME and Bluetooth controller power state"
SERVICE_LOG="$RUN_DIR/bluetooth-service.log"
systemd_service_show "$SERVICE_NAME" "$SERVICE_LOG" 5
SERVICE_STATUS=$SYSTEMD_SERVICE_SHOW_STATUS
SERVICE_TIMED_OUT=$SYSTEMD_SERVICE_SHOW_TIMED_OUT
log_file_with_label BLUETOOTH-SERVICE "$SERVICE_LOG" 30

if [ "$SERVICE_TIMED_OUT" -eq 1 ]; then
    test_result_finish FAIL "Querying $SERVICE_NAME exceeded its 5-second deadline"
fi
if [ "$SERVICE_STATUS" -ne 0 ]; then
    test_result_finish FAIL "Could not query $SERVICE_NAME (status=$SERVICE_STATUS)"
fi
if [ "$SYSTEMD_SERVICE_LOAD_STATE" != loaded ]; then
    test_result_finish FAIL "$SERVICE_NAME is not loaded (LoadState=${SYSTEMD_SERVICE_LOAD_STATE:-unknown})"
fi
if [ "$SYSTEMD_SERVICE_ACTIVE_STATE" != active ] ||
   [ "$SYSTEMD_SERVICE_SUB_STATE" != running ]; then
    test_result_finish FAIL "$SERVICE_NAME is not active/running (state=${SYSTEMD_SERVICE_ACTIVE_STATE:-unknown}/${SYSTEMD_SERVICE_SUB_STATE:-unknown})"
fi

if ! command -v bluetoothctl >/dev/null 2>&1; then
    test_result_finish FAIL "bluetoothctl command is not installed on the DUT"
fi

BLUETOOTH_LOG="$RUN_DIR/bluetoothctl-show.log"
log_info "Running bluetoothctl show with a 20-second deadline"
BOUNDED_TIMEOUT_EXPIRED=0
run_with_bounded_timeout 20 bluetoothctl show >"$BLUETOOTH_LOG" 2>&1
BLUETOOTH_STATUS=$?
BLUETOOTH_TIMED_OUT=${BOUNDED_TIMEOUT_EXPIRED:-0}
log_file_with_label BLUETOOTHCTL-SHOW "$BLUETOOTH_LOG" 50

if [ "$BLUETOOTH_TIMED_OUT" -eq 1 ]; then
    test_result_finish FAIL "bluetoothctl show exceeded its 20-second deadline"
fi
if [ "$BLUETOOTH_STATUS" -ne 0 ]; then
    test_result_finish FAIL "bluetoothctl show failed with status $BLUETOOTH_STATUS"
fi
if ! grep -Eq '^[[:space:]]*Controller[[:space:]]+[[:xdigit:]:]{17}' "$BLUETOOTH_LOG"; then
    test_result_finish FAIL "bluetoothctl did not report a Bluetooth controller"
fi
if ! grep -Eq '^[[:space:]]*Powered:[[:space:]]+yes[[:space:]]*$' "$BLUETOOTH_LOG"; then
    test_result_finish FAIL "Bluetooth controller is not powered on"
fi

test_result_record PASS "$SERVICE_NAME is active and bluetoothctl reports a powered controller"
test_result_finish
