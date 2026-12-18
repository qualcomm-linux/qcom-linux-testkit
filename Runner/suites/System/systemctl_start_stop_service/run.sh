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
TESTNAME="systemctl_start_stop_service"
LAVA_CASE_ID="$TESTNAME"
RES_FILE="$INVOCATION_CWD/${TESTNAME}.res"
COMMAND_TIMEOUT=30
STATE_RETRIES=15
test_result_init "$LAVA_CASE_ID" "$RES_FILE" || exit 1

trap 'runner_finalize_interrupted_test 129' HUP
trap 'runner_finalize_interrupted_test 130' INT
trap 'runner_finalize_interrupted_test 143' TERM

RUN_DIR="$(test_create_run_directory "$INVOCATION_CWD/results/$TESTNAME")" || {
    test_result_record FAIL "Could not create a unique diagnostics directory under $INVOCATION_CWD/results"
    test_result_finish
}


TEST_UNIT_ID=$(cat /proc/sys/kernel/random/uuid 2>/dev/null)
[ -n "$TEST_UNIT_ID" ] || TEST_UNIT_ID=$$
TEST_UNIT="qcom-linux-testkit-lifecycle-${TEST_UNIT_ID}.service"
UNIT_FILE_DIR=/run/systemd/system
UNIT_FILE="$UNIT_FILE_DIR/$TEST_UNIT"
SERVICE_CREATED=0
# shellcheck disable=SC2034  # test_result_finish invokes this named callback.
TEST_RESULT_CLEANUP=cleanup_test_service



run_bounded_command() {
    rbc_label="$1"
    rbc_output_file="$2"
    shift 2
    run_with_bounded_timeout_log \
        "$COMMAND_TIMEOUT" "$rbc_label" "$rbc_output_file" "$@"
}

query_unit_state() {
    query_unit="$1"
    query_output="$RUN_DIR/${TESTNAME}.${query_unit}.show.log"

    run_bounded_command \
        "systemctl show $query_unit" \
        "$query_output" \
        systemctl show "$query_unit" -p LoadState -p ActiveState -p SubState -p Result || return 1

    UNIT_LOAD_STATE=$(sed -n 's/^LoadState=//p' "$query_output" | head -n 1)
    UNIT_ACTIVE_STATE=$(sed -n 's/^ActiveState=//p' "$query_output" | head -n 1)
    UNIT_SUB_STATE=$(sed -n 's/^SubState=//p' "$query_output" | head -n 1)
    [ -n "$UNIT_LOAD_STATE" ] && [ -n "$UNIT_ACTIVE_STATE" ] && [ -n "$UNIT_SUB_STATE" ]
}

wait_for_unit_state() {
    wait_unit="$1"
    wait_expected="$2"
    wait_attempt=0

    while [ "$wait_attempt" -lt "$STATE_RETRIES" ]; do
        if ! query_unit_state "$wait_unit"; then
            return 1
        fi

        case "$wait_expected:$UNIT_LOAD_STATE:$UNIT_ACTIVE_STATE:$UNIT_SUB_STATE" in
            active:loaded:active:running)
                return 0
                ;;
            stopped:loaded:inactive:dead)
                return 0
                ;;
        esac

        sleep 1
        wait_attempt=$((wait_attempt + 1))
    done

    return 1
}

