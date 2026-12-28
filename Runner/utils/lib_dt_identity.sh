#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Runtime device-tree root identity helpers (expected compatible/model and
# socinfo cross-checks). Source after functestlib.sh.

# dt_identity_parse_args [args...]
# Read --expected-compatible, --expected-model and --require-dt-msm-id 0|1
# (any position) into DTRHC_EXPECTED_COMPATIBLE, DTRHC_EXPECTED_MODEL and
# DTRHC_REQUIRE_DT_MSM_ID (default 0); other arguments are ignored here.
# Returns 3 when an option has no value or --require-dt-msm-id is not 0 or 1.
dt_identity_parse_args() {
    DTRHC_EXPECTED_COMPATIBLE=""
    DTRHC_EXPECTED_MODEL=""
    DTRHC_REQUIRE_DT_MSM_ID=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --expected-compatible)
                [ "$#" -ge 2 ] || return 3
                DTRHC_EXPECTED_COMPATIBLE="$2"
                shift
                ;;
            --expected-model)
                [ "$#" -ge 2 ] || return 3
                DTRHC_EXPECTED_MODEL="$2"
                shift
                ;;
            --require-dt-msm-id)
                [ "$#" -ge 2 ] || return 3
                case "$2" in
                    0|1) DTRHC_REQUIRE_DT_MSM_ID="$2" ;;
                    *) return 3 ;;
                esac
                shift
                ;;
        esac
        shift
    done
    export DTRHC_EXPECTED_COMPATIBLE DTRHC_EXPECTED_MODEL DTRHC_REQUIRE_DT_MSM_ID
}

# dt_identity_fdt_sha256 [fdt-file]
# Print the sha256 of the flattened device tree the kernel booted with
# (/sys/firmware/fdt). Returns 1 when the file or sha256sum is missing.
dt_identity_fdt_sha256() {
    difs_file="${1:-/sys/firmware/fdt}"
    [ -r "$difs_file" ] || return 1
    command -v sha256sum >/dev/null 2>&1 || return 1
    sha256sum "$difs_file" 2>/dev/null | awk '{ print $1 }'
}

# dt_identity_pair_match <cells> <first> <second|-> <wildcard-flag>
# <cells> is a dt_property_u32_cells line of (first, second) pairs. Print
# "match" when a pair has first == <first> and, when <second> is not "-",
# second == <second> or (wildcard flag 1) second == 0. Print "nomatch" when
# no pair does and "odd" when the cell count is not even.
dt_identity_pair_match() {
    printf '%s\n' "$1" | awk -v f="$2" -v s="$3" -v w="$4" '
        {
            if (NF % 2) { print "odd"; exit }
            for (i = 1; i < NF; i += 2)
                if ($i + 0 == f + 0 && (s == "-" || $(i + 1) + 0 == s + 0 || (w == 1 && $(i + 1) + 0 == 0))) { print "match"; exit }
            print "nomatch"
        }'
}

