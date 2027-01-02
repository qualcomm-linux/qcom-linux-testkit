#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_systemready_acs.sh"
TESTNAME="SystemReady_ACS_Standalone_Validation"
RES_FILE="$PWD/$TESTNAME.res"
CASES_FILE="$PWD/${TESTNAME}_cases.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
: >"$CASES_FILE" || test_result_finish FAIL "Cannot write $CASES_FILE under CWD=$PWD"

RESULTS=""

# usage
# Print supported options without executing validation.
usage() {
    cat <<USAGE
Usage: $0 [options]
Report one testcase per check of the ACS Linux tools: capsule update, PSCI, SMBIOS, block device read/write, ethtool, network boot, runtime device mapping and FF-A.
Run in the Arm SystemReady DT ACS Linux after the automated ACS run.
  --results <dir>  acs_results directory; default: /mnt/acs_results_template/acs_results,
                   /mnt/acs_results, then the BOOT_ACS partition mounted read-only
USAGE
}

# parse_args <arguments>...
# Parse explicit values before accessing runtime evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$2" in
            --*)
                test_result_finish FAIL "Missing value for $1 before option=$2"
                ;;
        esac
        case "$1" in
            --results)
                RESULTS="$2"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"
# shellcheck disable=SC2034 # Shared finish runs the parser and mount cleanup.
TEST_RESULT_CLEANUP=acs_suite_cleanup
trap 'test_result_finish FAIL "SystemReady_ACS_Standalone_Validation interrupted"' HUP INT TERM

if ! acs_results_prepare "$RESULTS" "$OUT_DIR"; then
    test_result_finish FAIL "$ACS_FAILURE"
fi
if ! acs_report_import "$OUT_DIR" "$CASES_FILE" suite standalone "$ACS_RESULTS" "$OUT_DIR"; then
    test_result_finish FAIL "ACS standalone results are malformed or incomplete: $ACS_FAILURE"
fi
test_result_finish
