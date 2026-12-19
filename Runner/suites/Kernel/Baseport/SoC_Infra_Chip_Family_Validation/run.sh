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

TESTNAME="SoC_Infra_Chip_Family_Validation"
RES_FILE="./$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# Inputs, normally passed from the LAVA yaml params:
#   EXPECTED_CHIP_FAMILY   The chip family ID that this platform is expected to
#                          report, as a decimal number (145) or a 0x hexadecimal
#                          number (0x91). It is supplied by the job and is not
#                          kept in this repository. When it is empty the test
#                          has nothing to compare with and is skipped.
#   SHOW_CHIP_IDENTIFIERS  1 prints the reported and the expected values. The
#                          default 0 keeps them out of the logs and the messages.
EXPECTED_CHIP_FAMILY="${EXPECTED_CHIP_FAMILY:-}"
SHOW_CHIP_IDENTIFIERS="${SHOW_CHIP_IDENTIFIERS:-0}"

# chipfam_to_decimal <text>
# Prints the decimal value of a decimal number or a 0x hexadecimal number of at
# most 8 digits. Returns 1 for anything else. Leading zeros of a decimal number
# are removed first, so they are never read as octal.
chipfam_to_decimal() {
    ctd_in="$1"
    case "$ctd_in" in
        0x*|0X*)
            ctd_hex="${ctd_in#0[xX]}"
            case "$ctd_hex" in
                ''|*[!0-9a-fA-F]*)
                    return 1
                    ;;
            esac
            [ "${#ctd_hex}" -le 8 ] || return 1
            printf '%s\n' "$((0x$ctd_hex))"
            ;;
        *)
            case "$ctd_in" in
                ''|*[!0-9]*)
                    return 1
                    ;;
            esac
            [ "${#ctd_in}" -le 10 ] || return 1
            ctd_dec="$ctd_in"
            while [ "${#ctd_dec}" -gt 1 ] && [ "${ctd_dec#0}" != "$ctd_dec" ]; do
                ctd_dec="${ctd_dec#0}"
            done
            printf '%s\n' "$ctd_dec"
            ;;
    esac
}

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"

# Report a missing base utility here, up front. Package recovery is left to the
# shared provider, which honors TESTKIT_IMAGE_ONLY. socinfra_debugfs_root uses
# grep, and tr cleans the value that is printed in an error message.
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat tr grep; then
    test_result_finish "SKIP" "$TESTNAME SKIP: required base utilities are unavailable"
fi

case "$SHOW_CHIP_IDENTIFIERS" in
    0|1)
        ;;
    *)
        test_result_finish "FAIL" "$TESTNAME FAIL: SHOW_CHIP_IDENTIFIERS must be 0 or 1"
        ;;
esac

# debugfs and the qcom_socinfo directory are optional: they need CONFIG_DEBUG_FS,
# a mount and a socinfo driver that exposes chip_family. Their absence is a SKIP.
if ! debugfs_root=$(socinfra_debugfs_root); then
    test_result_finish "SKIP" "$TESTNAME SKIP: debugfs is not mounted or not readable, so qcom_socinfo is unavailable (mount -t debugfs debugfs /sys/kernel/debug, run as root)"
fi
socinfo_dir="$debugfs_root/qcom_socinfo"
if [ ! -d "$socinfo_dir" ] || [ ! -r "$socinfo_dir" ] || [ ! -x "$socinfo_dir" ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: $socinfo_dir is not available, the kernel does not expose socinfo in debugfs"
fi
chip_file="$socinfo_dir/chip_family"
if [ ! -e "$chip_file" ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: $chip_file is not exposed by this socinfo version"
fi

# From here on the interface exists, so an unreadable or malformed value is a
# failure, whether or not a reference was supplied.
if ! chip_raw=$(cat "$chip_file" 2>/dev/null); then
    test_result_finish "FAIL" "$TESTNAME FAIL: cannot read chip_family"
fi
case "$chip_raw" in
    0x*|0X*)
        ;;
    *)
        test_result_finish "FAIL" "$TESTNAME FAIL: chip_family is not a 0x hexadecimal value"
        ;;
esac
if ! chip_dec=$(chipfam_to_decimal "$chip_raw"); then
    test_result_finish "FAIL" "$TESTNAME FAIL: chip_family is not a single 0x hexadecimal value of at most 8 digits"
fi
if [ "$SHOW_CHIP_IDENTIFIERS" = "1" ]; then
    chip_shown=$(printf '%s' "$chip_raw" | tr -c '[:print:]' '?')
    log_info "chip_family=$chip_shown ($chip_dec)"
fi

# The expected family is an input, so it is independent of the value under test.
if [ -z "$EXPECTED_CHIP_FAMILY" ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: no expected chip family was supplied (EXPECTED_CHIP_FAMILY is empty), so the reported value cannot be judged"
fi
if ! expected_dec=$(chipfam_to_decimal "$EXPECTED_CHIP_FAMILY"); then
    test_result_finish "FAIL" "$TESTNAME FAIL: EXPECTED_CHIP_FAMILY is not a decimal or 0x hexadecimal number"
fi
if [ "$SHOW_CHIP_IDENTIFIERS" = "1" ]; then
    log_info "expected chip family=$expected_dec"
fi

if [ "$chip_dec" -eq "$expected_dec" ]; then
    test_result_record "PASS" "chip_family matches the expected chip family"
else
    if [ "$SHOW_CHIP_IDENTIFIERS" = "1" ]; then
        test_result_record "FAIL" "chip_family $chip_dec differs from the expected chip family $expected_dec"
    else
        test_result_record "FAIL" "chip_family differs from the expected chip family (values hidden, set SHOW_CHIP_IDENTIFIERS=1 to print them)"
    fi
fi

test_result_finish
