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

SOC_SYSFS="/sys/devices/soc0"

# ---------------------------------------------------------------------------
# Chip family IDs, one "<family> <decimal id>" row per family, taken from IPCAT.
# To support a new SoC family, add a row here.
# ---------------------------------------------------------------------------
CHIP_FAMILIES="
Kodiak 118
Talos 92
Monaco 145
Lemans 131
Nord 156
Hawi 170
Kaanapali 160
Pakala 150
Agatti 110
Shikra 176
Eliza 159
Hamoa 136
Purwa 154
Glymur 161
Mahua 168
"

# ---------------------------------------------------------------------------
# Chip names, one "<chip_id> <family>" row per part. <chip_id> is the value of
# <debugfs>/qcom_socinfo/chip_id in upper case; it is matched as a shell pattern,
# so "?" stands for one character: X1P4?100 matches X1P4x100 as well as any
# X1P4<digit>100. Lines starting with "#" are comments. A chip_id that is not
# listed here is SKIPPED, not failed, so a new part needs a row before it is
# covered.
# ---------------------------------------------------------------------------
CHIP_IDS="
QCS615 Talos
QCS8300 Monaco
QCS8275 Monaco
QCS9100 Lemans
QCS9075 Lemans
QCM6490 Kodiak
QCS6490 Kodiak
QRB2210 Agatti
QCS2290 Agatti
QCM2290 Agatti
SM8850 Kaanapali
SM8750 Pakala
SM8975 Hawi
SA8797P Nord
X1E80100 Hamoa
X1P4?100 Purwa
SC8480XP Glymur
SC8440XP Mahua
IQ2390S Shikra
CQ2390S Shikra
CQ2390M Shikra
# Names that some parts report instead of, or in addition to, the part numbers.
QCS_PURWA Purwa
QCS_HAMOA Hamoa
QAM8?97P Nord
X2000094 Glymur
XG201032 Mahua
CQ7790S Eliza
CQ7790M Eliza
QCS_LEMANS Lemans
QCS_LEMANS_INDUSTRIAL Lemans
QCS_MONACO_INDUSTRIAL Monaco
QCS_MONACO_INDUSTRIAL_SAFE Monaco
QRB_AGATTI Agatti
QCS_AGATTI Agatti
QCM_AGATTI Agatti
"

# chipfam_id_for_family <family>
# Prints the decimal chip family ID of a family, or nothing when it is unknown.
chipfam_id_for_family() {
    printf '%s\n' "$CHIP_FAMILIES" | while read -r cf_name cf_id; do
        if [ "$cf_name" = "$1" ]; then
            printf '%s\n' "$cf_id"
            break
        fi
    done
}

# chipfam_name_for_id <decimal id>
# Prints the family name of a chip family ID, or nothing when it is unknown.
chipfam_name_for_id() {
    printf '%s\n' "$CHIP_FAMILIES" | while read -r cn_name cn_id; do
        if [ "$cn_id" = "$1" ]; then
            printf '%s\n' "$cn_name"
            break
        fi
    done
}

# chipfam_family_for_chip_id <CHIP_ID>
# Prints the family of a chip_id, or nothing when the chip_id is not listed. The
# first column of CHIP_IDS is used as a shell pattern on purpose.
chipfam_family_for_chip_id() {
    printf '%s\n' "$CHIP_IDS" | while read -r ci_pattern ci_family; do
        case "$ci_pattern" in
            ''|'#'*)
                continue
                ;;
        esac
        # shellcheck disable=SC2254
        case "$1" in
            $ci_pattern)
                printf '%s\n' "$ci_family"
                break
                ;;
        esac
    done
}

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"

# Never install packages on the target; skip when a base utility is missing.
if ! CHECK_DEPS_RECOVER=0 CHECK_DEPS_NO_EXIT=1 check_dependencies cat tr; then
    test_result_finish "SKIP" "$TESTNAME SKIP: required base utilities are unavailable"
