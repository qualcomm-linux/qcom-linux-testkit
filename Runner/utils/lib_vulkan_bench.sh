#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Helpers for the Vulkan_Sample_Benchmark_* suites. They drive the benchmark
# mode of the Sascha Willems Vulkan examples (base/benchmark.hpp,
# base/vulkanexamplebase.cpp): -f -b -bw <s> -br <s> -bf <file> -bt.
# The result file is "device,driverversion,duration (ms),frames,fps" followed
# by a "frame,ms" table with one row per measured frame.
#
# Requires functestlib.sh to be sourced first.

# shellcheck disable=SC2034
# Default locations searched for the sample binaries when --examples-dir is
# not given (image-provided or sideloaded).
VKB_DEFAULT_DIRS="${VKB_DEFAULT_DIRS:-/opt/vulkan-examples/bin /opt/vulkan-examples /usr/share/vulkan-examples/bin /usr/libexec/vulkan-examples /usr/bin}"
VKB_FAULT_REGEX="${VKB_FAULT_REGEX:-msm|adreno|kgsl|a6xx|a7xx|drm_sched|gpu|iommu|smmu}"

# vkb_is_uint <value>
# Returns 0 when the value is a positive decimal integer.
vkb_is_uint() {
    case "$1" in
        ''|*[!0-9]*|0*) return 1 ;;
    esac
    return 0
}

# vkb_is_number <value>
# Returns 0 for a non-negative decimal number, 1 otherwise.
vkb_is_number() {
    case "$1" in
        ''|*[!0-9.]*|*.*.*|.) return 1 ;;
    esac
    return 0
}

# vkb_find_binary <examples-dir-or-empty> <sample>
# Print the path of the executable sample, searching the given directory
# (itself and its bin/ child) or the default locations. Returns 1 when absent.
vkb_find_binary() {
    vfb_dir="$1"
    vfb_sample="$2"
    if [ -n "$vfb_dir" ]; then
        vfb_dirs="$vfb_dir $vfb_dir/bin"
    else
        vfb_dirs="$VKB_DEFAULT_DIRS"
    fi
    for vfb_d in $vfb_dirs; do
        if [ -f "$vfb_d/$vfb_sample" ] && [ -x "$vfb_d/$vfb_sample" ]; then
            printf '%s\n' "$vfb_d/$vfb_sample"
            return 0
        fi
    done
    return 1
}

# vkb_hw_preflight
# Detect a hardware Vulkan device with vulkaninfo --summary. Sets VKB_DEVICE
# to the device name. Returns 0 for a hardware device, 1 when vulkaninfo is
# missing or lists no device, 2 when only CPU (llvmpipe/lavapipe) devices
# exist. VKB_PREFLIGHT_REASON carries the reason.
vkb_hw_preflight() {
    VKB_DEVICE=""
    VKB_PREFLIGHT_REASON=""
    if ! command -v vulkaninfo >/dev/null 2>&1; then
        VKB_PREFLIGHT_REASON="vulkaninfo is not installed, cannot prove a hardware Vulkan device"
        return 1
    fi
    vpf_out="$(vulkaninfo --summary 2>&1)" || true
    vpf_types="$(printf '%s\n' "$vpf_out" | sed -n 's/^[[:space:]]*deviceType[[:space:]]*=[[:space:]]*//p')"
    if [ -z "$vpf_types" ]; then
        VKB_PREFLIGHT_REASON="vulkaninfo --summary listed no Vulkan physical device"
        return 1
    fi
    if ! printf '%s\n' "$vpf_types" | grep -qv 'PHYSICAL_DEVICE_TYPE_CPU'; then
        VKB_PREFLIGHT_REASON="only CPU Vulkan devices found ($(printf '%s' "$vpf_types" | tr '\n' ' '))"
        return 2
    fi
    VKB_DEVICE="$(printf '%s\n' "$vpf_out" | sed -n 's/^[[:space:]]*deviceName[[:space:]]*=[[:space:]]*//p' | grep -vi 'llvmpipe\|lavapipe' | head -n 1)"
    return 0
}

# vkb_parse_result <file>
# Print "frames duration_ms fps rows mean_ms p50_ms p99_ms max_ms sum_ms" from
# a benchmark result file. p50/p99 use nearest rank. Returns 1 when the file
# has no summary line.
vkb_parse_result() {
    [ -r "$1" ] || return 1
    vpr_head="$(sed -n '2p' "$1" | tr -d '\r' | awk -F, 'NF >= 5 { print $(NF-1), $(NF-2), $NF }')"
    [ -n "$vpr_head" ] || return 1
    vpr_tab="$(sed -n '/^frame,ms/,$p' "$1" | tail -n +2 | tr -d '\r' | awk -F, '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9.]+$/ { print $2 }' | sort -n | awk '
        { t[++n] = $1; s += $1 }
        END {
            if (n == 0) { print "0 0 0 0 0 0"; exit }
            r = int(0.50 * n); if (r < 0.50 * n) r++; if (r < 1) r = 1
            p50 = t[r]
            r = int(0.99 * n); if (r < 0.99 * n) r++; if (r < 1) r = 1
            printf "%d %.4f %.4f %.4f %.4f %.4f\n", n, s / n, p50, t[r], t[n], s
        }')"
    # shellcheck disable=SC2086
    set -- $vpr_head
    vpr_frames="$1"; vpr_dur="$2"; vpr_fps="$3"
    case "$vpr_frames" in ''|*[!0-9]*|0) return 1 ;; esac
    printf '%s %s %s %s\n' "$vpr_frames" "$vpr_dur" "$vpr_fps" "$vpr_tab"
}

