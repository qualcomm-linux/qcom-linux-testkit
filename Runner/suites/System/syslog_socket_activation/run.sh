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
# shellcheck disable=SC1091
. "$TOOLS/lib_logger.sh" || exit 1

TESTNAME="syslog_socket_activation"
LAVA_CASE_ID="syslog_socket_activation"
RES_FILE="$PWD/${TESTNAME}.res"
SERVICE_NAME="rsyslog.service"
SOCKET_NAME="syslog.socket"
SERVICE_RESTORE_NEEDED=0
SOCKET_RESTORE_NEEDED=0

test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1
runner_install_bounded_timeout_cleanup
RUN_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || \
    test_result_finish FAIL "Could not create a unique diagnostics directory"

LOGGING_OUTPUT_DIR="$RUN_DIR"
export LOGGING_OUTPUT_DIR

case "${REQUIRE_SYSLOG_SOCKET:-false}" in
    1|yes|true|YES|TRUE) SOCKET_REQUIRED=yes ;;
    0|no|false|NO|FALSE) SOCKET_REQUIRED=no ;;
    *) test_result_finish FAIL "Invalid REQUIRE_SYSLOG_SOCKET value; expected yes or no" ;;
esac

# shellcheck disable=SC2317 # Invoked by test_result_finalize through TEST_RESULT_CLEANUP.
syslog_socket_restore_service() {
    RESTORE_STATUS_FINAL=0
    if [ "$SOCKET_RESTORE_NEEDED" -eq 1 ]; then
        SOCKET_RESTORE_LOG="$RUN_DIR/syslog-socket-restore.log"
        BOUNDED_TIMEOUT_EXPIRED=0
        run_with_bounded_timeout 15 systemctl start "$SOCKET_NAME" >"$SOCKET_RESTORE_LOG" 2>&1
        SOCKET_RESTORE_STATUS=$?
        SOCKET_RESTORE_TIMED_OUT=$BOUNDED_TIMEOUT_EXPIRED
        log_file_with_label SYSLOG-SOCKET-RESTORE "$SOCKET_RESTORE_LOG" 30
        if [ "$SOCKET_RESTORE_STATUS" -ne 0 ] || [ "$SOCKET_RESTORE_TIMED_OUT" -eq 1 ]; then
            log_fail "Could not restore $SOCKET_NAME (status=$SOCKET_RESTORE_STATUS timed_out=$SOCKET_RESTORE_TIMED_OUT)"
            RESTORE_STATUS_FINAL=1
        else
            systemd_service_show "$SOCKET_NAME" "$SOCKET_RESTORE_LOG" 5
            log_file_with_label SYSLOG-SOCKET-RESTORE-STATE "$SOCKET_RESTORE_LOG" 30
            if [ "$SYSTEMD_SERVICE_SHOW_STATUS" -ne 0 ] ||
               [ "$SYSTEMD_SERVICE_ACTIVE_STATE" != active ]; then
                log_fail "$SOCKET_NAME did not return to active during cleanup"
                RESTORE_STATUS_FINAL=1
            else
                SOCKET_RESTORE_NEEDED=0
            fi
        fi
    fi

    if [ "$SERVICE_RESTORE_NEEDED" -eq 1 ]; then
        RESTORE_LOG="$RUN_DIR/rsyslog-restore.log"
        systemd_service_show "$SERVICE_NAME" "$RESTORE_LOG" 5
        if [ "$SYSTEMD_SERVICE_SHOW_STATUS" -eq 0 ] &&
           [ "$SYSTEMD_SERVICE_ACTIVE_STATE" = active ] &&
           [ "$SYSTEMD_SERVICE_SUB_STATE" = running ]; then
            SERVICE_RESTORE_NEEDED=0
            log_info "$SERVICE_NAME is active/running after cleanup"
        else
            log_info "Restoring $SERVICE_NAME after the socket activation test"
            BOUNDED_TIMEOUT_EXPIRED=0
            run_with_bounded_timeout 15 systemctl start "$SERVICE_NAME" >"$RESTORE_LOG" 2>&1
            RESTORE_STATUS=$?
            RESTORE_TIMED_OUT=$BOUNDED_TIMEOUT_EXPIRED
            log_file_with_label SYSLOG-RESTORE "$RESTORE_LOG" 30
            if [ "$RESTORE_STATUS" -ne 0 ] || [ "$RESTORE_TIMED_OUT" -eq 1 ]; then
                log_fail "Could not restore $SERVICE_NAME (status=$RESTORE_STATUS timed_out=$RESTORE_TIMED_OUT)"
                RESTORE_STATUS_FINAL=1
            else
                systemd_service_show "$SERVICE_NAME" "$RESTORE_LOG" 5
                log_file_with_label SYSLOG-RESTORE-STATE "$RESTORE_LOG" 30
                if [ "$SYSTEMD_SERVICE_SHOW_STATUS" -ne 0 ] ||
                   [ "$SYSTEMD_SERVICE_ACTIVE_STATE" != active ] ||
                   [ "$SYSTEMD_SERVICE_SUB_STATE" != running ]; then
                    log_fail "$SERVICE_NAME did not return to active/running during cleanup"
                    RESTORE_STATUS_FINAL=1
                else
                    SERVICE_RESTORE_NEEDED=0
                fi
            fi
        fi
    fi

    logging_cleanup_owned_files
    return "$RESTORE_STATUS_FINAL"
}
# shellcheck disable=SC2034 # Read by test_result_finalize from functestlib.sh.
TEST_RESULT_CLEANUP=syslog_socket_restore_service

