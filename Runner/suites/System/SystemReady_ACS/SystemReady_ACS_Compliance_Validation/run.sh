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
TESTNAME="SystemReady_ACS_Compliance_Validation"
RES_FILE="$PWD/$TESTNAME.res"
CASES_FILE="$PWD/${TESTNAME}_cases.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
: >"$CASES_FILE" || test_result_finish FAIL "Cannot write $CASES_FILE under CWD=$PWD"

RESULTS=""
REQUIRED_SUITES=""
SUMMARY_SHA256=""
FIRMWARE_FINGERPRINT=""
DUMP=0

# usage
# Print supported options without executing validation.
usage() {
    cat <<USAGE
Usage: $0 [options]
Check that the Arm SystemReady ACS automated run finished on this firmware and
report the ACS compliance verdict of each suite and overall, from
merged_results.json. Run in the Arm SystemReady DT ACS Linux after the automated run.
  --results <dir>  acs_results directory; default: /mnt/acs_results_template/acs_results,
                   /mnt/acs_results, then the BOOT_ACS partition mounted read-only
  --required-suites <list>  Comma-separated ACS suites that must have run, e.g. SCT,FWTS,BSA
  --summary-sha256 <hex>  Expected merged_results.json SHA256 from the producing job
  --firmware-fingerprint <text>  Build fingerprint the SMBIOS BIOS version must contain
  --dump <0|1>  1 prints the results as a base64 gzip tarball between
                SYSTEMREADY-ACS-ARCHIVE-BEGIN/END lines (default 0)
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
            --required-suites)
                REQUIRED_SUITES="$2"
                ;;
            --summary-sha256)
                SUMMARY_SHA256="$2"
                ;;
            --firmware-fingerprint)
                FIRMWARE_FINGERPRINT="$2"
                ;;
            --dump)
                DUMP="$2"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"

if [ -n "$SUMMARY_SHA256" ] && ! printf '%s\n' "$SUMMARY_SHA256" | grep -Eq '^[0-9a-fA-F]{64}$'; then
    test_result_finish FAIL "--summary-sha256 must contain exactly 64 hexadecimal characters"
fi
case "$DUMP" in
    0|1)
        ;;
    *)
        test_result_finish FAIL "--dump must be 0 or 1, got $DUMP"
        ;;
esac
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"
# shellcheck disable=SC2034 # Shared finish runs the parser and mount cleanup.
TEST_RESULT_CLEANUP=acs_suite_cleanup
trap 'test_result_finish FAIL "SystemReady_ACS_Compliance_Validation interrupted"' HUP INT TERM

acs_results_locate "$RESULTS" "$OUT_DIR"
locate_status=$?
# Print the archive first: it is the evidence for an unfinished run as well.
if [ "$DUMP" = 1 ] && [ "$locate_status" -eq 0 ]; then
    if acs_results_dump_archive "$ACS_RESULTS" "$OUT_DIR"; then
        acs_case_record PASS archive-dump "results archived to the console" "$CASES_FILE"
    else
        acs_case_record FAIL archive-dump "$ACS_FAILURE" "$CASES_FILE"
    fi
fi
if ! acs_results_prepare "$RESULTS" "$OUT_DIR"; then
    acs_case_record FAIL acs-completed "$ACS_FAILURE" "$CASES_FILE"
    test_result_finish FAIL "$ACS_FAILURE"
fi
acs_case_record PASS acs-completed "$ACS_RESULTS/acs_summary/acs_jsons/merged_results.json present" "$CASES_FILE"
if [ -n "$FIRMWARE_FINGERPRINT" ]; then
    acs_firmware_fingerprint_check "$FIRMWARE_FINGERPRINT"
    case $? in
        0)
            acs_case_record PASS firmware-fingerprint-dmi "SMBIOS BIOS version contains $FIRMWARE_FINGERPRINT" "$CASES_FILE"
            ;;
        1)
            acs_case_record FAIL firmware-fingerprint-dmi "SMBIOS BIOS version lacks $FIRMWARE_FINGERPRINT, the results may come from other firmware" "$CASES_FILE"
            ;;
        *)
            acs_case_record FAIL firmware-fingerprint-dmi "/sys/class/dmi/id/bios_version unreadable, the firmware publishes no SMBIOS BIOS version" "$CASES_FILE"
            ;;
    esac
fi
if ! acs_report_import "$OUT_DIR" "$CASES_FILE" compliance "$ACS_RESULTS" "$OUT_DIR" "$REQUIRED_SUITES" "$SUMMARY_SHA256"; then
    test_result_finish FAIL "ACS summary is malformed, incomplete or mismatched: $ACS_FAILURE"
fi
test_result_finish
