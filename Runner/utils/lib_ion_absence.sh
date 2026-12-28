#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Helpers that prove the legacy ION interface is gone: no libion userspace
# library, no /dev/ion node, no CONFIG_ION, no process mapping libion.
# ION_ROOT (default empty) prefixes every filesystem path so the helpers can
# be exercised against a fixture tree; ION_PROC, ION_DEV and ION_LDCONFIG
# override /proc, /dev and the ldconfig command the same way.

ION_LIB_DIRS="/lib /lib64 /usr/lib /usr/lib64 /usr/local/lib /usr/lib/aarch64-linux-gnu /lib/aarch64-linux-gnu /opt/qcom"

# ion_lib_name_match <path>: success when the basename is a libion library.
ion_lib_name_match() {
    case "${1##*/}" in
        libion|libion.*|libion-*|libion_*) return 0 ;;
    esac
    return 1
}

# ion_ldcache_available: success when ldconfig -p answers with a cache.
ion_ldcache_available() {
    ila_cmd="${ION_LDCONFIG:-ldconfig}"
    command -v "$ila_cmd" >/dev/null 2>&1 || return 1
    ila_out="$("$ila_cmd" -p 2>/dev/null)" || return 1
    [ -n "$ila_out" ]
}

# ion_ldcache_scan: print ldconfig -p entries naming libion.
ion_ldcache_scan() {
    ion_ldcache_available || return 0
    "${ION_LDCONFIG:-ldconfig}" -p 2>/dev/null | while IFS= read -r ils_line; do
        ils_name="${ils_line%% (*}"
        ils_name="${ils_name#"${ils_name%%[![:space:]]*}"}"
        if ion_lib_name_match "$ils_name"; then
            printf 'ldcache: %s\n' "$ils_line"
        fi
    done
}

# ion_libdir_count: print the number of readable standard library dirs.
ion_libdir_count() {
    ilc_n=0
    for ilc_d in $ION_LIB_DIRS; do
        if [ -d "${ION_ROOT:-}$ilc_d" ] && [ -r "${ION_ROOT:-}$ilc_d" ]; then
            ilc_n=$((ilc_n + 1))
        fi
    done
    printf '%s\n' "$ilc_n"
}

# ion_libdir_scan: print libion files found in the standard library dirs.
ion_libdir_scan() {
    for ild_d in $ION_LIB_DIRS; do
        ild_p="${ION_ROOT:-}$ild_d"
        if [ -d "$ild_p" ] && [ -r "$ild_p" ]; then
            find "$ild_p" \( -name 'libion' -o -name 'libion.*' -o -name 'libion-*' -o -name 'libion_*' \) 2>/dev/null |
                while IFS= read -r ild_f; do
                    printf 'file: %s\n' "$ild_f"
                done
        fi
    done
}

# ion_rootfs_scan: print libion files anywhere on the root file system
# (pseudo file systems pruned, -xdev: other mounts skipped, library dirs are scanned separately), bounded by ION_FIND_TIMEOUT seconds.
ion_rootfs_scan() {
    irs_root="${ION_ROOT:-}/"
    irs_prefix=""
    irs_tmp="$(mktemp 2>/dev/null)" || irs_tmp=""
    if [ -z "$irs_tmp" ]; then
        printf 'incomplete: root find not run, no temporary file\n'
        return 0
    fi
    if command -v timeout >/dev/null 2>&1; then
        irs_prefix="timeout ${ION_FIND_TIMEOUT:-120}"
    fi
    # shellcheck disable=SC2086
    $irs_prefix find "$irs_root" -xdev \
        \( -path "${ION_ROOT:-}/proc" -o -path "${ION_ROOT:-}/sys" -o -path "${ION_ROOT:-}/dev" -o -path "${ION_ROOT:-}/run" \) -prune -o \
        \( -name 'libion' -o -name 'libion.*' -o -name 'libion-*' -o -name 'libion_*' \) -print >"$irs_tmp" 2>/dev/null
    irs_rc=$?
    while IFS= read -r irs_f; do
        printf 'file: %s\n' "$irs_f"
    done <"$irs_tmp"
    rm -f "$irs_tmp"
    # 124 timeout expired, 137 killed, 143 terminated: part of the tree was
    # never searched, so the scan must not count as clean. Other non-zero
    # codes (unreadable directories) still searched everything readable.
    case "$irs_rc" in
        124|137|143) printf 'incomplete: root find stopped with status %s (limit %ss), file system only partly searched\n' "$irs_rc" "${ION_FIND_TIMEOUT:-120}" ;;
    esac
}

