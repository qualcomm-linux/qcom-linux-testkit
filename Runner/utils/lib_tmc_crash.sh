#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Helpers for the TMC crash trace retention suites. A TMC (ETF or ETR) that
# declares the reserved regions "tracedata" and "metadata" in its
# memory-region-names keeps its trace across a panic reset; the next boot
# registers /dev/crash_<sink> when the metadata version, trace address and
# both CRCs check out (is_tmc_crashdata_valid, coresight-tmc-core.c).
# Needs functestlib.sh and coresight_common.sh sourced first.

# tcr_metadata_min
# Print sizeof(struct tmc_crash_metadata) from coresight-tmc.h: ten u32 fields
# then four u64 registers/addresses and three reserved u64.
tcr_metadata_min() {
    printf '96\n'
}

# tcr_arm_state <state-file> <kind> <sink> <node> <source> <cpu> <boot-id>
tcr_arm_state() {
    tcr_state_put "$1" kind "$2" || return 1
    tcr_state_put "$1" sink "$3" || return 1
    tcr_state_put "$1" node "$4" || return 1
    tcr_state_put "$1" source "$5" || return 1
    tcr_state_put "$1" cpu "$6" || return 1
    tcr_state_put "$1" boot_id "$7" || return 1
    tcr_state_put "$1" status armed
}

# tcr_region_names <tmc-node-dir>
# Print the memory-region-names strings of a node, one per line.
tcr_region_names() {
    [ -r "$1/memory-region-names" ] || return 1
    tr '\0' '\n' <"$1/memory-region-names" 2>/dev/null
}

# tcr_has_region <tmc-node-dir> <name>
tcr_has_region() {
    tcr_region_names "$1" 2>/dev/null | awk -v n="$2" '$0 == n { f = 1 } END { exit !f }'
}

# tcr_nodes
# Print every enabled arm,coresight-tmc node that has memory-region-names
# (the property is only used for the crash regions), one per line.
tcr_nodes() {
    for tn_node in $(dt_list_compatible_nodes 'arm,coresight-tmc' fixed 2>/dev/null); do
        [ -r "$tn_node/memory-region-names" ] || continue
        printf '%s\n' "$tn_node"
    done
}

# tcr_region_node <tmc-node-dir> <name>
# Print the reserved-memory node a named region points at. Return 1 when the
# name or its phandle cannot be resolved.
tcr_region_node() {
    trn_idx=$(tcr_region_names "$1" 2>/dev/null | awk -v n="$2" '$0 == n { print NR; exit }')
    [ -n "$trn_idx" ] || return 1
    trn_cells=$(dt_property_u32_cells "$1" memory-region 2>/dev/null) || return 1
    trn_ph=$(printf '%s\n' "$trn_cells" | awk -v i="$trn_idx" '{ if (i <= NF) printf "%08x", $i }')
    [ -n "$trn_ph" ] || return 1
    dt_phandle_node "$trn_ph"
}

# tcr_region_size <reserved-memory-node-dir>
# Print the size in bytes of the first reg entry, return 1 when unreadable.
tcr_region_size() {
    trs_size=$(dt_reg_ranges "$1" 2>/dev/null | awk 'NR == 1 { print $2 }')
    case "$trs_size" in
        ''|*[!0-9]*) return 1 ;;
    esac
    printf '%s\n' "$trs_size"
}

# tcr_state_get <state-file> <key>
tcr_state_get() {
    [ -r "$1" ] || return 1
    sed -n "s/^$2=//p" "$1" | tail -n 1
}

# tcr_state_put <state-file> <key> <value>
# Replace or add key=value (value without newline), then flush to storage.
tcr_state_put() {
    tsp_tmp="$1.tmp.$$"
    if [ -r "$1" ]; then
        grep -v "^$2=" "$1" >"$tsp_tmp" 2>/dev/null || true
    else
        printf '' 2>/dev/null >"$tsp_tmp" || return 1
    fi
    printf '%s=%s\n' "$2" "$3" >>"$tsp_tmp" || return 1
    mv -f "$tsp_tmp" "$1" || return 1
    sync 2>/dev/null || true
}

# tcr_crash_devices <dev-dir>
# Print every retained trace device node (crash_tmc_*) below <dev-dir>.
tcr_crash_devices() {
    for tcd_dev in "$1"/crash_tmc_*; do
        [ -e "$tcd_dev" ] || continue
        printf '%s\n' "$tcd_dev"
    done
}
