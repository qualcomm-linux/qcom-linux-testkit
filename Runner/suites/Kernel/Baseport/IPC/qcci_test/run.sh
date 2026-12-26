#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# qcci_test
# Validates the QMI framework with the qcci_test utility. It runs one of the
# Basic (1), Data (2) or Indication (3) tests against a QMI "Test service"
# instance found with qrtr-lookup.

# ---------- Repo env + helpers ----------
SCRIPT_DIR="$(
  cd "$(dirname "$0")" || exit 1
  pwd
)"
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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"

# Defaults: Basic test on the first detected service.
TEST_TYPE=1
SERVICE_INDEX=0
ARG_ERROR=""

# usage
# Prints the command-line help to stderr.
usage() {
    printf 'Usage: %s [-t <test_type>] [-s <service_index>]\n' "$0" >&2
    printf '  -t <1|2|3>   Test Type (1=Basic, 2=Data, 3=Ind). Default: 1\n' >&2
    printf '  -s <index>   Service Index (0, 1, 2...). Default: 0\n' >&2
    printf '  -h           Show this help\n' >&2
}

# parse_args <args...>
# Sets TEST_TYPE and SERVICE_INDEX. Prints the help and exits for -h. A bad
# option is recorded in ARG_ERROR and reported once the result file is ready.
parse_args() {
    while getopts ":t:s:h" opt; do
        case "$opt" in
            t)
                TEST_TYPE="$OPTARG"
                ;;
            s)
                SERVICE_INDEX="$OPTARG"
                ;;
            h)
                usage
                exit 0
                ;;
            :)
                ARG_ERROR="Missing value for option: -$OPTARG"
                ;;
            *)
                ARG_ERROR="Invalid option: -$OPTARG"
                ;;
        esac
    done
}

parse_args "$@"

TESTNAME="qcci_test"
test_path=$(find_test_case_by_name "$TESTNAME")
if [ -z "$test_path" ] || ! cd "$test_path"; then
    log_fail "$TESTNAME : Test directory not found."
    printf '%s FAIL\n' "$TESTNAME" >"./$TESTNAME.res" 2>/dev/null || true
    exit 1
fi
RES_FILE="./$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"

if [ -n "$ARG_ERROR" ]; then
    usage
    test_result_finish "FAIL" "$TESTNAME FAIL: $ARG_ERROR"
fi

case "$TEST_TYPE" in
    ''|*[!0-9]*)
        test_result_finish "FAIL" "$TESTNAME FAIL: test type must be a number, got '$TEST_TYPE'"
        ;;
esac
case "$SERVICE_INDEX" in
    ''|*[!0-9]*)
        test_result_finish "FAIL" "$TESTNAME FAIL: service index must be a number, got '$SERVICE_INDEX'"
        ;;
esac

# The test needs the QMI test binary and qrtr-lookup. Packages are never
# installed on the target; a missing tool skips the test.
if ! CHECK_DEPS_RECOVER=0 CHECK_DEPS_NO_EXIT=1 check_dependencies qcci_test qrtr-lookup grep; then
    test_result_finish "SKIP" "$TESTNAME SKIP: missing dependencies (qcci_test, qrtr-lookup)"
fi

# ---------- Pre-flight checks ----------
# Count the QMI test services that are registered (0-based index below).
SERVICE_COUNT=$(qrtr-lookup | grep -c "Test service")

if [ "$SERVICE_COUNT" -eq 0 ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: no QMI test services found via qrtr-lookup"
fi

if [ "$SERVICE_INDEX" -ge "$SERVICE_COUNT" ]; then
    test_result_finish "FAIL" "$TESTNAME FAIL: requested service index $SERVICE_INDEX but only $SERVICE_COUNT service(s) found"
fi

# ---------- Test execution ----------
log_info "Configuration: Type=$TEST_TYPE (1=Basic, 2=Data, 3=Ind), Service Index=$SERVICE_INDEX"

if qcci_test -t "$TEST_TYPE" -s "$SERVICE_INDEX"; then
    # The kernel log scan is informational and does not change the verdict.
    scan_dmesg_errors "$PWD" "qcci|qmi|qrtr" "dummy regulator|supply [^ ]+ not found|using dummy regulator" || true
    test_result_record "PASS" "QCCI test (type $TEST_TYPE) on service index $SERVICE_INDEX passed"
else
    test_result_record "FAIL" "QCCI test (type $TEST_TYPE) on service index $SERVICE_INDEX failed"
fi

test_result_finish
