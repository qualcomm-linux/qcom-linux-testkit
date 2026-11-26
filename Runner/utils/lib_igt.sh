#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Reusable IGT GPU tools operations for the msm_* runners.
# Requires functestlib.sh, lib_display.sh for DRM node mapping,
# lib_pkg_provider.sh for command lookup, and lib_module_reload.sh for GPU
# boot-mode detection.
# Function variables use per-function prefixes, POSIX sh has no local.

# Kernel error lines from the msm DRM device, its GPU and DRM core.
IGT_KLOG_MODULES='msm_dpu|msm_drm|msm_gpu|adreno[^:]*|\[drm'
# IGT writes its own "[IGT] <test>: starting/finished subtest" markers to the kernel log.
IGT_KLOG_EXCLUDE='dummy regulator|supply [^ ]+ not found|using dummy regulator|\[IGT\] '
# Fault attribution: the msm module token, the msm DRM source path, and
# GPU/DRM symbols. A bare "msm" would also match other Qualcomm drivers.
IGT_KLOG_FAULT_MODULES='\[msm\]|drivers/gpu/drm/msm/|adreno|a[2-8]xx_|msm_(gpu|gem|ioctl|ringbuffer|fence|iommu|mmu|job|submitqueue|devfreq|drv)|drm_sched_'
IGT_KLOG_FAULT_HEADERS='BUG:|WARNING:|Oops|Internal error:|Kernel panic|kernel BUG at|Unable to handle|Unhandled fault|invalid opcode:'

# igt_gpu_owner
# Print the GPU owner selected at boot: kgsl, msm or unknown.
igt_gpu_owner() {
    igo_mode="unknown"
    if command -v mrv_qcom_gpu_boot_mode >/dev/null 2>&1; then
        igo_mode="$(mrv_qcom_gpu_boot_mode 2>/dev/null || true)"
        [ -n "$igo_mode" ] || igo_mode="unknown"
    fi
    if [ -e /dev/kgsl-3d0 ]; then
        igo_mode="kgsl"
    fi
    printf '%s\n' "$igo_mode"
}

# igt_resolve_binary <test-name> [invocation-dir]
# Print the installed IGT binary for test-name: PATH first (pkg_have_command,
# command -v), then the upstream per-driver directory
# /usr/libexec/igt-gpu-tools/msm, then the flat /usr/libexec/igt-gpu-tools
# layout. A relative PATH result such as bin/msm_bo, or a bare name found through
# an empty PATH component, is resolved against invocation-dir (default: the
# current directory). Nothing is installed.
# Returns: 0 with an absolute path, 1 when no executable binary was found.
igt_resolve_binary() {
    irbn_base="${2:-$(pwd -P)}"
    irbn_path=""
    if command -v pkg_have_command >/dev/null 2>&1; then
        pkg_have_command "$1" && irbn_path="$(command -v "$1")"
    elif command -v "$1" >/dev/null 2>&1; then
        irbn_path="$(command -v "$1")"
    fi
    case "$irbn_path" in
        '')
            ;;
        /*)
            ;;
        */*)
            irbn_path="$irbn_base/${irbn_path#./}"
            ;;
        *)
            # A bare name is either a file found through an empty PATH
            # component (the current directory, which is invocation-dir) or a
            # builtin, function or alias. Only the former is accepted.
            case ":$PATH:" in
                *::*)
                    irbn_path="$irbn_base/$irbn_path"
                    ;;
                *)
                    irbn_path=""
                    ;;
            esac
            ;;
    esac
    if [ -n "$irbn_path" ] && [ -f "$irbn_path" ] && [ -x "$irbn_path" ]; then
        printf '%s\n' "$irbn_path"
        return 0
    fi
    for irbn_path in "/usr/libexec/igt-gpu-tools/msm/$1" "/usr/libexec/igt-gpu-tools/$1"; do
        if [ -f "$irbn_path" ] && [ -x "$irbn_path" ]; then
            printf '%s\n' "$irbn_path"
            return 0
        fi
    done
    return 1
}
# igt_select_msm_device
# Print the msm render node IGT must use. IGT_DEVICE is honoured when it is a
# drm:/dev/dri/<node> filter, otherwise the first msm render node is used.
# The msm module, its bound sub-drivers (msm_dpu, msm_mdp, ...) and the adreno
# GPU driver all identify an msm device.
# The runner passes the node to IGT with --device, which overrides .igtrc.
# Returns: 0 with the node, 1 when no msm node exists, 2 for an unsupported
# or non-msm IGT_DEVICE filter.
igt_select_msm_device() {
    if [ -n "${IGT_DEVICE:-}" ]; then
        case "$IGT_DEVICE" in
            drm:/dev/dri/card[0-9]*|drm:/dev/dri/renderD[0-9]*)
                ;;
            *)
                return 2
                ;;
        esac
        isd_node="$(display_drm_sibling_node "${IGT_DEVICE#drm:}" renderD)" || return 2
        display_drm_driver_matches "$isd_node" msm adreno || return 2
        printf '%s\n' "$isd_node"
        return 0
    fi
    display_drm_first_render_node msm adreno
}

