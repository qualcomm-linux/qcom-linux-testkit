#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# qrtr_lookup_validation
# Verifies that QRTR services are registered on the target, using qrtr-lookup.
#   ./run.sh              passes when at least one "Test service" is registered
#   ./run.sh -t <target>  checks the QRTR instance ID of a named subsystem
#   ./run.sh -i <id>      checks a specific QRTR instance ID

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

TARGET_NAME=""
INSTANCE_ID=""
ARG_ERROR=""

# usage
# Prints the command-line help to stderr.
usage() {
    printf 'Usage: %s [-t <target_name>] [-i <instance_id>]\n' "$0" >&2
    printf '  -t <name>  Subsystem name, for example adsp, audio, cdsp, wpss, mpss\n' >&2
    printf '  -i <id>    QRTR instance ID to look for\n' >&2
    printf '  -h         Show this help\n' >&2
    printf 'Without options, the test passes when any "Test service" is registered.\n' >&2
}

# parse_args <args...>
# Sets TARGET_NAME and INSTANCE_ID. Prints the help and exits for -h. A bad
# option is recorded in ARG_ERROR and reported once the result file is ready.
parse_args() {
    while getopts ":t:i:h" opt; do
        case "$opt" in
            t)
                TARGET_NAME="$OPTARG"
                ;;
            i)
                INSTANCE_ID="$OPTARG"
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

TESTNAME="qrtr_lookup_validation"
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
    test_result_finish "FAIL" "$ARG_ERROR"
fi

# Packages are never installed on the target; a missing tool skips the test.
if ! CHECK_DEPS_RECOVER=0 CHECK_DEPS_NO_EXIT=1 check_dependencies qrtr-lookup grep awk tr; then
    test_result_finish "SKIP" "$TESTNAME SKIP: missing dependency (qrtr-lookup)"
fi

# A target name is resolved to its instance ID and replaces any -i value.
if [ -n "$TARGET_NAME" ]; then
    MAPPED_ID=$(get_qrtr_id_from_name "$TARGET_NAME")
    if [ -n "$MAPPED_ID" ]; then
        INSTANCE_ID="$MAPPED_ID"
        log_info "Mapped target '$TARGET_NAME' to Instance ID $INSTANCE_ID"
    else
        test_result_finish "FAIL" "Unknown target name '$TARGET_NAME'"
    fi
fi

case "$INSTANCE_ID" in
    *[!0-9]*)
        test_result_finish "FAIL" "$TESTNAME FAIL: instance ID must be a number, got '$INSTANCE_ID'"
        ;;
esac

# ---------- Main logic ----------
if [ -n "$INSTANCE_ID" ]; then
    # Mode 1: check one specific instance ID.
    log_info "Verifying specific Instance ID: $INSTANCE_ID"

    if qrtr_id_exists "$INSTANCE_ID"; then
        # The kernel log scan is informational and does not change the verdict.
        scan_dmesg_errors "$PWD" "qrtr|qmi" "dummy regulator|supply [^ ]+ not found|using dummy regulator" || true
        test_result_record "PASS" "Found service for ID $INSTANCE_ID"
    else
        test_result_record "FAIL" "Instance ID $INSTANCE_ID not found in qrtr-lookup output."
    fi
else
    # Mode 2: no target given. Accept any "Test service" entry; the instance ID
    # is the 3rd column of the qrtr-lookup line. Each remote processor (ADSP,
    # CDSP, GPDSP and others) registers a Test service when it boots, so finding
    # one shows that QRTR works for a booted subsystem. Other services (TFTP,
    # thermal and so on) are not counted on purpose. Use -t to require one
    # particular subsystem.
    log_info "No specific target provided. Scanning for ANY Test services..."

    FOUND_IDS=$(qrtr-lookup | grep "Test service" | awk '{print $3}')

    if [ -n "$FOUND_IDS" ]; then
        log_info "Found the following active Test Services:"

        for id in $FOUND_IDS; do
            name=$(get_qrtr_name_from_id "$id")
            log_info "  - ID $id : $name"
        done

        # Pass if at least one is found. The kernel log scan is informational.
        scan_dmesg_errors "$PWD" "qrtr|qmi" "dummy regulator|supply [^ ]+ not found|using dummy regulator" || true
        test_result_record "PASS" "Found active qrtr-lookup test services"
    else
        test_result_record "FAIL" "No 'Test service' lines found in qrtr-lookup output."
    fi
fi

test_result_finish
