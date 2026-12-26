#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# fastcv_collect_test_markers LOG_FILE MODULE FUNCTION WITHOUT_OPERATION_MODE
# Classify success and failure markers emitted by supported fastcv_test builds.
# Inputs: a readable command log, the selected module, an optional function,
# and a 0/1 without-operation-mode flag. Output: no stdout.
# Returns: 0 after parsing or 1 when the log is unreadable.
# Side effects: updates FASTCV_MARKER_FAILURE_COUNT, FASTCV_MARKER_FIT_COUNT,
# FASTCV_MARKER_PROFILE_SUMMARY_COUNT, FASTCV_MARKER_PROFILE_CASE_PASS_COUNT,
# FASTCV_MARKER_MODULE_COUNT, FASTCV_MARKER_FUNCTION_COUNT, and
# FASTCV_MARKER_WITHOUT_MODE_COUNT for the caller.
fastcv_collect_test_markers() {
    fcctm_log="$1"
    fcctm_module="$2"
    fcctm_function="$3"
    fcctm_without_mode="$4"

    FASTCV_MARKER_FAILURE_COUNT=0
    FASTCV_MARKER_FIT_COUNT=0
    FASTCV_MARKER_PROFILE_SUMMARY_COUNT=0
    FASTCV_MARKER_PROFILE_CASE_PASS_COUNT=0
    FASTCV_MARKER_MODULE_COUNT=0
    FASTCV_MARKER_FUNCTION_COUNT=0
    FASTCV_MARKER_WITHOUT_MODE_COUNT=0
    fcctm_profile_function_count=0

    [ -r "$fcctm_log" ] || return 1

    # Exported result state for suite callers.
    # shellcheck disable=SC2034
    FASTCV_MARKER_FAILURE_COUNT=$(grep -E -c \
        '(^FASTCV_TEST, .*=>FAIL[[:space:]]*$)|(^FASTCV_PROFILE, .* :: FAIL([,[:space:]]|$))|(^((FASTCV_PROFILE, )?FIT:\(FeatureName=>FASTCV, Overall=>FAIL\))[[:space:]]*$)' \
        "$fcctm_log" 2>/dev/null || true)
    # Exported result state for suite callers.
    # shellcheck disable=SC2034
    FASTCV_MARKER_FIT_COUNT=$(grep -E -c \
        '^FIT:\(FeatureName=>FASTCV, Overall=>PASS\)[[:space:]]*$' \
        "$fcctm_log" 2>/dev/null || true)
    # Exported result state for suite callers.
    # shellcheck disable=SC2034
    FASTCV_MARKER_PROFILE_SUMMARY_COUNT=$(grep -E -c \
        '^FASTCV_PROFILE, FIT:\(FeatureName=>FASTCV, Overall=>PASS\)[[:space:]]*$' \
        "$fcctm_log" 2>/dev/null || true)
    # Exported result state for suite callers.
    # shellcheck disable=SC2034
    FASTCV_MARKER_PROFILE_CASE_PASS_COUNT=$(grep -E -c \
        '^FASTCV_PROFILE, .+ :: PASS(,|[[:space:]]*$)' \
        "$fcctm_log" 2>/dev/null || true)

    if [ "$fcctm_module" = "ALL" ]; then
        # Exported result state for suite callers.
        # shellcheck disable=SC2034
        FASTCV_MARKER_MODULE_COUNT=$(grep -E -c \
            '^FASTCV_TEST, [^=]+=>PASS[[:space:]]*$' \
            "$fcctm_log" 2>/dev/null || true)
    else
        # Exported result state for suite callers.
        # shellcheck disable=SC2034
        FASTCV_MARKER_MODULE_COUNT=$(grep -F -c \
            "FASTCV_TEST, $fcctm_module=>PASS" \
            "$fcctm_log" 2>/dev/null || true)
    fi

    if [ -n "$fcctm_function" ]; then
        FASTCV_MARKER_FUNCTION_COUNT=$(grep -E -c \
            "^Function chosen: ${fcctm_function}[[:space:]]*$" \
            "$fcctm_log" 2>/dev/null || true)
        fcctm_profile_function_count=$(grep -E -c \
            "^FASTCV_PROFILE, $fcctm_function :: PASS(,|[[:space:]]*$)" \
            "$fcctm_log" 2>/dev/null || true)
        FASTCV_MARKER_FUNCTION_COUNT=$((
            FASTCV_MARKER_FUNCTION_COUNT +
            fcctm_profile_function_count
        ))
    fi

    if [ "$fcctm_without_mode" -eq 1 ]; then
        # Exported result state for suite callers.
        # shellcheck disable=SC2034
        FASTCV_MARKER_WITHOUT_MODE_COUNT=$(grep -F -c \
            'Running fastCV API without calling setOperationMode is pass' \
            "$fcctm_log" 2>/dev/null || true)
    fi

    return 0
}

