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
TESTNAME="Firmware_Build_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

EXPECTED_VERSION=""

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Validate the firmware-published BIOS version against the deployment contract.
  --expected-version <value>  Exact expected SMBIOS BIOS version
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
            --expected-version)
                EXPECTED_VERSION="$2"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr uname; then
    test_result_finish SKIP "Required shell tools are missing from the image, install awk, grep, sed, tr and uname"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"

# The kernel (drivers/firmware/dmi_scan.c, dmi-id.c) publishes the raw SMBIOS
# tables under /sys/firmware/dmi/tables and one dmi/id attribute per DMI string
# the tables carry. bios_version is the SMBIOS Type 0 BIOS Version string.
version_file=/sys/class/dmi/id/bios_version
dmi_tables=/sys/firmware/dmi/tables
smbios_present=0
if [ -e "$dmi_tables/DMI" ] || [ -d /sys/class/dmi/id ]; then
    smbios_present=1
fi
{
    printf 'smbios_tables=%s\n' "$([ -e "$dmi_tables/DMI" ] && printf present || printf absent)"
    for dmi_attr in bios_vendor bios_version bios_date sys_vendor product_name board_name; do
        if [ -r "/sys/class/dmi/id/$dmi_attr" ]; then
            printf '%s=%s\n' "$dmi_attr" "$(cat "/sys/class/dmi/id/$dmi_attr" 2>/dev/null)"
        else
            printf '%s=<absent>\n' "$dmi_attr"
        fi
    done
} >"$OUT_DIR/dmi-id.log"
log_file_with_label "DMI-ID" "$OUT_DIR/dmi-id.log"
if [ "$smbios_present" -eq 0 ]; then
    test_result_finish SKIP "The boot firmware installs no SMBIOS table ($dmi_tables/DMI and /sys/class/dmi/id are absent), so it publishes no BIOS version; use boot-console validation for that firmware"
fi
if [ ! -e "$version_file" ]; then
    test_result_finish FAIL "The boot firmware publishes an SMBIOS table without the Type 0 BIOS Version string ($version_file is absent), so the firmware build cannot be identified; the firmware must fill SMBIOS Type 0"
fi
if ! cat "$version_file" >"$OUT_DIR/bios-version.log"; then
    test_result_finish FAIL "Cannot read exposed firmware version=$version_file"
fi
version=$(cat "$OUT_DIR/bios-version.log")
log_info "Firmware SMBIOS BIOS version=${version:-empty}, expected=${EXPECTED_VERSION:-not supplied}"
if [ -z "$(printf '%s' "$version" | tr -d '[:space:]')" ]; then
    test_result_finish FAIL "The boot firmware publishes an empty SMBIOS Type 0 BIOS Version string, so the firmware build cannot be identified; the firmware must fill SMBIOS Type 0"
fi
if [ -z "$EXPECTED_VERSION" ]; then
    test_result_finish SKIP "Firmware BIOS version=$version has no independent expectation, provide --expected-version from the deployed firmware build metadata"
fi
if [ "$version" = "$EXPECTED_VERSION" ]; then
    test_result_record PASS "Firmware BIOS version matches expected=$EXPECTED_VERSION"
else
    test_result_record FAIL "Firmware BIOS version=$version differs from expected=$EXPECTED_VERSION"
fi

test_result_finish