# dt_identity_validate <dt-root>
# Identity checks of the runtime root node, each recorded with
# test_result_record and logged with its evidence:
#   - EXPECTED_COMPATIBLE / EXPECTED_MODEL (DTRHC_EXPECTED_*), SKIP when unset;
#   - the socinfo machine source is logged, never compared with the root
#     compatible: socinfo sets machine to the part name of its soc_id table
#     (derivative parts such as QCS9075 share the base SoC device tree), and
#     the soc core falls back to the DT /model when the id is not in the
#     table (drivers/soc/qcom/socinfo.c socinfo_machine(), drivers/base/soc.c
#     soc_attr_read_machine()), so no public mapping ties it to a compatible;
#   - root qcom,msm-id (socinfo_dt_msm_ids) lists the socinfo soc_id with a
#     version of 0 or not above the socinfo revision: PASS. A board may boot
#     a sibling SoC's DTB, and UEFI or FIT boot does not select the DTB by
#     msm-id, so a mismatch is a warning with the compared values, and a FAIL
#     only with DTRHC_REQUIRE_DT_MSM_ID=1 (as SoCinfo_ABI_Validation);
#   - root qcom,board-id holds the socinfo hardware_platform in bits 7-0 of
#     a pair's first cell (bits 23-8 carry the platform version, logged
#     against debugfs platform_version) and hardware_platform_subtype in the
#     second cell (0 is the wildcard): <0x10008 0> matches platform 8;
#   - the sha256 of /sys/firmware/fdt is logged.
# SoC sources: DTRHC_SOC_DEVICES_DIR (default /sys/devices) for the soc
# device whose family is Snapdragon, and the qcom_socinfo debugfs directory
# (DTRHC_SOCINFO_DEBUGFS overrides it).
dt_identity_validate() {
    div_root="$1"
    [ -d "$div_root" ] || return 3
    div_compat=$(dt_property_text "$div_root" compatible 2>/dev/null || true)
    div_model=$(dt_property_text "$div_root" model 2>/dev/null || true)

    div_sha=$(dt_identity_fdt_sha256 "${DTRHC_FDT_FILE:-/sys/firmware/fdt}" 2>/dev/null || true)
    if [ -n "$div_sha" ]; then
        log_info "Identity: /sys/firmware/fdt sha256=$div_sha"
    else
        log_info "Identity: /sys/firmware/fdt sha256 unavailable (file or sha256sum missing)"
    fi

    if [ -n "${DTRHC_EXPECTED_COMPATIBLE:-}" ]; then
        div_found=0
        for div_tok in $div_compat; do
            if [ "$div_tok" = "$DTRHC_EXPECTED_COMPATIBLE" ]; then
                div_found=1
            fi
        done
        log_info "Identity: expected compatible '$DTRHC_EXPECTED_COMPATIBLE', root compatible list: $div_compat"
        if [ "$div_found" -eq 1 ]; then
            test_result_record "PASS" "Root compatible list contains expected '$DTRHC_EXPECTED_COMPATIBLE'"
        else
            test_result_record "FAIL" "Root compatible list [$div_compat] does not contain expected '$DTRHC_EXPECTED_COMPATIBLE'"
        fi
    else
        test_result_record "SKIP" "EXPECTED_COMPATIBLE is not set, root compatible expectation not checked"
    fi

    if [ -n "${DTRHC_EXPECTED_MODEL:-}" ]; then
        log_info "Identity: expected model '$DTRHC_EXPECTED_MODEL', root model '$div_model'"
        if [ "$div_model" = "$DTRHC_EXPECTED_MODEL" ]; then
            test_result_record "PASS" "Root model equals expected '$DTRHC_EXPECTED_MODEL'"
        else
            test_result_record "FAIL" "Root model '$div_model' differs from expected '$DTRHC_EXPECTED_MODEL'"
        fi
    else
        test_result_record "SKIP" "EXPECTED_MODEL is not set, root model expectation not checked"
    fi

    div_soc_dir=$(socinfo_find_soc_device "${DTRHC_SOC_DEVICES_DIR:-/sys/devices}" 2>/dev/null || true)
    if [ -z "$div_soc_dir" ]; then
        test_result_record "SKIP" "No Qualcomm socinfo soc device under ${DTRHC_SOC_DEVICES_DIR:-/sys/devices}, socinfo cross-checks not run"
        return 0
    fi
    div_machine=$(socinfo_read_value "$div_soc_dir/machine" 2>/dev/null || true)
    div_socid=$(socinfo_read_value "$div_soc_dir/soc_id" 2>/dev/null || true)
    div_rev=$(socinfo_read_value "$div_soc_dir/revision" 2>/dev/null || true)
    log_info "Identity: socinfo $div_soc_dir machine='$div_machine' soc_id='$div_socid' revision='$div_rev'"

    if [ -z "$div_machine" ]; then
        log_info "Identity: socinfo machine is absent (soc_id '$div_socid' is not in the kernel socinfo table and the DT has no /model)"
    elif [ -n "$div_model" ] && [ "$div_machine" = "$div_model" ]; then
        log_info "Identity: socinfo machine equals the DT /model, so soc_id '$div_socid' is not in the kernel socinfo name table (soc core fallback)"
    else
        log_info "Identity: socinfo machine '$div_machine' is the socinfo part name of soc_id '$div_socid'; root compatible: $div_compat"
    fi

    if dt_node_has_property "$div_root" qcom,msm-id; then
        div_cells=$(socinfo_dt_msm_ids "$div_root" 2>/dev/null | tr '\n' ' ')
        div_cells=${div_cells% }
        log_info "Identity: root qcom,msm-id cells: ${div_cells:-unreadable}; socinfo soc_id='$div_socid' revision='$div_rev'; require_dt_msm_id=${DTRHC_REQUIRE_DT_MSM_ID:-0}"
        div_maj=${div_rev%%.*}
        div_min=${div_rev#*.}
        div_res=""
        if [ -z "$div_cells" ]; then
            test_result_record "FAIL" "Root qcom,msm-id is not a whole number of 32-bit cells"
        elif ! is_unsigned_number "$div_socid"; then
            test_result_record "FAIL" "socinfo soc_id '$div_socid' is not a number, qcom,msm-id [$div_cells] cannot be checked"
        elif ! is_unsigned_number "$div_maj" || ! is_unsigned_number "$div_min"; then
            test_result_record "FAIL" "socinfo revision '$div_rev' is not MAJOR.MINOR, qcom,msm-id [$div_cells] version cannot be checked"
        else
            div_ver=$((div_maj * 65536 + div_min))
            div_res=$(dt_identity_pair_match "$div_cells" "$div_socid" - 0)
            if [ "$div_res" = "match" ]; then
                div_res=$(printf '%s\n' "$div_cells" | awk -v id="$div_socid" -v v="$div_ver" '
                    { for (i = 1; i < NF; i += 2) if ($i + 0 == id + 0 && ($(i + 1) + 0 == 0 || $(i + 1) + 0 <= v + 0)) { print "match"; exit } print "version" }')
            fi
            case "$div_res" in
                match)
                    test_result_record "PASS" "Root qcom,msm-id [$div_cells] lists socinfo soc_id $div_socid with a version of 0 or not above revision $div_rev ($div_ver)"
                    ;;
                odd)
                    test_result_record "FAIL" "Root qcom,msm-id has an odd number of cells [$div_cells], expected (soc_id, version) pairs"
                    ;;
                *)
                    if [ "$div_res" = "version" ]; then
                        div_why="lists soc_id $div_socid only with a version above socinfo revision $div_rev ($div_ver)"
                    else
                        div_why="does not list socinfo soc_id $div_socid"
                    fi
                    if [ "${DTRHC_REQUIRE_DT_MSM_ID:-0}" = "1" ]; then
                        test_result_record "FAIL" "Root qcom,msm-id [$div_cells] $div_why (require_dt_msm_id=1)"
                    else
                        log_warn "Identity: root qcom,msm-id [$div_cells] $div_why; the booted DTB may target a sibling SoC and UEFI/FIT boot does not select it by msm-id, not judged (use --require-dt-msm-id 1 to enforce)"
                    fi
                    ;;
            esac
        fi
    else
        test_result_record "SKIP" "Root qcom,msm-id is not present"
    fi

    if dt_node_has_property "$div_root" qcom,board-id; then
        div_dbg="${DTRHC_SOCINFO_DEBUGFS:-}"
        if [ -z "$div_dbg" ]; then
            div_dbgroot=$(socinfra_debugfs_root 2>/dev/null || true)
            if [ -n "$div_dbgroot" ]; then
                div_dbg="$div_dbgroot/qcom_socinfo"
            fi
        fi
        div_plat=""
        div_sub="-"
        div_pver=""
        if [ -n "$div_dbg" ]; then
            div_plat=$(socinfo_read_value "$div_dbg/hardware_platform" 2>/dev/null || true)
            div_subv=$(socinfo_read_value "$div_dbg/hardware_platform_subtype" 2>/dev/null || true)
            div_pver=$(socinfo_read_value "$div_dbg/platform_version" 2>/dev/null || true)
            if [ -n "$div_subv" ]; then
                div_sub=$div_subv
            fi
        fi
        div_brc=0
        div_cells=$(dt_property_u32_cells "$div_root" qcom,board-id 2>/dev/null) || div_brc=$?
        if ! is_unsigned_number "$div_plat"; then
            test_result_record "SKIP" "socinfo hardware_platform is not exposed (debugfs ${div_dbg:-unavailable}), qcom,board-id cross-check not run"
        elif [ "$div_sub" != "-" ] && ! is_unsigned_number "$div_sub"; then
            test_result_record "FAIL" "socinfo hardware_platform_subtype '$div_sub' is not a number"
        elif [ "$div_brc" -ne 0 ] || [ -z "$div_cells" ]; then
            test_result_record "FAIL" "Root qcom,board-id is not a whole number of 32-bit cells (dt_property_u32_cells rc=$div_brc)"
        else
            # Bits 7-0 of the first cell are the platform type and bits 23-8
            # the platform version (qcom,board-id binding).
            div_typed=$(printf '%s\n' "$div_cells" | awk '
                NF % 2 { print; exit }
                { for (i = 1; i < NF; i += 2) printf "%s%d %s", (i > 1 ? " " : ""), $i % 256, $(i + 1); print "" }')
            div_vers=$(printf '%s\n' "$div_cells" | awk '
                { for (i = 1; i < NF; i += 2) printf "%s%d.%d", (i > 1 ? " " : ""), int($i / 65536) % 256, int($i / 256) % 256; print "" }')
            log_info "Identity: root qcom,board-id cells: $div_cells (type subtype pairs: $div_typed; platform versions: $div_vers); socinfo hardware_platform=$div_plat subtype=$div_sub platform_version=${div_pver:-unavailable} (version logged only)"
            div_res=$(dt_identity_pair_match "$div_typed" "$div_plat" "$div_sub" 1)
            case "$div_res" in
                match) test_result_record "PASS" "Root qcom,board-id [$div_cells] (platform type, subtype pairs: $div_typed) matches socinfo hardware_platform $div_plat subtype $div_sub" ;;
                odd) test_result_record "FAIL" "Root qcom,board-id has an odd number of cells [$div_cells], expected (platform, subtype) pairs" ;;
                *) test_result_record "FAIL" "Root qcom,board-id [$div_cells] (platform type, subtype pairs: $div_typed) has no pair for socinfo hardware_platform $div_plat subtype $div_sub" ;;
            esac
        fi
    else
        test_result_record "SKIP" "Root qcom,board-id is not present"
    fi
    return 0
}