# ion_dev_scan: print an ion device node when present.
ion_dev_scan() {
    ids_dev="${ION_DEV:-${ION_ROOT:-}/dev}"
    if [ -e "$ids_dev/ion" ] || [ -L "$ids_dev/ion" ]; then
        printf 'node: %s/ion\n' "$ids_dev"
    fi
}

# ion_config_text: print the decompressed kernel config, fail when unreadable.
ion_config_text() {
    ict_gz="${ION_PROC:-${ION_ROOT:-}/proc}/config.gz"
    [ -r "$ict_gz" ] || return 1
    if command -v zcat >/dev/null 2>&1; then
        ict_txt="$(zcat "$ict_gz" 2>/dev/null)" || return 1
    elif command -v gzip >/dev/null 2>&1; then
        ict_txt="$(gzip -dc "$ict_gz" 2>/dev/null)" || return 1
    else
        return 1
    fi
    [ -n "$ict_txt" ] || return 1
    printf '%s\n' "$ict_txt"
}

# ion_config_scan: print CONFIG_ION* lines set to y or m (nothing when the
# config is unreadable; use ion_config_text to tell the two apart).
ion_config_scan() {
    ion_config_text 2>/dev/null | grep -E '^CONFIG_ION(_[A-Z0-9_]+)?=[ym]' | sed 's/^/config: /'
}

# ion_maps_readable: print the number of readable process maps files.
ion_maps_readable() {
    imr_proc="${ION_PROC:-${ION_ROOT:-}/proc}"
    imr_n=0
    for imr_m in "$imr_proc"/[0-9]*/maps; do
        [ -r "$imr_m" ] || continue
        imr_n=$((imr_n + 1))
    done
    printf '%s\n' "$imr_n"
}

# ion_maps_scan: print processes that map libion. Skips unreadable maps.
ion_maps_scan() {
    ims_proc="${ION_PROC:-${ION_ROOT:-}/proc}"
    for ims_m in "$ims_proc"/[0-9]*/maps; do
        [ -r "$ims_m" ] || continue
        ims_hit="$(grep -E '/libion([._-][^/ ]*)?( \(deleted\))?$' "$ims_m" 2>/dev/null | head -n 3)"
        if [ -n "$ims_hit" ]; then
            ims_pid="${ims_m%/maps}"
            printf 'mapping: pid %s: %s\n' "${ims_pid##*/}" "$ims_hit"
        fi
    done
}

# ion_heap_log: log the dma-buf heap replacement.
ion_heap_log() {
    ihl_dir="${ION_DEV:-${ION_ROOT:-}/dev}/dma_heap"
    if [ -d "$ihl_dir" ]; then
        log_info "dma-buf heaps in $ihl_dir: $(ion_list_dir "$ihl_dir")"
    else
        log_info "dma-buf heap directory $ihl_dir is absent"
    fi
}

# ion_log_hits <title> <hits>: print every hit line, bounded to 50 lines.
ion_log_hits() {
    printf '%s\n' "$2" | head -n 50 | while IFS= read -r ilh_l; do
        log_fail "$1: $ilh_l"
    done
}

# ion_list_dir <dir>: print entry names on one line.
ion_list_dir() {
    for ild2_e in "$1"/*; do
        [ -e "$ild2_e" ] || [ -L "$ild2_e" ] || continue
        printf '%s ' "${ild2_e##*/}"
    done
}

# ion_count_entries <glob dir>: print the number of entries in a directory.
ion_count_entries() {
    ice_n=0
    for ice_e in "$1"/*; do
        [ -e "$ice_e" ] || [ -L "$ice_e" ] || continue
        ice_n=$((ice_n + 1))
    done
    printf '%s\n' "$ice_n"
}
