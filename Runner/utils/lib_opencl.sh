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

# opencl_prepare <loader> <explicit-icd>
# Check the prerequisites of an OpenCL run on the Adreno GPU. On success sets
# OPENCL_LOADER_PATH, OPENCL_ICD_PATH and OPENCL_ICD_SRC and returns 0. When a
# provider is absent, sets OPENCL_SKIP_REASON and returns 1.
# shellcheck disable=SC2034
opencl_prepare() {
    OPENCL_SKIP_REASON=""
    if ! command -v python3 >/dev/null 2>&1; then
        OPENCL_SKIP_REASON="python3 is not installed, the bundled OpenCL client cannot run"
        return 1
    fi
    if [ ! -c /dev/kgsl-3d0 ]; then
        OPENCL_SKIP_REASON="/dev/kgsl-3d0 is absent, the Adreno KGSL driver is not serving this image"
        return 1
    fi
    if ! OPENCL_LOADER_PATH=$(opencl_find_library "$1"); then
        OPENCL_SKIP_REASON="OpenCL loader $1 is not installed"
        return 1
    fi
    if ! op_sel=$(opencl_select_icd "$2"); then
        OPENCL_SKIP_REASON="Adreno OpenCL ICD libOpenCL_adreno.so.1 is not installed and no --icd or OCL_ICD_FILENAMES is set"
        return 1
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
