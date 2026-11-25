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
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh"
TESTNAME="SystemReady_ACS_Result_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

RESULTS=""
REQUIRED_SUITES=""
SUMMARY_SHA256=""

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Validate and import the compliance verdicts of an existing Arm SystemReady ACS report.
  --results <value>  Explicit ACS results directory containing acs_summary/acs_jsons
  --required-suites <value>  Optional comma-separated suite names required by the validation job
  --summary-sha256 <value>  Optional expected merged_results.json digest from the producing job
EOF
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
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"

pkg_apply_runtime_dependency_policy
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat awk grep sed tr uname mkdir mktemp date; then
    test_result_finish SKIP "Required shell tools remain unavailable after permitted dependency recovery"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"


if [ -n "$SUMMARY_SHA256" ] && ! printf '%s\n' "$SUMMARY_SHA256" | grep -Eq '^[0-9a-fA-F]{64}$'; then
    test_result_finish FAIL "--summary-sha256 must contain exactly 64 hexadecimal characters"
fi
if [ -z "$RESULTS" ]; then
    test_result_finish SKIP "Provide --results from a completed ACS job, this suite does not boot or run the ACS image"
fi
if [ ! -d "$RESULTS" ]; then
    test_result_finish FAIL "Selected --results=$RESULTS is not a directory, provide the completed ACS results directory"
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies python3; then
    test_result_finish SKIP "ACS report ingestion requires image-provided python3"
fi
summary="$RESULTS/acs_summary/acs_jsons/merged_results.json"
if [ ! -r "$summary" ]; then
    test_result_finish FAIL "Selected ACS result directory has no readable merged_results.json, finish the ACS parser or correct --results"
fi
# shellcheck disable=SC2034 # Shared finish invokes owned parser cleanup.
TEST_RESULT_CLEANUP=bounded_timeout_cancel
trap 'test_result_finish FAIL "ACS report ingestion interrupted"' HUP INT TERM
run_with_bounded_timeout 30 python3 "$TOOLS/systemready_acs_report.py" "$summary" "$OUT_DIR" "$REQUIRED_SUITES" "$SUMMARY_SHA256" >"$OUT_DIR/parser.log" 2>&1
parser_status=$?
log_file_with_label ACS-parser "$OUT_DIR/parser.log"
if [ "$parser_status" -ne 0 ] || [ ! -s "$OUT_DIR/compliance.tsv" ]; then
    reason=$(tail -n 1 "$OUT_DIR/parser.log" 2>/dev/null)
    test_result_finish FAIL "ACS summary is incomplete, malformed or mismatched (${reason:-parser status=$parser_status}), inspect $OUT_DIR/parser.log"
fi
while IFS="$(printf '\t')" read -r verdict detail; do
    case "$detail" in
        *[Ww]aiver*)
            log_warn "Imported ACS result uses waivers, $detail"
            ;;
    esac
    test_result_record "$verdict" "Imported ACS result, $detail"
done <"$OUT_DIR/compliance.tsv"

test_result_finish