# dt_identity_snapshot <dt-root>
# Print the raw root identity bytes as one line:
# compatible|model|qcom,msm-id|qcom,board-id (lowercase hex, empty when a
# property is absent). Returns 3 for a missing root and 1 when the root
# compatible is unreadable, so a repeat reader compares the exact bytes.
dt_identity_snapshot() {
    [ -d "$1" ] || return 3
    dis_compat=$(dt_property_hex "$1" compatible 2>/dev/null || true)
    [ -n "$dis_compat" ] || return 1
    printf '%s|%s|%s|%s\n' "$dis_compat" \
        "$(dt_property_hex "$1" model 2>/dev/null || true)" \
        "$(dt_property_hex "$1" qcom,msm-id 2>/dev/null || true)" \
        "$(dt_property_hex "$1" qcom,board-id 2>/dev/null || true)"
}

# dt_identity_dmesg_lines <out-dir>
# Scan the OF/devicetree/fdt related kernel error lines (scan_dmesg_errors,
# module filtered, its parameters, benign and counted lines are logged) and set
# DT_IDENTITY_DMESG_LINES to their count (0 when the log is clean or
# unreadable). Call it in the current shell, never inside $(...):
# DMESG_ACCESS_STATUS and DMESG_ACCESS_PROVIDER are set by the scan and are
# lost in a subshell.
# Fault filter of the scan: a fault block counts only when its header or a
# stack frame is in OF code (an of_*, __of_*, fdt_* or unflatten_* symbol,
# drivers/of/, or an "OF:" line), never by a substring such as the "of" in
# handle_softirqs or "soft lockup".
DT_IDENTITY_DMESG_FAULT_REGEX='(^|[^[:alnum:]_])(__)?(of|fdt|unflatten)_[[:alnum:]_]*\+0x|drivers/of/|(^|[][:space:]])OF:'
dt_identity_dmesg_lines() {
    scan_dmesg_errors "$1" 'OF|devicetree|device tree|fdt' '' "$DT_IDENTITY_DMESG_FAULT_REGEX" || true
    DT_IDENTITY_DMESG_LINES=0
    export DT_IDENTITY_DMESG_LINES
    if [ -r "$1/dmesg_errors.log" ]; then
        DT_IDENTITY_DMESG_LINES=$(wc -l <"$1/dmesg_errors.log" | tr -d '[:space:]')
    fi
    return 0
}
