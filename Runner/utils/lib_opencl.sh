#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# opencl_find_library <soname-or-path>
# Print the absolute path of an image OpenCL library: an explicit readable file,
# else the ldconfig cache entry, else the usual library directories.
# Returns 1 when it is not installed.
opencl_find_library() {
    ofl_name="$1"
    case "$ofl_name" in
        */*)
            if [ -f "$ofl_name" ] && [ -r "$ofl_name" ]; then
                printf '%s\n' "$ofl_name"
                return 0
            fi
            return 1
            ;;
    esac
    ofl_path=""
    if command -v ldconfig >/dev/null 2>&1; then
        ofl_path=$(ldconfig -p 2>/dev/null | awk -v w="$ofl_name" '$1 == w { print $NF; exit }')
    fi
    if [ -z "$ofl_path" ]; then
        for ofl_dir in /usr/lib /usr/lib64 /lib /usr/lib/aarch64-linux-gnu /usr/lib/gpu /usr/lib/qcom; do
            if [ -f "$ofl_dir/$ofl_name" ]; then
                ofl_path="$ofl_dir/$ofl_name"
                break
            fi
        done
    fi
    [ -n "$ofl_path" ] && [ -r "$ofl_path" ] || return 1
    printf '%s\n' "$ofl_path"
}

# opencl_select_icd <explicit-icd>
# Choose the ICD for the OpenCL loader and print "<icd-path> <source>".
# Order: explicit argument, OCL_ICD_FILENAMES from the environment, the
# Adreno libOpenCL_adreno.so.1 of the image. Returns 1 when none is found.
opencl_select_icd() {
    osi_explicit="${1:-}"
    if [ -n "$osi_explicit" ]; then
        osi_found=$(opencl_find_library "$osi_explicit") || return 1
        printf '%s argument\n' "$osi_found"
        return 0
    fi
    if [ -n "${OCL_ICD_FILENAMES:-}" ]; then
        printf '%s environment\n' "$OCL_ICD_FILENAMES"
        return 0
    fi
    osi_found=$(opencl_find_library libOpenCL_adreno.so.1) || return 1
    printf '%s adreno-library\n' "$osi_found"
}

# opencl_kgsl_module_file
# Print the msm_kgsl module file installed for the running kernel (kgsl-dlkm,
# shipped with the Adreno OpenCL ICD on the overlay image), empty when the
# image does not ship it. OPENCL_MODULES_DIR overrides /lib/modules/<release>.
opencl_kgsl_module_file() {
    okm_dir=${OPENCL_MODULES_DIR:-/lib/modules/$(uname -r)}
    [ -d "$okm_dir" ] || return 0
    find "$okm_dir" -name 'msm_kgsl.ko*' 2>/dev/null | head -n 1
}

# opencl_prepare <loader> <explicit-icd>
# Check the prerequisites of an OpenCL run on the Adreno GPU. On success sets
# OPENCL_LOADER_PATH, OPENCL_ICD_PATH and OPENCL_ICD_SRC and returns 0. When a
# provider is absent by packaging (no kgsl-dlkm, the base image), sets
# OPENCL_SKIP_REASON and returns 1. When the image ships kgsl-dlkm, and with it
# qcom-adreno (meta-qcom-distro qcom-multimedia-proprietary-image.bb), a missing
# KGSL node, loader or Adreno ICD is a broken stack: sets OPENCL_SKIP_REASON to
# the FAIL reason and returns 2.
# shellcheck disable=SC2034
opencl_prepare() {
    OPENCL_SKIP_REASON=""
    if ! command -v python3 >/dev/null 2>&1; then
        OPENCL_SKIP_REASON="python3 is not installed, the bundled OpenCL client cannot run"
        return 1
    fi
    op_icds=""
    for op_f in /etc/OpenCL/vendors/*.icd; do
        [ -f "$op_f" ] && op_icds="$op_icds ${op_f##*/}=$(head -n 1 "$op_f" 2>/dev/null)"
    done
    op_ko=$(opencl_kgsl_module_file)
    op_miss=1
    [ -n "$op_ko" ] && op_miss=2
    if [ ! -c /dev/kgsl-3d0 ]; then
        if [ "$op_miss" -eq 2 ]; then
            log_info "[OPENCL] KGSL kernel log lines:"
            dmesg 2>/dev/null | grep -iE 'kgsl|adreno|gmu' | tail -n 20
            OPENCL_SKIP_REASON="/dev/kgsl-3d0 is absent although the image ships the kgsl module ($op_ko, from kgsl-dlkm; installed ICDs:${op_icds:- none})"
        else
            OPENCL_SKIP_REASON="/dev/kgsl-3d0 is absent and the image does not ship the kgsl module: kgsl-dlkm and the Adreno OpenCL ICD (qcom-adreno) are installed only by meta-qcom-distro qcom-multimedia-proprietary-image.bb, the overlay image (installed ICDs:${op_icds:- none})"
        fi
        return "$op_miss"
    fi
    if ! OPENCL_LOADER_PATH=$(opencl_find_library "$1"); then
        OPENCL_SKIP_REASON="OpenCL loader $1 is not installed"
        [ "$op_miss" -eq 2 ] && OPENCL_SKIP_REASON="$OPENCL_SKIP_REASON although the image ships the Adreno OpenCL stack (kgsl module $op_ko)"
        return "$op_miss"
    fi
    if ! op_sel=$(opencl_select_icd "$2"); then
        OPENCL_SKIP_REASON="Adreno OpenCL ICD libOpenCL_adreno.so.1 is not installed and no --icd or OCL_ICD_FILENAMES is set (installed ICDs:${op_icds:- none})"
        [ "$op_miss" -eq 2 ] && OPENCL_SKIP_REASON="$OPENCL_SKIP_REASON although the image ships kgsl-dlkm with qcom-adreno (kgsl module $op_ko)"
        return "$op_miss"
    fi
    OPENCL_ICD_PATH=${op_sel% *}
    OPENCL_ICD_SRC=${op_sel##* }
    return 0
}