# fastcv_prepare_runtime_packages
# Ensure the FastCV runtime package set on supported host distributions.
# Inputs: none. Output: no machine-readable stdout contract.
# Returns: 0 when packages are ready, 1 when required recovery fails, and 2
# when the target is an image-managed or otherwise unsupported distribution.
# Side effects: may configure Qualcomm RPM repositories on CentOS/RHEL and may
# install mapped packages through lib_pkg_provider.sh. Package-set upgrades are
# disabled for this operation and the prior policy is restored before return.
# Yocto remains unchanged.
fastcv_prepare_runtime_packages() {
    fcprp_os_id="$(pkg_detect_os_id)"

    for fcprp_helper in \
        pkg_provider_init \
        pkg_ensure_host_distro_package_set_present \
        pkg_prepare_qualcomm_rpm_overlay_repositories \
        pkg_ensure_required_package_set_present \
        pkg_verify_package_set_installed \
        pkg_package_recovery_supported_os; do
        if ! command -v "$fcprp_helper" >/dev/null 2>&1; then
            log_error "FastCV package preparation helper is unavailable: $fcprp_helper"
            return 1
        fi
    done

    if ! pkg_package_recovery_supported_os "$fcprp_os_id"; then
        log_info "[FASTCV-PACKAGES] action=image-provided os=$fcprp_os_id set=fastcv-runtime"
        return 2
    fi

    if ! pkg_provider_init; then
        log_error "FastCV package provider initialization failed"
        return 1
    fi

    if pkg_verify_package_set_installed fastcv-runtime; then
        log_info "[FASTCV-PACKAGES] action=already-ready os=$fcprp_os_id set=fastcv-runtime upgrades=disabled"
        return 0
    fi

    fcprp_previous_set_upgrade="$PKG_PACKAGE_SET_UPGRADE"
    PKG_PACKAGE_SET_UPGRADE=0
    fcprp_rc=0

    case "$fcprp_os_id" in
        centos|rhel)
            if ! pkg_prepare_qualcomm_rpm_overlay_repositories; then
                fcprp_rc=1
            fi
            ;;
    esac

    if [ "$fcprp_rc" -eq 0 ] &&
       ! pkg_ensure_host_distro_package_set_present fastcv-runtime; then
        fcprp_rc=1
    fi

    PKG_PACKAGE_SET_UPGRADE="$fcprp_previous_set_upgrade"

    if [ "$fcprp_rc" -ne 0 ]; then
        return "$fcprp_rc"
    fi

    log_info "[FASTCV-PACKAGES] action=ready os=$fcprp_os_id set=fastcv-runtime upgrades=disabled"
    return 0
}

# fastcv_module_results LOG OUT
# Write one "<MODULE> <PASS|FAIL>" line per module found in a fastcv_test log.
# A module reported more than once is FAIL when any report is FAIL.
# Inputs: readable log and output path. Output: no stdout.
# Returns: 0 when at least one module line was found, 1 otherwise.
# Side effects: replaces OUT.
fastcv_module_results() {
    fcmr_log="$1"
    fcmr_out="$2"

    : >"$fcmr_out" || return 1
    [ -r "$fcmr_log" ] || return 1
    sed -n 's/^FASTCV_TEST, \([^=,[:space:]][^=]*\)=>\(PASS\|FAIL\)[[:space:]]*$/\1 \2/p' \
        "$fcmr_log" 2>/dev/null |
        awk '
            {
                if (!($1 in st)) { order[++n] = $1; st[$1] = $2 }
                else if ($2 == "FAIL") st[$1] = "FAIL"
            }
            END { for (i = 1; i <= n; i++) printf "%s %s\n", order[i], st[order[i]] }
        ' >"$fcmr_out"
    [ -s "$fcmr_out" ]
}

