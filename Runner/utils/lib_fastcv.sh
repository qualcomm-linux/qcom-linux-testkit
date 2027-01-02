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

# fastcv_prepare_runtime_packages [SET...]
# Ensure the FastCV runtime package sets on supported host distributions.
# Inputs: package-set names, default fastcv-runtime (fastcv-utils adds the
# packaged fastcv_simple_test64). Output: no machine-readable stdout contract.
# Returns: 0 when packages are ready, 1 when required recovery fails, and 2
# when the target is an image-managed or otherwise unsupported distribution.
# Side effects: may configure Qualcomm RPM repositories on CentOS/RHEL and may
# install mapped packages through lib_pkg_provider.sh. Package-set upgrades are
# disabled for this operation and the prior policy is restored before return.
# Yocto remains unchanged.
fastcv_prepare_runtime_packages() {
    fcprp_os_id="$(pkg_detect_os_id)"
    fcprp_sets="${*:-fastcv-runtime}"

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
        log_info "[FASTCV-PACKAGES] action=image-managed os=$fcprp_os_id sets=$fcprp_sets (not checked or installed here; the image decides what is present)"
        return 2
    fi

    if ! pkg_provider_init; then
        log_error "FastCV package provider initialization failed"
        return 1
    fi

    fcprp_missing=""
    for fcprp_set in $fcprp_sets; do
        pkg_verify_package_set_installed "$fcprp_set" ||
            fcprp_missing="${fcprp_missing:+$fcprp_missing }$fcprp_set"
    done
    if [ -z "$fcprp_missing" ]; then
        log_info "[FASTCV-PACKAGES] action=already-ready os=$fcprp_os_id sets=$fcprp_sets upgrades=disabled"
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

    for fcprp_set in $fcprp_missing; do
        [ "$fcprp_rc" -eq 0 ] || break
        if ! pkg_ensure_host_distro_package_set_present "$fcprp_set"; then
            log_error "FastCV package set preparation failed, os=$fcprp_os_id set=$fcprp_set"
            fcprp_rc=1
        fi
    done

    PKG_PACKAGE_SET_UPGRADE="$fcprp_previous_set_upgrade"

    if [ "$fcprp_rc" -ne 0 ]; then
        return "$fcprp_rc"
    fi

    log_info "[FASTCV-PACKAGES] action=ready os=$fcprp_os_id sets=$fcprp_sets upgrades=disabled"
    return 0
}