if ! systemd_service_is_applicable; then
    if [ "$SOCKET_REQUIRED" = yes ]; then
        test_result_finish FAIL "$SYSTEMD_SERVICE_APPLICABILITY_REASON"
    fi
    test_result_finish SKIP "$SYSTEMD_SERVICE_APPLICABILITY_REASON"
fi

# The image may contain unit files newer than systemd's loaded configuration.
# Reload before checking Triggers= or changing either unit so the test exercises
# the service association that is actually present on disk.
DAEMON_RELOAD_LOG="$RUN_DIR/systemd-daemon-reload.log"
BOUNDED_TIMEOUT_EXPIRED=0
run_with_bounded_timeout 15 systemctl daemon-reload >"$DAEMON_RELOAD_LOG" 2>&1
DAEMON_RELOAD_STATUS=$?
DAEMON_RELOAD_TIMED_OUT=$BOUNDED_TIMEOUT_EXPIRED
log_file_with_label SYSTEMD-DAEMON-RELOAD "$DAEMON_RELOAD_LOG" 30
if [ "$DAEMON_RELOAD_STATUS" -ne 0 ] || [ "$DAEMON_RELOAD_TIMED_OUT" -eq 1 ]; then
    test_result_finish FAIL "Could not reload systemd unit configuration (status=$DAEMON_RELOAD_STATUS timed_out=$DAEMON_RELOAD_TIMED_OUT)"
fi

# Check optional-unit applicability before requiring the logging commands.
SERVICE_APPLICABILITY_LOG="$RUN_DIR/rsyslog-applicability.properties.log"
systemd_service_show "$SERVICE_NAME" "$SERVICE_APPLICABILITY_LOG" 5
SERVICE_APPLICABILITY_STATUS=$SYSTEMD_SERVICE_SHOW_STATUS
SERVICE_APPLICABILITY_TIMEOUT=$SYSTEMD_SERVICE_SHOW_TIMED_OUT
SERVICE_APPLICABILITY_LOAD=$SYSTEMD_SERVICE_LOAD_STATE
log_file_with_label RSYSLOG-APPLICABILITY "$SERVICE_APPLICABILITY_LOG" 30
if [ "$SERVICE_APPLICABILITY_TIMEOUT" -eq 1 ] ||
   [ "$SERVICE_APPLICABILITY_STATUS" -ne 0 ]; then
    test_result_finish FAIL "Could not determine whether $SERVICE_NAME is available (status=$SERVICE_APPLICABILITY_STATUS timed_out=$SERVICE_APPLICABILITY_TIMEOUT)"
fi

