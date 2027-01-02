#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# L0 smoke: sysMonApp payload present, CDSP running, one stress test answers and passes.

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
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_sysmon.sh"

TESTNAME="SysMonApp_Stress_Smoke"
# shellcheck disable=SC2034 # read by lib_sysmon.sh
SYSMON_SUITE_DIR="$SCRIPT_DIR"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=sysmon_cleanup
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

sysmon_defaults
SM_TESTS="8"
sysmon_parse_args "$@"
sysmon_prepare

log_info "L0: payload present, $SM_DOMAIN running, one test answers"
test_result_record PASS "prerequisites: root, payload $SYSMON_BIN, $SM_DOMAIN running"
sysmon_run_list smoke "$SM_TESTS"

sysmon_thermal_report
test_result_finish