# fastcv_profile_results LOG OUT
# Write one "<FUNCTION> <PASS|FAIL>" line per function reported in the profile
# dialect "FASTCV_PROFILE, <function> :: PASS|FAIL". Returns 0 when any found.
# Side effects: replaces OUT.
fastcv_profile_results() {
    fcpr_log="$1"
    fcpr_out="$2"

    : >"$fcpr_out" || return 1
    [ -r "$fcpr_log" ] || return 1
    sed -n 's/^FASTCV_PROFILE, \([A-Za-z0-9_]*\) :: \(PASS\|FAIL\)\([,[:space:]].*\)\{0,1\}$/\1 \2/p' \
        "$fcpr_log" 2>/dev/null |
        awk '
            {
                if (!($1 in st)) { order[++n] = $1; st[$1] = $2 }
                else if ($2 == "FAIL") st[$1] = "FAIL"
            }
            END { for (i = 1; i <= n; i++) printf "%s %s\n", order[i], st[order[i]] }
        ' >"$fcpr_out"
    [ -s "$fcpr_out" ]
}

# fastcv_expected_modules SPEC CSV OUT
# Resolve the expected module list, one upper-case name per line, into OUT.
# SPEC is "table" (derive from the first column of the FastCVTestTable.csv
# control table: rows whose first field is a module-like token, header and
# comment rows skipped), "none" (empty list) or a comma-separated list.
# Returns: 0 when OUT holds at least one module or SPEC is none, 1 otherwise.
# Side effects: replaces OUT.
fastcv_expected_modules() {
    fcem_spec=$(printf '%s\n' "$1" | tr '[:lower:]' '[:upper:]')
    fcem_csv="$2"
    fcem_out="$3"

    : >"$fcem_out" || return 1
    case "$fcem_spec" in
        NONE)
            return 0
            ;;
        TABLE)
            [ -r "$fcem_csv" ] || return 1
            tr -d '\r' <"$fcem_csv" |
                awk -F, '
                    /^[[:space:]]*#/ { next }
                    {
                        f = $1
                        gsub(/^[[:space:]]+|[[:space:]]+$/, "", f)
                        f = toupper(f)
                        if (f !~ /^[A-Z][A-Z0-9_+-]*$/) next
                        if (f == "MODULE" || f == "MODULENAME" || f == "NAME") next
                        if (!(f in seen)) { seen[f] = 1; print f }
                    }
                ' >"$fcem_out"
            ;;
        *)
            printf '%s\n' "$fcem_spec" | tr ',' '\n' |
                awk '
                    {
                        gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0)
                        if ($0 ~ /^[A-Z][A-Z0-9_+-]*$/ && !($0 in seen)) { seen[$0] = 1; print $0 }
                    }
                ' >"$fcem_out"
            ;;
    esac
    [ -s "$fcem_out" ]
}

