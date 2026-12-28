#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the Qualcomm socinfo driver interface: the soc device it registers
# exposes well-formed machine, family, soc_id and revision attributes, and its
# debugfs view contains the entries the reported socinfo format defines.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"

TESTNAME="SoCinfo_ABI_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

EXPECT_SOC_ID=""
EXPECT_MACHINE=""
EXPECT_REVISION=""
REQUIRE_DT_MSM_ID=0
REQUIRE_SOCINFO_NAME=0

usage() {
    cat <<EOF
Usage: $0 [--expect-soc-id N] [--expect-machine NAME] [--expect-revision M.N]
          [--require-dt-msm-id 0|1] [--require-socinfo-name 0|1] [--help]

  --expect-soc-id      Require this decimal soc_id (default: discovered only).
  --expect-machine     Require this machine name (default: discovered only).
  --expect-revision    Require this major.minor revision (default: discovered only).
  --require-dt-msm-id  1 fails when the device-tree qcom,msm-id does not list
                       the running soc_id (default 0: warn only).
  --require-socinfo-name
                       1 fails when machine is the device-tree model, which
                       the kernel uses when soc_id is not in the socinfo.c
                       table (default 0: reported as the fallback).
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --expect-soc-id|--expect-machine|--expect-revision|--require-dt-msm-id|--require-socinfo-name)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --expect-soc-id) EXPECT_SOC_ID=$2 ;;
                --expect-machine) EXPECT_MACHINE=$2 ;;
                --expect-revision) EXPECT_REVISION=$2 ;;
                --require-dt-msm-id) REQUIRE_DT_MSM_ID=$2 ;;
                --require-socinfo-name) REQUIRE_SOCINFO_NAME=$2 ;;
            esac
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
case "$REQUIRE_DT_MSM_ID" in
    0|1) ;;
    *) test_result_finish FAIL "--require-dt-msm-id must be 0 or 1, got '$REQUIRE_DT_MSM_ID'" ;;
esac
case "$REQUIRE_SOCINFO_NAME" in
    0|1) ;;
    *) test_result_finish FAIL "--require-socinfo-name must be 0 or 1, got '$REQUIRE_SOCINFO_NAME'" ;;
esac
if [ -n "$EXPECT_SOC_ID" ] && ! is_unsigned_number "$EXPECT_SOC_ID"; then
    test_result_finish FAIL "--expect-soc-id must be a decimal number, got '$EXPECT_SOC_ID'"
fi
if [ -n "$EXPECT_REVISION" ]; then
    printf '%s\n' "$EXPECT_REVISION" | grep -Eq '^[0-9]+\.[0-9]+$' ||
        test_result_finish FAIL "--expect-revision must be major.minor, got '$EXPECT_REVISION'"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr cat cut od head readlink basename; then
    test_result_finish SKIP "Image-provided utilities for socinfo validation are unavailable (awk grep sed tr cat cut od head readlink basename)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

# cleanup
# Unload the socinfo module only when this test loaded it.
cleanup() {
    if [ "${SOCINFO_MODULE_LOADED:-0}" -eq 1 ]; then
        SOCINFO_MODULE_LOADED=0
        modprobe -r socinfo >/dev/null 2>&1 || log_warn "The socinfo module loaded by this test could not be unloaded"
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "socinfo validation interrupted"' HUP INT TERM

socinfo_require_driver
case $? in
    0) test_result_record PASS "qcom-socinfo platform device is bound to the socinfo driver" ;;
    2) test_result_finish SKIP "$SOCINFO_REASON" ;;
    *) test_result_finish FAIL "$SOCINFO_REASON" ;;
esac

SOC_DIR=$(socinfo_find_soc_device /sys/bus/soc/devices) ||
    test_result_finish FAIL "socinfo is bound but no soc device reports family Snapdragon under /sys/bus/soc/devices, soc_device_register did not publish the socinfo attributes"
log_info "socinfo soc device: $SOC_DIR"
ls -l "$SOC_DIR" >"$OUT_DIR/soc-device.log" 2>&1 || true

# Each attribute is read twice: the values are fixed at probe, so a
# difference between reads is a driver fault.
for attr in machine family soc_id revision serial_number; do
    if [ ! -e "$SOC_DIR/$attr" ]; then
        printf '%s=<absent>\n' "$attr" >>"$OUT_DIR/soc-attributes.log"
        continue
    fi
    v1=$(socinfo_read_value "$SOC_DIR/$attr") || v1="<unreadable>"
    v2=$(socinfo_read_value "$SOC_DIR/$attr") || v2="<unreadable>"
    printf '%s=%s\n' "$attr" "$v1" >>"$OUT_DIR/soc-attributes.log"
    if [ "$v1" != "$v2" ]; then
        test_result_record FAIL "$attr changed between reads: '$v1' then '$v2'"
    fi
done
log_file_with_label "socinfo attributes" "$OUT_DIR/soc-attributes.log"

attr_value() {
    sed -n "s/^$1=//p" "$OUT_DIR/soc-attributes.log" | head -n 1
}
MACHINE=$(attr_value machine)
SOC_ID=$(attr_value soc_id)
REVISION=$(attr_value revision)
SERIAL=$(attr_value serial_number)