# opencl_client_case <timeout> <log> <case> [client-options...]
# Run one client case with the selected ICD. Prints "<verdict> <detail>" for
# the CASE line of the log, or "FAIL no verdict, exit status=N" when the
# client ended without one. Returns 0.
opencl_client_case() {
    occ_timeout="$1"
    occ_log="$2"
    occ_case="$3"
    shift 3
    occ_status=0
    run_with_timeout_log "$occ_timeout" "$occ_log" \
        env "OCL_ICD_FILENAMES=$OPENCL_ICD_PATH" python3 "$TOOLS/opencl_compute_client.py" \
        --case "$occ_case" --lib "$OPENCL_LOADER_PATH" "$@" || occ_status=$?
    occ_line=$(grep "^CASE $occ_case " "$occ_log" | tail -n 1)
    if [ -z "$occ_line" ]; then
        printf 'FAIL no verdict, exit status=%s (timeout=%ss)\n' "$occ_status" "$occ_timeout"
        return 0
    fi
    printf '%s\n' "$occ_line" | cut -d' ' -f3-
}

# opencl_no_verdict_evidence <label> <log>
# Print the evidence for a client run that ended without a CASE line (a hang
# killed by the timeout, or a crash): the client log tail and the GPU driver
# lines of the whole kernel log, since a GPU that failed to initialise at boot
# (KGSL/GMU) leaves its trace there, outside the case window. Returns 0.
opencl_no_verdict_evidence() {
    log_file_with_label "$1" "$2" 40
    if [ -r /sys/class/kgsl/kgsl-3d0/gpu_model ]; then
        log_info "[OPENCL] $1: kgsl-3d0 gpu_model=$(cat /sys/class/kgsl/kgsl-3d0/gpu_model 2>/dev/null)"
    fi
    log_info "[OPENCL] $1: GPU driver lines of the kernel log (last 30):"
    dmesg 2>/dev/null | grep -iE 'kgsl|gmu|adreno|gpu' | tail -n 30
    return 0
}