# fastcv_check_module_table RESULTS EXPECTED
# Compare module results with the expected list and print one console line per
# module: "[FASTCV-MODULE] module=<M> status=<PASS|FAIL|MISSING>".
# Returns: 0 when every expected module is PASS, 1 otherwise.
# Side effects: sets FASTCV_TABLE_PASSED, FASTCV_TABLE_FAILED,
# FASTCV_TABLE_MISSING (counts), FASTCV_TABLE_BAD (space separated names).
fastcv_check_module_table() {
    fccmt_results="$1"
    fccmt_expected="$2"

    FASTCV_TABLE_PASSED=0
    FASTCV_TABLE_FAILED=0
    FASTCV_TABLE_MISSING=0
    FASTCV_TABLE_BAD=""

    while IFS= read -r fccmt_mod; do
        [ -n "$fccmt_mod" ] || continue
        fccmt_st=$(awk -v m="$fccmt_mod" 'toupper($1) == toupper(m) { print $2; exit }' "$fccmt_results" 2>/dev/null)
        case "$fccmt_st" in
            PASS)
                FASTCV_TABLE_PASSED=$((FASTCV_TABLE_PASSED + 1))
                ;;
            FAIL)
                FASTCV_TABLE_FAILED=$((FASTCV_TABLE_FAILED + 1))
                FASTCV_TABLE_BAD="$FASTCV_TABLE_BAD $fccmt_mod"
                ;;
            *)
                fccmt_st="MISSING"
                FASTCV_TABLE_MISSING=$((FASTCV_TABLE_MISSING + 1))
                FASTCV_TABLE_BAD="$FASTCV_TABLE_BAD $fccmt_mod"
                ;;
        esac
        log_info "[FASTCV-MODULE] module=$fccmt_mod status=$fccmt_st"
    done <"$fccmt_expected"

    [ "$FASTCV_TABLE_FAILED" -eq 0 ] && [ "$FASTCV_TABLE_MISSING" -eq 0 ]
}

