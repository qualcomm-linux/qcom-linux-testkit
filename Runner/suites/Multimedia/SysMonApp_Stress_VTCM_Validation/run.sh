#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Runs the two-thread VTCM pairs in the unsigned PD.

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

TESTNAME="SysMonApp_Stress_VTCM_Validation"
# shellcheck disable=SC2034 # read by lib_sysmon.sh
SYSMON_SUITE_DIR="$SCRIPT_DIR"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=sysmon_cleanup
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

sysmon_defaults
sysmon_parse_args "$@"
sysmon_prepare

# Two-thread VTCM pairs in the unsigned PD, one result per T0:T1 pair.
for pair in $SM_VTCM_PAIRS; do
    t0=${pair%%:*}
    t1=${pair#*:}
    sysmon_run_vtcm "vtcm_${t0}_${t1}" "$t0" "$t1"
    sysmon_record "vtcm_${t0}_${t1}" || true
done

sysmon_thermal_report
test_result_finish