cleanup_test_service() {
    [ "$SERVICE_CREATED" -eq 1 ] || return 0

    cleanup_status=0
    if query_unit_state "$TEST_UNIT"; then
        case "$UNIT_ACTIVE_STATE" in
            active|activating|deactivating)
                log_info "Stopping test-owned unit $TEST_UNIT during cleanup"
                cleanup_log="$RUN_DIR/${TESTNAME}.cleanup.log"
                if ! run_bounded_command \
                    "systemctl stop $TEST_UNIT (cleanup)" \
                    "$cleanup_log" \
                    systemctl stop "$TEST_UNIT"; then
                    cleanup_status=1
                elif ! wait_for_unit_state "$TEST_UNIT" stopped; then
                    log_error "$TEST_UNIT did not stop during cleanup"
                    cleanup_status=1
                fi
                ;;
        esac
    else
        cleanup_status=1
    fi

    if ! rm -f "$UNIT_FILE"; then
        log_error "Could not remove test unit file $UNIT_FILE"
        cleanup_status=1
    fi

    reload_log="$RUN_DIR/${TESTNAME}.cleanup-daemon-reload.log"
    if ! run_bounded_command \
        "systemctl daemon-reload (cleanup)" \
        "$reload_log" \
        systemctl daemon-reload; then
        cleanup_status=1
    fi

    if [ "$cleanup_status" -eq 0 ]; then
        SERVICE_CREATED=0
    fi
    return "$cleanup_status"
}

if ! command -v systemctl >/dev/null 2>&1; then
    test_result_record FAIL "systemctl command not found on the DUT"
    test_result_finish
fi

SLEEP_COMMAND=$(command -v sleep)
if [ -z "$SLEEP_COMMAND" ]; then
    test_result_record FAIL "sleep command not found on the DUT"
    test_result_finish
fi

log_info "Starting $TESTNAME"
log_info "Testing bounded stop/start behavior for an isolated temporary systemd service"

if [ ! -d "$UNIT_FILE_DIR" ]; then
    test_result_record FAIL "systemd unit directory is missing: $UNIT_FILE_DIR"
    test_result_finish
fi

SERVICE_CREATED=1
if ! cat > "$UNIT_FILE" <<EOF
[Unit]
Description=Temporary qcom-linux-testkit service lifecycle test

[Service]
Type=simple
ExecStart=$SLEEP_COMMAND 300
TimeoutStopSec=5
EOF
then
    test_result_record FAIL "Could not create test-owned unit file $UNIT_FILE"
    test_result_finish
fi

reload_log="$RUN_DIR/${TESTNAME}.daemon-reload.log"
if ! run_bounded_command \
    "systemctl daemon-reload" \
    "$reload_log" \
    systemctl daemon-reload; then
    test_result_record FAIL "Could not load the test-owned unit $TEST_UNIT"
    test_result_finish
fi

service_log="$RUN_DIR/${TESTNAME}.start-initial.log"
if ! run_bounded_command \
    "systemctl start $TEST_UNIT" \
    "$service_log" \
    systemctl start "$TEST_UNIT"; then
    test_result_record FAIL "Could not start the test-owned service $TEST_UNIT"
    test_result_finish
fi

if ! wait_for_unit_state "$TEST_UNIT" active; then
    test_result_record FAIL "$TEST_UNIT did not reach ActiveState=active and SubState=running after creation"
    test_result_finish
fi

stop_log="$RUN_DIR/${TESTNAME}.stop.log"
if ! run_bounded_command \
    "systemctl stop $TEST_UNIT" \
    "$stop_log" \
    systemctl stop "$TEST_UNIT"; then
    test_result_record FAIL "Could not stop the test-owned service $TEST_UNIT"
    test_result_finish
fi

if ! wait_for_unit_state "$TEST_UNIT" stopped; then
    test_result_record FAIL "$TEST_UNIT did not reach ActiveState=inactive and SubState=dead after stop"
    test_result_finish
fi

start_log="$RUN_DIR/${TESTNAME}.start.log"
if ! run_bounded_command \
    "systemctl start $TEST_UNIT" \
    "$start_log" \
    systemctl start "$TEST_UNIT"; then
    test_result_record FAIL "Could not restart the test-owned service $TEST_UNIT"
    test_result_finish
fi

if ! wait_for_unit_state "$TEST_UNIT" active; then
    test_result_record FAIL "$TEST_UNIT did not reach ActiveState=active and SubState=running after restart"
    test_result_finish
fi

log_pass "$TEST_UNIT passed its stop/start state checks"

log_info "Completed $TESTNAME"
test_result_record PASS "systemctl stopped and restarted an isolated temporary service successfully"
test_result_finish