# vkb_check_result <runtime-s> <frames> <duration-ms> <fps> <rows> <mean-ms> <max-ms> <sum-ms>
# Verify the numbers hang together: the measured window covers the requested
# runtime (the loop in Benchmark::run ends after the first frame that crosses
# it, so at most one frame over), frames == fps x duration, one frame-time row
# per frame and the frame times sum to the duration. Prints the failure
# reason on stdout and returns 1, else returns 0.
vkb_check_result() {
    awk -v rt="$1" -v fr="$2" -v dur="$3" -v fps="$4" -v rows="$5" \
        -v mean="$6" -v mx="$7" -v sum="$8" '
        BEGIN {
            want = rt * 1000
            if (fr <= 0) { print "frame count is 0"; exit 1 }
            if (dur + 0.001 < want) {
                printf "measured duration %.1f ms is shorter than requested %.1f ms\n", dur, want; exit 1
            }
            if (dur > want + mx + 1) {
                printf "measured duration %.1f ms exceeds requested %.1f ms by more than one frame (%.1f ms)\n", dur, want, mx; exit 1
            }
            exp_fr = fps * dur / 1000
            if (exp_fr < fr * 0.99 || exp_fr > fr * 1.01) {
                printf "frames %d does not match fps x duration = %.1f\n", fr, exp_fr; exit 1
            }
            if (rows != fr) { printf "frame-time rows %d differ from frame count %d\n", rows, fr; exit 1 }
            if (sum < dur * 0.99 || sum > dur * 1.01) {
                printf "frame times sum %.1f ms differs from duration %.1f ms\n", sum, dur; exit 1
            }
            if (mean <= 0) { print "mean frame time is not positive"; exit 1 }
            exit 0
        }'
}

# vkb_valid_samples <comma-list>
# Returns 0 when every name is a plain example name (no path components).
vkb_valid_samples() {
    case "$1" in
        ''|*[!A-Za-z0-9_,]*|,*|*,,*|*,) return 1 ;;
    esac
    return 0
}

# vkb_display_ready
# Ensure a connected display and a Wayland compositor socket. Returns 0 when
# ready, 1 for no connected connector, 2 when no Wayland socket is available.
vkb_display_ready() {
    if ! display_any_attached; then
        VKB_DISPLAY_REASON="no connected DRM connector under /sys/class/drm"
        return 1
    fi
    if ! weston_pick_env_or_start "vkb"; then
        VKB_DISPLAY_REASON="no Wayland compositor socket could be found or started"
        return 2
    fi
    VKB_DISPLAY_REASON=""
    return 0
}

# vkb_run_sample <binary> <warmup-s> <runtime-s> <result-file> <log-file> <timeout-s>
# Run one sample fullscreen in benchmark mode from its own directory (assets
# and shaders are resolved relative to it). Returns the sample's exit status,
# 124 style timeouts and 125 are reported as 124.
vkb_run_sample() {
    vrs_bin="$1"
    rm -f "$4"
    (
        cd "$(dirname "$vrs_bin")" || exit 127
        run_with_timeout "$6" "$vrs_bin" -f -b -bw "$2" -br "$3" -bf "$4" -bt
    ) >"$5" 2>&1
    vrs_rc=$?
    if [ "$vrs_rc" -eq 125 ]; then
        vrs_rc=124
    fi
    return "$vrs_rc"
}