# fastcv_simple_select_binary REQUESTED SOURCE
# Resolve the packaged fastcv_simple_test64 deinterleave utility. REQUESTED is
# an explicit path or command name (empty: look up fastcv_simple_test64 in
# PATH) and SOURCE names where it came from (cli, environment, or empty).
# Output: one [FASTCV-DISCOVERY] line through log_info.
# Returns: 0 when an executable regular file is selected, 1 when automatic
# discovery found nothing (the image or distro does not install it), 2 when
# the requested utility is missing, not a regular file or not executable.
# Side effects: sets FASTCV_SIMPLE_BIN, FASTCV_SIMPLE_SOURCE and
# FASTCV_SIMPLE_REASON (the actionable reason for a nonzero return).
# shellcheck disable=SC2034 # FASTCV_SIMPLE_* results are read by the suites.
fastcv_simple_select_binary() {
    fcssb_requested="$1"
    FASTCV_SIMPLE_SOURCE="${2:-}"
    FASTCV_SIMPLE_BIN=""
    FASTCV_SIMPLE_REASON=""

    if [ -n "$fcssb_requested" ]; then
        [ -n "$FASTCV_SIMPLE_SOURCE" ] || FASTCV_SIMPLE_SOURCE="cli"
        case "$fcssb_requested" in
            */*)
                FASTCV_SIMPLE_BIN="$fcssb_requested"
                ;;
            *)
                FASTCV_SIMPLE_BIN=$(command -v "$fcssb_requested" 2>/dev/null || true)
                ;;
        esac
    else
        FASTCV_SIMPLE_SOURCE="path-discovery"
        FASTCV_SIMPLE_BIN=$(command -v fastcv_simple_test64 2>/dev/null || true)
    fi

    if [ -z "$FASTCV_SIMPLE_BIN" ] || [ ! -e "$FASTCV_SIMPLE_BIN" ]; then
        log_info "[FASTCV-DISCOVERY] selected=none source=$FASTCV_SIMPLE_SOURCE path_candidate=${fcssb_requested:-fastcv_simple_test64}"
        if [ -n "$fcssb_requested" ]; then
            FASTCV_SIMPLE_REASON="Requested FastCV utility is not present, requested=$fcssb_requested source=$FASTCV_SIMPLE_SOURCE"
            return 2
        fi
        FASTCV_SIMPLE_REASON="FastCV utility fastcv_simple_test64 is not installed in PATH (Yocto ships it in the fastcv-apps package of qcom-fastcv-binaries, Debian and Ubuntu in qcom-fastcv-utils, CentOS in qcom-fastcv-binaries-utils), pass --binary PATH for a copy pushed to the target"
        return 1
    fi
    if [ ! -f "$FASTCV_SIMPLE_BIN" ]; then
        log_info "[FASTCV-DISCOVERY] selected=$FASTCV_SIMPLE_BIN source=$FASTCV_SIMPLE_SOURCE regular_file=0"
        FASTCV_SIMPLE_REASON="FastCV utility path is not a regular file, binary=$FASTCV_SIMPLE_BIN source=$FASTCV_SIMPLE_SOURCE"
        return 2
    fi
    if [ ! -x "$FASTCV_SIMPLE_BIN" ]; then
        log_info "[FASTCV-DISCOVERY] selected=$FASTCV_SIMPLE_BIN source=$FASTCV_SIMPLE_SOURCE executable=0"
        FASTCV_SIMPLE_REASON="FastCV utility exists but is not executable, binary=$FASTCV_SIMPLE_BIN source=$FASTCV_SIMPLE_SOURCE"
        return 2
    fi
    log_info "[FASTCV-DISCOVERY] selected=$FASTCV_SIMPLE_BIN source=$FASTCV_SIMPLE_SOURCE executable=1"
    return 0
}

# fastcv_simple_classify_log RC LOG
# Classify one fastcv_simple_test64 run from its exit status and output.
# The utility reports "Results match, Deinterleave Test passed" when its
# FastCV deinterleave output equals the reference, and "Results mismatch,
# Deinterleave Test failed" otherwise. A usage line naming a test data
# directory means the selected binary is the separate fastcv_test module
# runner. Output: no stdout. Returns: 0 for a passing run, 1 otherwise.
# Side effects: sets FASTCV_SIMPLE_SUCCESS_COUNT, FASTCV_SIMPLE_FAILURE_COUNT,
# FASTCV_SIMPLE_MODULE_CLI_COUNT, FASTCV_SIMPLE_OUTPUT_BYTES and
# FASTCV_SIMPLE_REASON (why the run failed, or a pass summary).
# shellcheck disable=SC2034 # FASTCV_SIMPLE_* results are read by the suites.
fastcv_simple_classify_log() {
    fcscl_rc="$1"
    fcscl_log="$2"

    FASTCV_SIMPLE_SUCCESS_COUNT=$(grep -F -c 'Results match, Deinterleave Test passed' "$fcscl_log" 2>/dev/null || true)
    FASTCV_SIMPLE_FAILURE_COUNT=$(grep -F -c 'Results mismatch, Deinterleave Test failed' "$fcscl_log" 2>/dev/null || true)
    FASTCV_SIMPLE_MODULE_CLI_COUNT=$(grep -E -c '^USAGE: .*test_data_directory' "$fcscl_log" 2>/dev/null || true)
    FASTCV_SIMPLE_OUTPUT_BYTES=$(wc -c <"$fcscl_log" 2>/dev/null | tr -d '[:space:]')
    is_unsigned_number "$FASTCV_SIMPLE_SUCCESS_COUNT" || FASTCV_SIMPLE_SUCCESS_COUNT=0
    is_unsigned_number "$FASTCV_SIMPLE_FAILURE_COUNT" || FASTCV_SIMPLE_FAILURE_COUNT=0
    is_unsigned_number "$FASTCV_SIMPLE_MODULE_CLI_COUNT" || FASTCV_SIMPLE_MODULE_CLI_COUNT=0
    is_unsigned_number "$FASTCV_SIMPLE_OUTPUT_BYTES" || FASTCV_SIMPLE_OUTPUT_BYTES=0

    if [ "$FASTCV_SIMPLE_MODULE_CLI_COUNT" -gt 0 ]; then
        FASTCV_SIMPLE_REASON="Selected executable exposes the fastcv_test module CLI instead of the packaged fastcv_simple_test64 deinterleave contract, artifact=$fcscl_log"
        return 1
    fi
    if [ "$fcscl_rc" -ne 0 ]; then
        FASTCV_SIMPLE_REASON="FastCV utility failed or exceeded its execution bound, rc=$fcscl_rc artifact=$fcscl_log"
        return 1
    fi
    if [ "$FASTCV_SIMPLE_FAILURE_COUNT" -gt 0 ]; then
        FASTCV_SIMPLE_REASON="FastCV utility reported a deinterleave data mismatch, failure_markers=$FASTCV_SIMPLE_FAILURE_COUNT artifact=$fcscl_log"
        return 1
    fi
    if [ "$FASTCV_SIMPLE_SUCCESS_COUNT" -eq 0 ]; then
        FASTCV_SIMPLE_REASON="FastCV utility exited successfully but did not report the required deinterleave success marker, artifact=$fcscl_log"
        return 1
    fi
    FASTCV_SIMPLE_REASON="deinterleave results match, success_markers=$FASTCV_SIMPLE_SUCCESS_COUNT"
    return 0
}

# fastcv_simple_run_timed TIMEOUT LOG BIN
# Run fastcv_simple_test64 once within TIMEOUT seconds, output in LOG, and
# classify it with fastcv_simple_classify_log. The deadline is polled every
# 10 ms (run_with_bounded_timeout), so the measured time is the utility's
# own run time within the 10 ms resolution of get_monotonic_ms and not a
# one-second watcher period. Callers stop a run left behind by a signal with
# bounded_timeout_cancel from their INT/TERM trap.
# Output: no stdout. Returns: 0 for a passing run, 1 otherwise.
# Side effects: sets FASTCV_SIMPLE_RC, FASTCV_SIMPLE_START_MS,
# FASTCV_SIMPLE_END_MS and FASTCV_SIMPLE_WALL_MS (monotonic, from
# get_monotonic_ms) plus the fastcv_simple_classify_log results.
# shellcheck disable=SC2034 # FASTCV_SIMPLE_* results are read by the suites.
fastcv_simple_run_timed() {
    fcsrt_poll="${BOUNDED_TIMEOUT_POLL_INTERVAL:-}"
    BOUNDED_TIMEOUT_POLL_INTERVAL=0.01
    FASTCV_SIMPLE_START_MS=$(get_monotonic_ms)
    run_with_bounded_timeout "$1" "$3" </dev/null >"$2" 2>&1
    FASTCV_SIMPLE_RC=$?
    FASTCV_SIMPLE_END_MS=$(get_monotonic_ms)
    BOUNDED_TIMEOUT_POLL_INTERVAL="$fcsrt_poll"
    FASTCV_SIMPLE_WALL_MS=$((FASTCV_SIMPLE_END_MS - FASTCV_SIMPLE_START_MS))
    fastcv_simple_classify_log "$FASTCV_SIMPLE_RC" "$2"
}

# fastcv_simple_process_count
# Print how many running processes execute fastcv_simple_test64, read from
# /proc/<pid>/cmdline so BusyBox and GNU userlands agree.
# Returns: 0.
fastcv_simple_process_count() {
    fcspc_count=0
    for fcspc_cmdline in /proc/[0-9]*/cmdline; do
        [ -r "$fcspc_cmdline" ] || continue
        fcspc_argv0=$(tr '\000' '\n' <"$fcspc_cmdline" 2>/dev/null | head -n 1)
        case "${fcspc_argv0##*/}" in
            fastcv_simple_test64)
                fcspc_count=$((fcspc_count + 1))
                ;;
        esac
    done
    printf '%s\n' "$fcspc_count"
}