SOCKET_APPLICABILITY_LOG="$RUN_DIR/syslog-socket-applicability.properties.log"
systemd_service_show "$SOCKET_NAME" "$SOCKET_APPLICABILITY_LOG" 5
SOCKET_APPLICABILITY_STATUS=$SYSTEMD_SERVICE_SHOW_STATUS
SOCKET_APPLICABILITY_TIMEOUT=$SYSTEMD_SERVICE_SHOW_TIMED_OUT
SOCKET_APPLICABILITY_LOAD=$SYSTEMD_SERVICE_LOAD_STATE
log_file_with_label SYSLOG-SOCKET-APPLICABILITY "$SOCKET_APPLICABILITY_LOG" 30
if [ "$SOCKET_APPLICABILITY_TIMEOUT" -eq 1 ] ||
   [ "$SOCKET_APPLICABILITY_STATUS" -ne 0 ]; then
    test_result_finish FAIL "Could not determine whether $SOCKET_NAME is available (status=$SOCKET_APPLICABILITY_STATUS timed_out=$SOCKET_APPLICABILITY_TIMEOUT)"
fi

if [ "$SERVICE_APPLICABILITY_LOAD" = not-found ] ||
   [ "$SERVICE_APPLICABILITY_LOAD" = masked ] ||
   [ "$SOCKET_APPLICABILITY_LOAD" = not-found ] ||
   [ "$SOCKET_APPLICABILITY_LOAD" = masked ]; then
    if [ "$SOCKET_REQUIRED" = yes ]; then
        test_result_finish FAIL "Required syslog stack unit unavailable (rsyslog=$SERVICE_APPLICABILITY_LOAD syslog-socket=$SOCKET_APPLICABILITY_LOAD)"
    fi
    test_result_finish SKIP "Optional syslog stack unit unavailable (rsyslog=$SERVICE_APPLICABILITY_LOAD syslog-socket=$SOCKET_APPLICABILITY_LOAD)"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies logger journalctl; then
    if [ "$SOCKET_REQUIRED" = yes ]; then
        test_result_finish FAIL "Required syslog stack dependencies are missing"
    fi
    test_result_finish SKIP "Optional syslog stack dependencies are missing"
fi
SERVICE_LOG="$RUN_DIR/rsyslog-initial.properties.log"
systemd_service_show "$SERVICE_NAME" "$SERVICE_LOG" 5
SERVICE_STATUS=$SYSTEMD_SERVICE_SHOW_STATUS
SERVICE_TIMED_OUT=$SYSTEMD_SERVICE_SHOW_TIMED_OUT
log_file_with_label RSYSLOG-INITIAL "$SERVICE_LOG" 30
if [ "$SERVICE_TIMED_OUT" -eq 1 ]; then
    test_result_finish FAIL "Querying $SERVICE_NAME exceeded its 5-second deadline"
fi
if [ "$SERVICE_STATUS" -ne 0 ]; then
    test_result_finish FAIL "Could not query $SERVICE_NAME (status=$SERVICE_STATUS)"
fi
if [ "$SYSTEMD_SERVICE_LOAD_STATE" = not-found ] ||
   [ "$SYSTEMD_SERVICE_LOAD_STATE" = masked ]; then
    if [ "$SOCKET_REQUIRED" = yes ]; then
        test_result_finish FAIL "$SERVICE_NAME is required but unavailable (LoadState=$SYSTEMD_SERVICE_LOAD_STATE)"
    fi
    test_result_finish SKIP "$SERVICE_NAME is optional and unavailable (LoadState=$SYSTEMD_SERVICE_LOAD_STATE)"
fi
if [ "$SYSTEMD_SERVICE_LOAD_STATE" != loaded ] ||
   [ "$SYSTEMD_SERVICE_ACTIVE_STATE" != active ] ||
   [ "$SYSTEMD_SERVICE_SUB_STATE" != running ]; then
    test_result_finish FAIL "$SERVICE_NAME must be loaded and active/running before testing"
fi

SOCKET_LOG="$RUN_DIR/syslog-socket.properties.log"
systemd_service_show "$SOCKET_NAME" "$SOCKET_LOG" 5
SOCKET_STATUS=$SYSTEMD_SERVICE_SHOW_STATUS
SOCKET_TIMED_OUT=$SYSTEMD_SERVICE_SHOW_TIMED_OUT
log_file_with_label SYSLOG-SOCKET "$SOCKET_LOG" 30
if [ "$SOCKET_TIMED_OUT" -eq 1 ]; then
    test_result_finish FAIL "Querying $SOCKET_NAME exceeded its 5-second deadline"