fi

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
# failure whether or not the device is in the table.
if ! chip_raw=$(cat "$chip_file" 2>/dev/null); then
    test_result_finish "FAIL" "$TESTNAME FAIL: cannot read $chip_file"
fi

chip_shown=$(printf '%s' "$chip_raw" | tr -c '[:print:]' '?')
case "$chip_raw" in
    0x*|0X*)
        chip_hex="${chip_raw#0[xX]}"
        ;;
    *)
        test_result_finish "FAIL" "$TESTNAME FAIL: chip_family '$chip_shown' is not a 0x hexadecimal value"
        ;;
esac
case "$chip_hex" in
    ''|*[!0-9a-fA-F]*)
        test_result_finish "FAIL" "$TESTNAME FAIL: chip_family '$chip_shown' is not a single 0x hexadecimal value"
        ;;
esac
if [ "${#chip_hex}" -gt 8 ]; then
    test_result_finish "FAIL" "$TESTNAME FAIL: chip_family '$chip_shown' has more than 8 hexadecimal digits"
fi

# The format is checked, so the arithmetic conversion below is safe.
chip_dec=$((0x$chip_hex))
actual_family=$(chipfam_name_for_id "$chip_dec")
log_info "chip_family=$chip_raw ($chip_dec) family=${actual_family:-not in the table}"

# The machine string and SoC ID are logged for context only.
machine=""
if [ -r "$SOC_SYSFS/machine" ]; then
    machine=$(cat "$SOC_SYSFS/machine" 2>/dev/null)
    machine=$(printf '%s' "$machine" | tr -c '[:print:]' '?')
fi
soc_id=""
if [ -r "$SOC_SYSFS/soc_id" ]; then
    soc_id=$(tr -d '[:space:]' <"$SOC_SYSFS/soc_id" 2>/dev/null)
fi
log_info "SoC machine=${machine:-unknown} soc_id=${soc_id:-unknown}"

# The part is identified by chip_id, which comes from the same socinfo data. The
# value is normalized to upper case without whitespace so it can be matched.
chip_id_file="$socinfo_dir/chip_id"
if [ ! -e "$chip_id_file" ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: $chip_id_file is not exposed by this socinfo version, so the expected family is unknown (chip_family=$chip_raw, $chip_dec)"
fi
if ! chip_id_raw=$(cat "$chip_id_file" 2>/dev/null); then
    test_result_finish "FAIL" "$TESTNAME FAIL: cannot read $chip_id_file"
fi
chip_id=$(printf '%s' "$chip_id_raw" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]' | tr -c '[:print:]' '?')
log_info "chip_id=${chip_id:-empty}"

if [ -z "$chip_id" ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: chip_id is empty, so the expected family is unknown (chip_family=$chip_raw, $chip_dec)"
fi

expected_family=$(chipfam_family_for_chip_id "$chip_id")
if [ -z "$expected_family" ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: chip_id $chip_id is not in the chip table (chip_family=$chip_raw, $chip_dec); for a new device add its chip_id to CHIP_IDS, and its family ID to CHIP_FAMILIES if the family is new"
fi

expected_id=$(chipfam_id_for_family "$expected_family")
if ! is_unsigned_number "$expected_id"; then
    test_result_finish "FAIL" "$TESTNAME FAIL: the table maps chip_id $chip_id to family $expected_family, which has no valid ID in CHIP_FAMILIES"
fi

log_info "Expected for chip_id $chip_id: family=$expected_family id=$expected_id"

if [ "$chip_dec" -eq "$expected_id" ]; then
    test_result_record "PASS" "chip_id $chip_id reports chip_family $chip_raw ($chip_dec), the expected $expected_family family"
else
    test_result_record "FAIL" "chip_id $chip_id reports chip_family $chip_raw ($chip_dec, ${actual_family:-not in the table}) but $expected_family ($expected_id) is expected"
fi

test_result_finish