# igt_opened_devices_match <log-file> <render-node>
# Check every "Opened device:" line in the IGT log against the selected device.
# Returns: 0 when all match, 1 on a mismatch, 2 when the log reports no device.
igt_opened_devices_match() {
    iodm_nodes="$(sed -n 's/^Opened device: //p' "$1" 2>/dev/null)"
    [ -n "$iodm_nodes" ] || return 2
    iodm_rc=0
    # A here-document keeps the loop in this shell so iodm_rc survives it.
    while IFS= read -r iodm_node; do
        [ -n "$iodm_node" ] || continue
        iodm_render="$(display_drm_sibling_node "$iodm_node" renderD 2>/dev/null || true)"
        if [ "$iodm_render" != "$2" ]; then
            log_fail "IGT opened $iodm_node, expected the device of $2"
            iodm_rc=1
        fi
    done <<EOF
$iodm_nodes
EOF
    return "$iodm_rc"
}

# igt_run_binary <timeout> <log-file> <binary> [args...]
# Run an IGT binary under the shared managed timeout with output in log-file.
# Only the IGT process is redirected, so caller traps keep the runner stdout.
# Set MANAGED_TIMEOUT_USE_SESSION=1 in the caller to own the whole process group.
# Returns the IGT exit status, or 124 when the deadline expired.
igt_run_binary() {
    irb_timeout="$1"
    irb_log="$2"
    shift 2
    irb_dir="${irb_log%/*}"
    irb_label="${1##*/}"
    : >"$irb_log" || return 1
    # shellcheck disable=SC2016 # Expanded by the IGT launcher shell.
    run_with_managed_timeout "$irb_timeout" "$irb_dir" "$irb_label" \
        sh -c 'irb_out="$1"; shift; exec "$@" >>"$irb_out" 2>&1' sh "$irb_log" "$@"
}

# igt_count_subtests <log-file> <status-regex>
# Print the number of "Subtest <name>: <status>" lines in the IGT log.
igt_count_subtests() {
    ics_count=$(grep -Ec "^Subtest [^:]+: ($2)" "$1" 2>/dev/null)
    case "$ics_count" in
        ''|*[!0-9]*)
            ics_count=0
            ;;
    esac
    printf '%s\n' "$ics_count"
}

# igt_list_subtests <log-file> <status-regex>
# Print the "Subtest <name>: <status>" lines matching status-regex.
igt_list_subtests() {
    grep -E "^Subtest [^:]+: ($2)" "$1" 2>/dev/null || true
}

# igt_log_version <log-file>
# Print the IGT version reported in the log, or unknown.
igt_log_version() {
    ilv_version="$(sed -n 's/^IGT-Version: //p' "$1" 2>/dev/null | head -n 1)"
    printf '%s\n' "${ilv_version:-unknown}"
}