fi
if [ "$SOCKET_STATUS" -ne 0 ]; then
    test_result_finish FAIL "Could not query $SOCKET_NAME (status=$SOCKET_STATUS)"
fi
if [ "$SYSTEMD_SERVICE_LOAD_STATE" = not-found ] ||
   [ "$SYSTEMD_SERVICE_LOAD_STATE" = masked ]; then
    if [ "$SOCKET_REQUIRED" = yes ]; then
        test_result_finish FAIL "$SOCKET_NAME is required but unavailable (LoadState=$SYSTEMD_SERVICE_LOAD_STATE)"
    fi
    test_result_finish SKIP "$SOCKET_NAME is optional and unavailable (LoadState=$SYSTEMD_SERVICE_LOAD_STATE)"
fi
if [ "$SYSTEMD_SERVICE_LOAD_STATE" != loaded ] ||
   [ "$SYSTEMD_SERVICE_ACTIVE_STATE" != active ]; then
    test_result_finish FAIL "$SOCKET_NAME must be loaded and active before testing"
fi

SOCKET_TRIGGERS_LOG="$RUN_DIR/syslog-socket-triggers.log"
: >"$SOCKET_TRIGGERS_LOG"
BOUNDED_TIMEOUT_EXPIRED=0
run_with_bounded_timeout 5 systemctl show --property=Triggers --value "$SOCKET_NAME" \
    >"$SOCKET_TRIGGERS_LOG" 2>&1
TRIGGERS_STATUS=$?
TRIGGERS_TIMED_OUT=$BOUNDED_TIMEOUT_EXPIRED
log_file_with_label SYSLOG-SOCKET-TRIGGERS "$SOCKET_TRIGGERS_LOG" 10
if [ "$TRIGGERS_TIMED_OUT" -eq 1 ]; then
    test_result_finish FAIL "Querying the $SOCKET_NAME service association exceeded its 5-second deadline"
fi
if [ "$TRIGGERS_STATUS" -ne 0 ] ||
   ! grep -Eq '(^|[[:space:]])rsyslog\.service([[:space:]]|$)' "$SOCKET_TRIGGERS_LOG"; then
    test_result_finish FAIL "$SOCKET_NAME is not configured to activate $SERVICE_NAME"
fi


if ! logging_detect_log_file; then
    test_result_finish FAIL "No readable rsyslog log-file sink is available"
fi

SOCKET_RESTORE_NEEDED=1
SERVICE_RESTORE_NEEDED=1
log_info "Stopping $SOCKET_NAME to clear queued activation requests"
SOCKET_STOP_LOG="$RUN_DIR/syslog-socket-stop.log"
BOUNDED_TIMEOUT_EXPIRED=0
run_with_bounded_timeout 15 systemctl stop "$SOCKET_NAME" >"$SOCKET_STOP_LOG" 2>&1
SOCKET_STOP_STATUS=$?
SOCKET_STOP_TIMED_OUT=$BOUNDED_TIMEOUT_EXPIRED
if [ "$SOCKET_STOP_STATUS" -ne 0 ] || [ "$SOCKET_STOP_TIMED_OUT" -eq 1 ]; then
    log_file_with_label SYSLOG-SOCKET-STOP-FAIL "$SOCKET_STOP_LOG" 30
    test_result_finish FAIL "Could not stop $SOCKET_NAME (status=$SOCKET_STOP_STATUS timed_out=$SOCKET_STOP_TIMED_OUT)"
fi

SOCKET_STOPPED_LOG="$RUN_DIR/syslog-socket-stopped.properties.log"
systemd_service_show "$SOCKET_NAME" "$SOCKET_STOPPED_LOG" 5
SOCKET_STOPPED_STATUS=$SYSTEMD_SERVICE_SHOW_STATUS
SOCKET_STOPPED_TIMED_OUT=$SYSTEMD_SERVICE_SHOW_TIMED_OUT
if [ "$SOCKET_STOPPED_TIMED_OUT" -eq 1 ]; then
    test_result_finish FAIL "Checking the stopped state of $SOCKET_NAME exceeded its 5-second deadline"
