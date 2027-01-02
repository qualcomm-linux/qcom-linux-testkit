#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Invalid test numbers are rejected without hang or DSP crash, and a valid test passes before and after them.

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

TESTNAME="SysMonApp_Stress_Negative_Validation"
# shellcheck disable=SC2034 # read by lib_sysmon.sh
SYSMON_SUITE_DIR="$SCRIPT_DIR"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=sysmon_cleanup
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

sysmon_defaults
SM_TESTS="0 30 99999"
sysmon_parse_args "$@"
sysmon_prepare

# Invalid test numbers must be rejected, never reported as pass, never hang
# and never take the DSP down. A rejection is a non-zero exit status or a fail
# status line; a death by signal is a crash, not a rejection. A valid test
# runs first: when it fails, the FastRPC path itself is broken and a non-pass
# answer would not prove a rejection. It runs again at the end, to show the
# DSP still serves clients.
ref=""
for t in $SM_HVX_TESTS; do
    ref=$t
    break
done
if [ -z "$ref" ]; then
    test_result_finish FAIL "no valid reference test: --hvx-tests is empty"
fi
sysmon_run_test "ref_$ref" "$ref"
if ! sysmon_record "ref_$ref"; then
    test_result_finish FAIL "valid test $ref fails before the negative cases, so a rejection cannot be told from a broken FastRPC path (see $SM_OUT/ref_$ref.log)"
fi
for t in $SM_TESTS; do
    sysmon_run_test "bad_$t" "$t"
    bad_line=$(sysmon_fail_line "$SM_OUT/bad_$t.log")
    if [ "$SM_WIN_RC" -ne 0 ]; then
        test_result_record FAIL "invalid test $t: $SM_WIN_REASON (verdict $SM_VERDICT)"
    elif [ "$SM_VERDICT" = HANG ]; then
        test_result_record FAIL "invalid test $t: sysMonApp did not return within ${SM_TIMEOUT}s"
    elif [ "$SM_RC" -eq 126 ] || [ "$SM_RC" -eq 127 ]; then
        test_result_record FAIL "invalid test $t: sysMonApp could not be executed (exit $SM_RC)"
    elif [ "$SM_RC" -gt 128 ] && [ "$SM_RC" -lt 160 ]; then
        test_result_record FAIL "invalid test $t: sysMonApp killed by signal $((SM_RC - 128)) (rc=$SM_RC), a crash is not a rejection (see $SM_OUT/bad_$t.log)"
    elif [ "$SM_VERDICT" = PASS ]; then
        test_result_record FAIL "invalid test $t: reported as pass (rc=$SM_RC), expected a rejection"
    elif [ "$SM_VERDICT" = NOHMX ]; then
        test_result_record FAIL "invalid test $t: answered 'HMX not supported' (rc=$SM_RC), not a rejection of the test number"
    elif [ "$SM_RC" -eq 0 ] && [ -z "$bad_line" ]; then
        test_result_record FAIL "invalid test $t: exit 0 with neither a pass nor a fail status line (fail-re '$SM_FAIL_RE'), no rejection reported"
    else
        test_result_record PASS "invalid test $t rejected (rc=$SM_RC${bad_line:+, line: $bad_line}), DSP unaffected"
    fi
done
sysmon_run_test "recover_$ref" "$ref"
sysmon_record "recover_$ref" || true

sysmon_thermal_report
test_result_finish