# fastcv_dsp_prereq
# Check that the CDSP remoteproc is running and a FastRPC device node exists.
# Roots can be redirected with FASTCV_REMOTEPROC_ROOT and FASTCV_DEV_ROOT.
# Returns: 0 when both are present, 1 otherwise with FASTCV_DSP_REASON set.
# shellcheck disable=SC2034
fastcv_dsp_prereq() {
    fcdp_rp="${FASTCV_REMOTEPROC_ROOT:-/sys/class/remoteproc}"
    fcdp_dev="${FASTCV_DEV_ROOT:-/dev}"
    fcdp_found=0
    fcdp_state="absent"
    FASTCV_DSP_REASON=""

    for fcdp_p in "$fcdp_rp"/remoteproc*; do
        [ -d "$fcdp_p" ] || continue
        fcdp_name=""
        fcdp_fw=""
        fcdp_st="unknown"
        if [ -r "$fcdp_p/name" ]; then IFS= read -r fcdp_name <"$fcdp_p/name"; fi
        if [ -r "$fcdp_p/firmware" ]; then IFS= read -r fcdp_fw <"$fcdp_p/firmware"; fi
        if [ -r "$fcdp_p/state" ]; then IFS= read -r fcdp_st <"$fcdp_p/state"; fi
        case "$fcdp_name $fcdp_fw" in
            *cdsp*)
                fcdp_found=1
                fcdp_state="$fcdp_st"
                if [ "$fcdp_st" = "running" ]; then
                    break
                fi
                ;;
        esac
    done
    if [ "$fcdp_found" -eq 0 ]; then
        FASTCV_DSP_REASON="no CDSP remoteproc under $fcdp_rp"
        return 1
    fi
    if [ "$fcdp_state" != "running" ]; then
        FASTCV_DSP_REASON="CDSP remoteproc state=$fcdp_state, expected running"
        return 1
    fi

    fcdp_node=""
    for fcdp_n in "$fcdp_dev"/fastrpc-* "$fcdp_dev"/*dsprpc*; do
        if [ -e "$fcdp_n" ]; then
            fcdp_node="$fcdp_n"
            break
        fi
    done
    if [ -z "$fcdp_node" ]; then
        FASTCV_DSP_REASON="CDSP is running but no FastRPC device node exists under $fcdp_dev"
        return 1
    fi
    log_info "[FASTCV-DSP] cdsp_state=running fastrpc_node=$fcdp_node"
    return 0
}

# fastcv_validate_fixture BINARY DATA_DIR
# Validate the sideloaded fixture. Sets FASTCV_FIXTURE_REASON and returns
# 0 (usable), 2 (nothing supplied, SKIP) or 1 (incomplete or unusable, FAIL).
# shellcheck disable=SC2034
fastcv_validate_fixture() {
    fcvf_bin="$1"
    fcvf_dir="$2"
    FASTCV_FIXTURE_REASON=""

    if [ -z "$fcvf_bin" ] && [ -z "$fcvf_dir" ]; then
        FASTCV_FIXTURE_REASON="fastcv_test is a sideloaded fixture, provide both --binary PATH and --data-dir DIR"
        return 2
    fi
    if [ -z "$fcvf_bin" ] || [ -z "$fcvf_dir" ]; then
        FASTCV_FIXTURE_REASON="FastCV fixture configuration is incomplete, binary=${fcvf_bin:-missing} data_dir=${fcvf_dir:-missing}"
        return 1
    fi
    if [ ! -f "$fcvf_bin" ] || [ ! -x "$fcvf_bin" ]; then
        FASTCV_FIXTURE_REASON="Sideloaded fastcv_test is not an executable file, binary=$fcvf_bin"
        return 1
    fi
    if [ ! -d "$fcvf_dir" ] || [ ! -r "$fcvf_dir/FastCVTestTable.csv" ]; then
        FASTCV_FIXTURE_REASON="FastCV data directory is missing or lacks readable FastCVTestTable.csv, data_dir=$fcvf_dir"
        return 1
    fi
    return 0
}

# fastcv_uptime_cs
# Print the monotonic uptime in centiseconds (10 ms resolution) from
# /proc/uptime, or nothing and return 1 when unreadable.
fastcv_uptime_cs() {
    fcuc_file="${FASTCV_UPTIME_FILE:-/proc/uptime}"
    fcuc_up=""
    [ -r "$fcuc_file" ] || return 1
    IFS=' ' read -r fcuc_up _ <"$fcuc_file" || return 1
    awk -v u="$fcuc_up" 'BEGIN { printf "%d\n", u * 100 }'
}

# fastcv_dmesg_baseline FILE
# Save the current kernel log to FILE so a later scan judges only new lines.
# Returns: 0 when the kernel log was readable, 1 otherwise (FILE removed).
fastcv_dmesg_baseline() {
    fcdb_file="$1"
    rm -f "$fcdb_file"
    fcdb_cmd=$(command -v dmesg 2>/dev/null || true)
    [ -n "$fcdb_cmd" ] || return 1
    if ! "$fcdb_cmd" >"$fcdb_file" 2>/dev/null; then
        rm -f "$fcdb_file"
        return 1
    fi
}

# fastcv_dsp_kernel_delta BASELINE DIR
# Compare the kernel log with BASELINE and keep the FastRPC lines added since
# then that carry an error word. Pre-existing boot lines never count.
# Output: DIR/dmesg_new.log (all new lines) and DIR/dmesg_errors.log.
# Returns: 0 clean, 1 new FastRPC errors in DIR/dmesg_errors.log, 2 kernel log
# unreadable.
fastcv_dsp_kernel_delta() {
    fcdk_base="$1"
    fcdk_dir="$2"
    mkdir -p "$fcdk_dir" || return 2
    fcdk_cmd=$(command -v dmesg 2>/dev/null || true)
    [ -n "$fcdk_cmd" ] || return 2
    "$fcdk_cmd" >"$fcdk_dir/dmesg_after.log" 2>"$fcdk_dir/dmesg_access.log" || return 2
    if [ -s "$fcdk_base" ]; then
        grep -vxF -f "$fcdk_base" "$fcdk_dir/dmesg_after.log" >"$fcdk_dir/dmesg_new.log" 2>/dev/null || true
    else
        cp "$fcdk_dir/dmesg_after.log" "$fcdk_dir/dmesg_new.log" || return 2
    fi
    grep -Ei 'fastrpc|adsprpc|cdsprpc' "$fcdk_dir/dmesg_new.log" 2>/dev/null |
        grep -Ei 'fail|error|timed out|crash|oops|panic|unhandled|abort|corrupt' |
        grep -Eiv 'not a crash|subsys-restart' >"$fcdk_dir/dmesg_errors.log" || true
    [ ! -s "$fcdk_dir/dmesg_errors.log" ]
}