# socinfo.c sets family to "Snapdragon", soc_id to the decimal SMEM id and
# revision to "%u.%u" of the SMEM version. machine is the socinfo.c table name
# or, for an id missing from that table, the device-tree model (drivers/base/soc.c).
if is_unsigned_number "$SOC_ID" && [ "$SOC_ID" -gt 0 ]; then
    test_result_record PASS "soc_id is a nonzero decimal SMEM id: $SOC_ID"
else
    test_result_record FAIL "soc_id must be a nonzero decimal SMEM id, got '$SOC_ID'"
fi
if printf '%s\n' "$REVISION" | grep -Eq '^[0-9]+\.[0-9]+$'; then
    test_result_record PASS "revision is major.minor: $REVISION"
else
    test_result_record FAIL "revision must be major.minor, got '$REVISION'"
fi
case "$MACHINE" in
    ''|'<absent>'|'<unreadable>')
        test_result_record FAIL "machine is missing or unreadable, socinfo.c has no name for soc_id $SOC_ID and the device tree has no model"
        ;;
    *)
        if socinfo_value_well_formed text "$MACHINE"; then
            dt_root=$(dt_runtime_root 2>/dev/null || true)
            dt_model=""
            [ -n "$dt_root" ] && dt_model=$(dt_property_text "$dt_root" model 2>/dev/null || true)
            if [ -n "$dt_model" ] && [ "$MACHINE" = "$dt_model" ]; then
                # socinfo_machine() has no name for this id, and
                # soc_device_register() then reads the device-tree model.
                fallback="machine is the device-tree model '$dt_model', not a SoC name: soc_id $SOC_ID is not in this kernel's socinfo table, add it to drivers/soc/qcom/socinfo.c and include/dt-bindings/arm/qcom,ids.h"
                if [ "$REQUIRE_SOCINFO_NAME" -eq 1 ]; then
                    test_result_record FAIL "$fallback"
                else
                    log_warn "$fallback"
                    test_result_record PASS "machine is the device-tree model fallback '$MACHINE', soc_id $SOC_ID has no socinfo table name (--require-socinfo-name 1 fails this)"
                fi
            else
                test_result_record PASS "machine is the socinfo table name: $MACHINE"
            fi
        else
            test_result_record FAIL "machine contains non-printable characters: '$MACHINE'"
        fi
        ;;
esac
if [ -n "$SERIAL" ] && [ "$SERIAL" != "<absent>" ]; then
    if socinfo_value_well_formed u32 "$SERIAL"; then
        log_info "serial_number is a 32-bit decimal value"
    else
        test_result_record FAIL "serial_number must be a 32-bit decimal value as printed by socinfo.c, got '$SERIAL'"
    fi
fi

if [ -n "$EXPECT_SOC_ID" ]; then
    if [ "$SOC_ID" = "$EXPECT_SOC_ID" ]; then
        test_result_record PASS "soc_id matches the expected $EXPECT_SOC_ID"
    else
        test_result_record FAIL "soc_id is $SOC_ID, expected $EXPECT_SOC_ID"
    fi
fi
if [ -n "$EXPECT_MACHINE" ]; then
    if [ "$MACHINE" = "$EXPECT_MACHINE" ]; then
        test_result_record PASS "machine matches the expected $EXPECT_MACHINE"
    else
        test_result_record FAIL "machine is '$MACHINE', expected '$EXPECT_MACHINE'"
    fi
fi
if [ -n "$EXPECT_REVISION" ]; then
    if [ "$REVISION" = "$EXPECT_REVISION" ]; then
        test_result_record PASS "revision matches the expected $EXPECT_REVISION"
    else
        test_result_record FAIL "revision is '$REVISION', expected '$EXPECT_REVISION'"
    fi
fi

# A DTB that names its SoC ids through qcom,msm-id normally includes the
# running id. Boards may boot a sibling SoC's DTB, and UEFI or FIT boot does
# not select the DTB by msm-id, so a mismatch fails only on request.
dt_root=$(dt_runtime_root 2>/dev/null || true)
if [ -n "$dt_root" ] && msm_ids=$(socinfo_dt_msm_ids "$dt_root"); then
    log_info "qcom,msm-id cells: $(printf '%s\n' "$msm_ids" | tr '\n' ' ')"
    if printf '%s\n' "$msm_ids" | grep -qx "$SOC_ID"; then
        test_result_record PASS "soc_id $SOC_ID is listed in the device-tree qcom,msm-id property"
    else
        if [ "$REQUIRE_DT_MSM_ID" -eq 1 ]; then
            test_result_record FAIL "soc_id $SOC_ID is not listed in the device-tree qcom,msm-id property, the booted DTB targets another SoC"
        else
            log_warn "soc_id $SOC_ID is not listed in the device-tree qcom,msm-id property, the booted DTB may target a sibling SoC; use --require-dt-msm-id 1 to enforce the match"
        fi
    fi
else
    log_info "The device tree has no qcom,msm-id property, the DTB SoC id cross-check does not apply"
fi

