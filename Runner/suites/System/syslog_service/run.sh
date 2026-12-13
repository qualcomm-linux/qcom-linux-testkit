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

TESTNAME="rsyslog_service"
LAVA_CASE_ID="rsyslog_service_running"
RES_FILE="$PWD/${TESTNAME}.res"
SERVICE_NAME="rsyslog.service"

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup
RUN_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || \
    test_result_finish FAIL "Could not create a unique diagnostics directory"

case "${REQUIRE_RSYSLOG:-false}" in
    1|yes|true|YES|TRUE) SERVICE_REQUIRED=yes ;;
    0|no|false|NO|FALSE) SERVICE_REQUIRED=no ;;
    *) test_result_finish FAIL "Invalid REQUIRE_RSYSLOG value; expected yes or no" ;;
esac

if ! systemd_service_is_applicable; then
    if [ "$SERVICE_REQUIRED" = yes ]; then
        test_result_finish FAIL "$SYSTEMD_SERVICE_APPLICABILITY_REASON"
    fi
    test_result_finish SKIP "$SYSTEMD_SERVICE_APPLICABILITY_REASON"
fi

log_info "Checking that $SERVICE_NAME is loaded and running"
STATUS_LOG="$RUN_DIR/rsyslog-service.properties.log"
systemd_service_show "$SERVICE_NAME" "$STATUS_LOG" 5
SYSTEMCTL_STATUS=$SYSTEMD_SERVICE_SHOW_STATUS
SYSTEMCTL_TIMED_OUT=$SYSTEMD_SERVICE_SHOW_TIMED_OUT
log_file_with_label RSYSLOG-SERVICE "$STATUS_LOG" 40

if [ "$SYSTEMCTL_TIMED_OUT" -eq 1 ]; then
    test_result_finish FAIL "Querying $SERVICE_NAME exceeded its 5-second deadline"
fi
if [ "$SYSTEMCTL_STATUS" -ne 0 ]; then
    test_result_finish FAIL "Could not query $SERVICE_NAME (status=$SYSTEMCTL_STATUS)"
fi
if [ "$SYSTEMD_SERVICE_LOAD_STATE" = not-found ] ||
   [ "$SYSTEMD_SERVICE_LOAD_STATE" = masked ]; then
    if [ "$SERVICE_REQUIRED" = yes ]; then
        test_result_finish FAIL "$SERVICE_NAME is required but unavailable (LoadState=$SYSTEMD_SERVICE_LOAD_STATE)"
    fi
    test_result_finish SKIP "$SERVICE_NAME is optional and unavailable (LoadState=$SYSTEMD_SERVICE_LOAD_STATE)"
fi
if [ "$SYSTEMD_SERVICE_LOAD_STATE" != loaded ]; then
    test_result_finish FAIL "$SERVICE_NAME LoadState is '${SYSTEMD_SERVICE_LOAD_STATE:-unknown}', expected loaded"
fi
if [ "$SYSTEMD_SERVICE_ACTIVE_STATE" != active ] ||
   [ "$SYSTEMD_SERVICE_SUB_STATE" != running ]; then
    test_result_finish FAIL "$SERVICE_NAME is not active/running (state=${SYSTEMD_SERVICE_ACTIVE_STATE:-unknown}/${SYSTEMD_SERVICE_SUB_STATE:-unknown})"
fi

test_result_record PASS "$SERVICE_NAME is loaded and active/running"
test_result_finish