# vkb_measure <binary> <sample> <warmup> <runtime> <timeout> <workdir> <tag>
# One benchmark run with full validation. Sets VKB_STATS (the vkb_parse_result
# line), VKB_REASON and VKB_FAULTS_FILE. Returns 0 valid, 1 FAIL, 2 SKIP
# (asset or shader files not provided). The sample log and a kernel log
# window are kept under <workdir>.
vkb_measure() {
    vm_bin="$1"; vm_sample="$2"; vm_warm="$3"; vm_rt="$4"; vm_to="$5"
    vm_dir="$6"; vm_tag="$7"
    VKB_STATS=""
    VKB_REASON=""
    vm_res="$vm_dir/$vm_tag.csv"
    vm_log="$vm_dir/$vm_tag.log"
    vm_klog="$vm_dir/$vm_tag.dmesg"
    VKB_FAULTS_FILE="$vm_dir/$vm_tag.faults"
    vm_mark="$(kernel_log_mark 2>/dev/null || true)"

    log_info "$vm_tag: $vm_bin -f -b -bw $vm_warm -br $vm_rt -bf $vm_res -bt"
    vkb_run_sample "$vm_bin" "$vm_warm" "$vm_rt" "$vm_res" "$vm_log" "$vm_to"
    vm_rc=$?
    log_file_with_label "$vm_tag sample output" "$vm_log" 40

    if [ -n "$vm_mark" ] && kernel_log_since "$vm_mark" "$vm_klog" 2>/dev/null; then
        kernel_log_filter_faults "$vm_klog" "$VKB_FAULT_REGEX" >"$VKB_FAULTS_FILE" 2>/dev/null || true
    else
        : >"$VKB_FAULTS_FILE"
        log_warn "$vm_tag: kernel log window unavailable, fault scan not performed"
    fi

    if grep -qiE 'DEVICE_LOST|device lost' "$vm_log" 2>/dev/null; then
        VKB_REASON="Vulkan device lost reported by $vm_sample (see sample output above)"
        return 1
    fi
    if [ -s "$VKB_FAULTS_FILE" ]; then
        log_file_with_label "$vm_tag kernel faults" "$VKB_FAULTS_FILE" 40
        VKB_REASON="kernel GPU/driver fault during $vm_sample"
        return 1
    fi
    if [ "$vm_rc" -ne 0 ]; then
        if grep -qiE 'could not (open|load|find|locate).*(shader|asset|texture|model|file)|(shader|asset|texture|model).*(not found|could not|missing)|(shader|asset|texture|model|\.spv|\.ktx|\.gltf).*No such file|No such file.*(shader|asset|texture|model|\.spv|\.ktx|\.gltf)' "$vm_log" 2>/dev/null; then
            VKB_REASON="$vm_sample assets or shaders are not provided next to the binary (exit $vm_rc)"
            return 2
        fi
        if [ "$vm_rc" -eq 124 ]; then
            VKB_REASON="$vm_sample timed out after ${vm_to}s (warmup ${vm_warm}s + runtime ${vm_rt}s)"
        else
            VKB_REASON="$vm_sample exited with status $vm_rc"
        fi
        return 1
    fi
    if [ ! -s "$vm_res" ]; then
        VKB_REASON="$vm_sample exited 0 but wrote no result file $vm_res"
        return 1
    fi
    log_file_with_label "$vm_tag result head" "$vm_res" 6
    if ! VKB_STATS="$(vkb_parse_result "$vm_res")"; then
        VKB_REASON="$vm_sample result file has no valid summary line (short or malformed)"
        return 1
    fi
    # shellcheck disable=SC2086
    set -- $VKB_STATS
    if ! vm_why="$(vkb_check_result "$vm_rt" "$1" "$2" "$3" "$4" "$5" "$8" "$9")"; then
        VKB_REASON="$vm_sample result inconsistent: $vm_why (frames=$1 duration_ms=$2 fps=$3 rows=$4)"
        return 1
    fi
    return 0
}

# vkb_cv <file-of-values>
# Print the coefficient of variation in percent (population stddev / mean).
vkb_cv() {
    awk '
        /^[0-9]+(\.[0-9]+)?$/ { v[++n] = $1; s += $1 }
        END {
            if (n < 2 || s <= 0) exit 1
            m = s / n
            for (i = 1; i <= n; i++) q += (v[i] - m) ^ 2
            printf "%.2f\n", sqrt(q / n) * 100 / m
        }' "$1"
}

# vkb_prepare <examples-dir> <sample-list> <outvar-prefix-unused>
# Common prerequisites: sample binaries, hardware Vulkan device, display.
# Finishes the test with SKIP and an exact reason when a provider is absent.
# Sets VKB_BINS to "sample=path" entries, one per line.
vkb_prepare() {
    vp_dir="$1"
    vp_list="$2"
    VKB_BINS=""
    for vp_s in $(printf '%s' "$vp_list" | tr ',' ' '); do
        if vp_b="$(vkb_find_binary "$vp_dir" "$vp_s")"; then
            VKB_BINS="$VKB_BINS$vp_s=$vp_b
"
            log_info "sample $vp_s -> $vp_b"
        else
            test_result_finish SKIP "Vulkan example '$vp_s' not provided (searched ${vp_dir:-$VKB_DEFAULT_DIRS}); pass --examples-dir"
        fi
    done
    vkb_hw_preflight
    case $? in
        0) log_info "hardware Vulkan device: ${VKB_DEVICE:-unknown}" ;;
        *) test_result_finish SKIP "$VKB_PREFLIGHT_REASON" ;;
    esac
    vkb_display_ready
    case $? in
        0) ;;
        *) test_result_finish SKIP "$VKB_DISPLAY_REASON" ;;
    esac
}

# Resource-health probes for the stability suite.
vkb_memavail() { awk '/^MemAvailable:/ { print $2 }' /proc/meminfo; }
vkb_nprocs() { find /proc -maxdepth 1 -name '[0-9]*' 2>/dev/null | wc -l; }
vkb_gpu_bound() {
    # a bound GPU driver exposes a DRM render node and vulkaninfo lists a hardware device
    ls /dev/dri/renderD* >/dev/null 2>&1 && vkb_hw_preflight
}