fi
if [ "$SOCKET_STOPPED_STATUS" -ne 0 ] ||
   [ "$SYSTEMD_SERVICE_ACTIVE_STATE" != inactive ]; then
    test_result_finish FAIL "Could not verify that $SOCKET_NAME stopped (status=$SOCKET_STOPPED_STATUS active=$SYSTEMD_SERVICE_ACTIVE_STATE)"
fi

log_info "Stopping $SERVICE_NAME so the syslog socket must activate it"
STOP_LOG="$RUN_DIR/rsyslog-stop.log"
BOUNDED_TIMEOUT_EXPIRED=0
run_with_bounded_timeout 15 systemctl stop "$SERVICE_NAME" >"$STOP_LOG" 2>&1
STOP_STATUS=$?
STOP_TIMED_OUT=${BOUNDED_TIMEOUT_EXPIRED:-0}
if [ "$STOP_STATUS" -ne 0 ] || [ "$STOP_TIMED_OUT" -eq 1 ]; then
    log_file_with_label RSYSLOG-STOP-FAIL "$STOP_LOG" 30
    test_result_finish FAIL "Could not stop $SERVICE_NAME (status=$STOP_STATUS timed_out=$STOP_TIMED_OUT)"
fi

# Verify the explicit stop while the socket is still closed.
# Traffic received after the socket is armed may legitimately activate rsyslog before our marker.
STOPPED_LOG="$RUN_DIR/rsyslog-stopped.properties.log"
systemd_service_show "$SERVICE_NAME" "$STOPPED_LOG" 5
STOPPED_STATUS=$SYSTEMD_SERVICE_SHOW_STATUS
STOPPED_TIMED_OUT=$SYSTEMD_SERVICE_SHOW_TIMED_OUT
if [ "$STOPPED_TIMED_OUT" -eq 1 ]; then
    test_result_finish FAIL "Checking the stopped state of $SERVICE_NAME exceeded its 5-second deadline"
fi
if [ "$STOPPED_STATUS" -ne 0 ]; then
    test_result_finish FAIL "Could not verify the stopped state of $SERVICE_NAME (status=$STOPPED_STATUS)"
fi
if [ "$SYSTEMD_SERVICE_ACTIVE_STATE" != inactive ]; then
    log_file_with_label SYSLOG-STOP "$STOP_LOG" 30
    log_file_with_label RSYSLOG-STOPPED "$STOPPED_LOG" 30
    test_result_finish FAIL "$SERVICE_NAME did not stop before $SOCKET_NAME was restarted (ActiveState=$SYSTEMD_SERVICE_ACTIVE_STATE)"
fi

SOCKET_START_LOG="$RUN_DIR/syslog-socket-start.log"
BOUNDED_TIMEOUT_EXPIRED=0
run_with_bounded_timeout 15 systemctl start "$SOCKET_NAME" >"$SOCKET_START_LOG" 2>&1
SOCKET_START_STATUS=$?
SOCKET_START_TIMED_OUT=$BOUNDED_TIMEOUT_EXPIRED
if [ "$SOCKET_START_STATUS" -ne 0 ] || [ "$SOCKET_START_TIMED_OUT" -eq 1 ]; then
    log_file_with_label SYSLOG-SOCKET-START-FAIL "$SOCKET_START_LOG" 30
    test_result_finish FAIL "Could not restart $SOCKET_NAME (status=$SOCKET_START_STATUS timed_out=$SOCKET_START_TIMED_OUT)"
fi
SOCKET_STATE_LOG="$RUN_DIR/syslog-socket-before-message.properties.log"
systemd_service_show "$SOCKET_NAME" "$SOCKET_STATE_LOG" 5
SOCKET_STATE_STATUS=$SYSTEMD_SERVICE_SHOW_STATUS
SOCKET_STATE_TIMED_OUT=$SYSTEMD_SERVICE_SHOW_TIMED_OUT
if [ "$SOCKET_STATE_TIMED_OUT" -eq 1 ]; then
    test_result_finish FAIL "Checking $SOCKET_NAME before the test message exceeded its 5-second deadline"
fi
if [ "$SOCKET_STATE_STATUS" -ne 0 ] ||
   [ "$SYSTEMD_SERVICE_ACTIVE_STATE" != active ]; then
    test_result_finish FAIL "$SOCKET_NAME was not active before the test marker"