# igt_kernel_log_capture <dir>
# Capture the kernel log and msm/adreno/drm error lines into dir.
# Sets IGT_KLOG_STATUS (available or unavailable) and IGT_KLOG_ACCESS_LOG.
# Returns: 0 when the capture is usable, 1 when the kernel log was unavailable.
igt_kernel_log_capture() {
    # The scan runs in a subshell so a signal trap never inherits its redirection.
    IGT_KLOG_STATUS="$(
        scan_dmesg_errors "$1" "$IGT_KLOG_MODULES" "$IGT_KLOG_EXCLUDE" >/dev/null 2>&1
        printf '%s' "${DMESG_ACCESS_STATUS:-unknown}"
    )"
    [ -n "$IGT_KLOG_STATUS" ] || IGT_KLOG_STATUS="unknown"
    # shellcheck disable=SC2034 # Read by the runners for the evidence-unavailable warning.
    IGT_KLOG_ACCESS_LOG="$1/dmesg_access.log"
    [ "$IGT_KLOG_STATUS" = "available" ]
}

# igt_new_lines <baseline> <current> <out>
# Write lines of current that are absent from baseline to out.
# Returns: 0 on success, 1 when the comparison itself failed.
igt_new_lines() {
    if [ ! -s "$1" ]; then
        cp "$2" "$3" 2>/dev/null
        return
    fi
    grep -vxF -f "$1" "$2" >"$3" 2>/dev/null
    [ "$?" -le 1 ]
}

# igt_kernel_log_compare <pre-dir> <post-dir> <out-dir>
# Write error lines and attributed GPU fault blocks that are new in the post
# capture to out-dir/dmesg_errors.log and out-dir/dmesg_faults.log.
# Sets IGT_KLOG_NEW_ERRORS and IGT_KLOG_NEW_FAULTS (fault block headers).
# Returns: 0 on success, 1 when a scan or comparison failed, so the result
# must be treated as unavailable evidence rather than a clean log.
igt_kernel_log_compare() {
    iklc_pre="$1"
    iklc_post="$2"
    iklc_out="$3"
    iklc_rc=0
    IGT_KLOG_NEW_ERRORS=0
    IGT_KLOG_NEW_FAULTS=0

    igt_new_lines "$iklc_pre/dmesg_errors.log" "$iklc_post/dmesg_errors.log" \
        "$iklc_out/dmesg_errors.log" || iklc_rc=1

    for iklc_dir in "$iklc_pre" "$iklc_post"; do
        if ! kernel_log_filter_faults "$iklc_dir/dmesg_snapshot.log" "$IGT_KLOG_FAULT_MODULES" \
            >"$iklc_dir/dmesg_faults.log" 2>/dev/null; then
            iklc_rc=1
        fi
    done
    igt_new_lines "$iklc_pre/dmesg_faults.log" "$iklc_post/dmesg_faults.log" \
        "$iklc_out/dmesg_faults.log" || iklc_rc=1

    if [ -f "$iklc_out/dmesg_errors.log" ]; then
        IGT_KLOG_NEW_ERRORS=$(wc -l <"$iklc_out/dmesg_errors.log" | tr -d '[:space:]')
    fi
    if [ -f "$iklc_out/dmesg_faults.log" ]; then
        IGT_KLOG_NEW_FAULTS=$(grep -cE -- "$IGT_KLOG_FAULT_HEADERS" "$iklc_out/dmesg_faults.log")
    fi
    case "$IGT_KLOG_NEW_ERRORS" in ''|*[!0-9]*) IGT_KLOG_NEW_ERRORS=0 ;; esac
    case "$IGT_KLOG_NEW_FAULTS" in ''|*[!0-9]*) IGT_KLOG_NEW_FAULTS=0 ;; esac
    return "$iklc_rc"
}

# igt_display_safe
# Copy stdin to stdout for console replay with LAVA protocol tokens
# neutralised, so replayed text cannot add or duplicate testcase results.
igt_display_safe() {
    sed 's/LAVA_SIGNAL/LAVA-SIGNAL/g'
}