# fastcv_simple_client_loop RECORDS DEADLINE_MS TIMEOUT BIN
# Run fastcv_simple_test64 back to back until the monotonic DEADLINE_MS (from
# get_monotonic_ms) has passed, each run bounded by TIMEOUT seconds, and
# append one line per run to RECORDS:
#   <run> <start_ms> <end_ms> <rc> <pass|fail> <log>
# Each run's output is kept in RECORDS.<run>.log. At least one run is made.
# Meant to run as a background job whose TERM trap calls bounded_timeout_cancel.
# Output: no stdout. Returns: 0 when every run passed, 1 otherwise.
fastcv_simple_client_loop() {
    fcsloop_records="$1"
    fcsloop_deadline="$2"
    fcsloop_failed=0
    fcsloop_run=1
    : >"$fcsloop_records" || return 1
    while :; do
        fcsloop_run_log="$fcsloop_records.$fcsloop_run.log"
        if fastcv_simple_run_timed "$3" "$fcsloop_run_log" "$4"; then
            fcsloop_verdict=pass
        else
            fcsloop_verdict=fail
            fcsloop_failed=1
        fi
        printf '%s %s %s %s %s %s\n' "$fcsloop_run" "$FASTCV_SIMPLE_START_MS" "$FASTCV_SIMPLE_END_MS" \
            "$FASTCV_SIMPLE_RC" "$fcsloop_verdict" "$fcsloop_run_log" >>"$fcsloop_records"
        [ "$FASTCV_SIMPLE_END_MS" -lt "$fcsloop_deadline" ] || break
        fcsloop_run=$((fcsloop_run + 1))
    done
    return "$fcsloop_failed"
}