fi


PRE_MESSAGE_LOG="$RUN_DIR/rsyslog-before-message.properties.log"
systemd_service_show "$SERVICE_NAME" "$PRE_MESSAGE_LOG" 5
PRE_MESSAGE_STATUS=$SYSTEMD_SERVICE_SHOW_STATUS
PRE_MESSAGE_TIMED_OUT=$SYSTEMD_SERVICE_SHOW_TIMED_OUT
if [ "$PRE_MESSAGE_TIMED_OUT" -eq 1 ] || [ "$PRE_MESSAGE_STATUS" -ne 0 ]; then
    test_result_finish FAIL "Could not snapshot $SERVICE_NAME before the test message (status=$PRE_MESSAGE_STATUS timed_out=$PRE_MESSAGE_TIMED_OUT)"
fi
if [ "$SYSTEMD_SERVICE_ACTIVE_STATE" = active ] && [ "$SYSTEMD_SERVICE_SUB_STATE" = running ]; then
    log_info "$SERVICE_NAME activated while $SOCKET_NAME was armed; verifying delivery of the unique test marker"
elif [ "$SYSTEMD_SERVICE_ACTIVE_STATE" = activating ]; then
    log_info "$SERVICE_NAME is activating while $SOCKET_NAME is armed; verifying delivery of the unique test marker"
elif [ "$SYSTEMD_SERVICE_ACTIVE_STATE" = inactive ]; then
    log_info "$SERVICE_NAME remains stopped with $SOCKET_NAME armed; the test marker should activate it"
else
    test_result_finish FAIL "$SERVICE_NAME entered unexpected state before the test message (ActiveState=$SYSTEMD_SERVICE_ACTIVE_STATE SubState=$SYSTEMD_SERVICE_SUB_STATE)"
fi

log_info "Emitting a fresh-token syslog message through the shared logging helper"
if ! logging_emit_test_message "QLI_SYSLOG_SOCKET_ACTIVATION" ""; then
    test_result_finish FAIL "Could not emit the syslog socket activation message"
fi
log_file_with_label SYSLOG-STOP "$STOP_LOG" 30
log_file_with_label RSYSLOG-STOPPED "$STOPPED_LOG" 30
log_file_with_label SYSLOG-STOP "$SOCKET_STOP_LOG" 30
log_file_with_label SYSLOG-SOCKET-STOPPED "$SOCKET_STOPPED_LOG" 30
log_file_with_label SYSLOG-SOCKET-START "$SOCKET_START_LOG" 30
log_file_with_label SYSLOG-SOCKET-BEFORE-MESSAGE "$SOCKET_STATE_LOG" 30
log_file_with_label RSYSLOG-BEFORE-MESSAGE "$PRE_MESSAGE_LOG" 30

ATTEMPT=1
SERVICE_ACTIVE=0
while [ "$ATTEMPT" -le 15 ]; do
    POLL_LOG="$RUN_DIR/rsyslog-poll.log"
    systemd_service_show "$SERVICE_NAME" "$POLL_LOG" 3
    if [ "$SYSTEMD_SERVICE_SHOW_STATUS" -eq 0 ] &&
       [ "$SYSTEMD_SERVICE_ACTIVE_STATE" = active ] &&
       [ "$SYSTEMD_SERVICE_SUB_STATE" = running ]; then
        SERVICE_ACTIVE=1
        break
    fi
    sleep 1
    ATTEMPT=$((ATTEMPT + 1))
done
log_file_with_label SYSLOG-ACTIVATION-STATE "$POLL_LOG" 30

if [ "$SERVICE_ACTIVE" -ne 1 ]; then
    test_result_finish FAIL "$SERVICE_NAME did not return to active/running after the syslog message"
fi
if ! logging_verify_test_message_in_log_file 5 1; then
    test_result_finish FAIL "The unique syslog message was not found in the configured rsyslog log file"
fi
if ! logging_verify_test_message_in_journalctl 5 1; then
    test_result_finish FAIL "The unique syslog message was not found in the current-boot journal"
fi

test_result_record PASS "Fresh syslog marker was delivered to the configured rsyslog sink and journal; $SERVICE_NAME is active/running"
test_result_finish