# debugfs view: info_fmt selects which entries socinfo_debugfs_init() creates.
dbg_root=$(socinfra_debugfs_root 2>/dev/null || true)
dbg_cfg=$(kernel_config_state CONFIG_DEBUG_FS 2>/dev/null || printf '%s\n' unknown)
if [ -z "$dbg_root" ]; then
    test_result_record SKIP "debugfs is not mounted (CONFIG_DEBUG_FS=$dbg_cfg), the socinfo format view was not checked; mount debugfs at /sys/kernel/debug to include it"
elif [ ! -d "$dbg_root/qcom_socinfo" ]; then
    test_result_record FAIL "debugfs is mounted at $dbg_root but qcom_socinfo is missing, socinfo_debugfs_init() did not run"
else
    SOCDBG="$dbg_root/qcom_socinfo"
    ls -R "$SOCDBG" >"$OUT_DIR/qcom_socinfo-tree.log" 2>&1 || true
    if ! fmt=$(socinfo_format_version "$SOCDBG"); then
        test_result_record FAIL "qcom_socinfo/info_fmt is unreadable or not 0x%08x: '$(cat "$SOCDBG/info_fmt" 2>/dev/null)'"
    else
        fmt_major=${fmt% *}
        fmt_minor=${fmt#* }
        log_info "socinfo format $fmt_major.$fmt_minor"
        socinfo_expected_debugfs_files "$fmt_major" "$fmt_minor" >"$OUT_DIR/expected-debugfs.log"
        exp_rc=$?
        if [ "$exp_rc" -eq 2 ]; then
            test_result_record SKIP "socinfo format $fmt_major.$fmt_minor is outside the 0.1 to 0.23 range handled by socinfo.c, so the driver exposes only info_fmt; the per-format debugfs check does not apply"
        else
            missing=""
            malformed=""
            checked=0
            while IFS= read -r entry; do
                [ -n "$entry" ] || continue
                checked=$((checked + 1))
                if [ ! -e "$SOCDBG/$entry" ]; then
                    missing="$missing $entry"
                    continue
                fi
                kind=$(socinfo_debugfs_value_kind "$entry")
                val=$(cat "$SOCDBG/$entry" 2>/dev/null) || val=""
                printf '%s=%s\n' "$entry" "$val" >>"$OUT_DIR/qcom_socinfo-values.log"
                # Text entries may legitimately be empty or multi-line (build_id,
                # pmic lists); only the numeric formats are strict.
                case "$kind" in
                    hex|u32)
                        socinfo_value_well_formed "$kind" "$val" || malformed="$malformed $entry=$val"
                        ;;
                esac
            done <"$OUT_DIR/expected-debugfs.log"
            if [ -n "$missing" ]; then
                test_result_record FAIL "socinfo format $fmt_major.$fmt_minor defines debugfs entries that are missing:$missing"
            fi
            if [ -n "$malformed" ]; then
                test_result_record FAIL "socinfo debugfs entries do not match the driver output format:$malformed"
            fi
            if [ -z "$missing" ] && [ -z "$malformed" ]; then
                test_result_record PASS "All $checked debugfs entries of socinfo format $fmt_major.$fmt_minor are present and well-formed"
            fi
            if [ "$fmt_minor" -ge 10 ] && { [ -z "$SERIAL" ] || [ "$SERIAL" = "<absent>" ]; }; then
                test_result_record FAIL "socinfo format $fmt_major.$fmt_minor carries serial_num but the soc device has no serial_number attribute"
            fi
        fi
    fi
fi

# scan_dmesg_errors reports socinfo lines with error wording and faults with
# socinfo frames. "Couldn't find socinfo" (qcom_socinfo_probe()) has no such
# wording, so the snapshot is also searched for it. An empty or unreadable
# kernel log proves nothing and is a SKIP.
if scan_dmesg_errors "$OUT_DIR" "qcom-socinfo|socinfo" "dummy regulator"; then
    cp "$DMESG_ERRORS" "$OUT_DIR/socinfo-errors.log"
fi
if [ "${DMESG_ACCESS_STATUS:-unavailable}" != available ]; then
    test_result_record SKIP "The kernel log is unavailable (dmesg status ${DMESG_ACCESS_STATUS:-unknown}, see $OUT_DIR/dmesg_access.log), socinfo probe errors cannot be checked"
else
    grep -Ei "Couldn't find socinfo|socinfo.*(fail|error)" "$OUT_DIR/dmesg_snapshot.log" >>"$OUT_DIR/socinfo-errors.log" 2>/dev/null
    if [ -s "$OUT_DIR/socinfo-errors.log" ]; then
        log_file_with_label "socinfo" "$OUT_DIR/socinfo-errors.log" 10
        test_result_record FAIL "Kernel log reports socinfo errors: $(head -n 1 "$OUT_DIR/socinfo-errors.log")"
    else
        test_result_record PASS "No socinfo errors or faults in the kernel log ($(wc -l <"$OUT_DIR/dmesg_snapshot.log" | tr -d ' ') lines from $DMESG_ACCESS_PROVIDER)"
    fi
fi

test_result_finish