# igt_replay_file <label> <file> <max-lines>
# Replay a retained file on stdout through log_file_with_label, from a
# display-safe copy next to it. The raw file is unchanged. max-lines 0 replays
# every line, otherwise the omitted count and the copy's path are reported.
igt_replay_file() {
    [ -r "$2" ] || return 0
    irpf_copy="$2.display"
    igt_display_safe <"$2" >"$irpf_copy" 2>/dev/null || return 0
    log_file_with_label "$1" "$irpf_copy" "$3"
}

# igt_skip_reasons <log-file>
# Print one line per skipped subtest with the requirement and errno lines IGT
# logged for it, plus requirements reported outside any subtest.
igt_skip_reasons() {
    awk '
        /^Starting (dynamic )?subtest: / {
            current = $0
            sub(/^Starting (dynamic )?subtest: /, "", current)
            reasons = ""
            next
        }
        /^(Test requirement|Last errno)/ {
            if (current == "") {
                top = top (top == "" ? "" : " | ") $0
            } else {
                reasons = reasons (reasons == "" ? "" : " | ") $0
            }
            next
        }
        /^(Dynamic s|S)ubtest [^:]+: SKIP/ {
            name = $0
            sub(/^(Dynamic s|S)ubtest /, "", name)
            sub(/: SKIP.*/, "", name)
            print name ": " (reasons == "" ? "no requirement reported" : reasons)
            current = ""
            reasons = ""
            next
        }
        /^(Dynamic s|S)ubtest [^:]+: / {
            current = ""
            reasons = ""
        }
        END {
            if (top != "") {
                print "test: " top
            }
        }
    ' "$1" 2>/dev/null
}

# igt_state_owner_record <state-file>
# Append the calling process to state-file as one complete owner=<pid> line.
# Used through MANAGED_TIMEOUT_PRE_EXEC_HOOK, the caller is the IGT session
# leader or the timeout watcher just before it starts. Both can run at the
# same time, so the whole line is written by a single small append.
igt_state_owner_record() {
    # The child sh reports this process as its parent PID.
    # shellcheck disable=SC2016 # Expanded by the child shell.
    sh -c 'printf "owner=%s\n" "$PPID"' >>"$1" 2>/dev/null
}

# igt_state_owner_check <state-file>
# Classify the ownership evidence in a retained state file.
# Returns: 0 when the state is from an earlier boot or every recorded owner
# has stopped, 1 when a recorded owner still runs in this boot, 2 when the
# boot or owner evidence is missing or malformed, so the state must be kept.
igt_state_owner_check() {
    [ -r "$1" ] || return 2
    isoc_boot=""
    isoc_owners=""
    while IFS= read -r isoc_line || [ -n "$isoc_line" ]; do
        case "$isoc_line" in
            node=?*|path=?*|value=?*)
                ;;
            boot=?*)
                [ -z "$isoc_boot" ] || return 2
                isoc_boot="${isoc_line#boot=}"
                ;;
            owner=*)
                isoc_pid="${isoc_line#owner=}"
                case "$isoc_pid" in
                    ''|*[!0-9]*)
                        return 2
                        ;;
                esac
                isoc_owners="$isoc_owners $isoc_pid"
                ;;
            *)
                return 2
                ;;
        esac
    done <"$1"
    isoc_now="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"
    [ -n "$isoc_boot" ] && [ -n "$isoc_now" ] || return 2
    [ "$isoc_boot" = "$isoc_now" ] || return 0
    [ -n "$isoc_owners" ] || return 2
    for isoc_pid in $isoc_owners; do
        if bounded_timeout_pid_running "$isoc_pid" 1 || bounded_timeout_pid_running "$isoc_pid"; then
            return 1
        fi
    done
    return 0
}
# igt_log_fault_headers <faults-file>
# Log the header line of every classified fault block, so each block that
# contributes to FAIL is visible on stdout even when its detail is not printed.
igt_log_fault_headers() {
    grep -E -- "$IGT_KLOG_FAULT_HEADERS" "$1" 2>/dev/null | igt_display_safe | while IFS= read -r ilfh_line; do
        log_fail "[fault] $ilfh_line"
    done
}