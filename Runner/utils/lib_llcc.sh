#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Helpers for the LLCC system-cache (SCID provisioning) suites. They read only
# what the qcom-llcc driver (drivers/soc/qcom/llcc-qcom.c) consumes from the
# device tree: reg-names llcc<N>_base for each bank, llcc_broadcast_base and
# llcc_broadcast_and_base, and the bound platform device. Needs functestlib.sh.

LLCC_NODE_ERE='(^|[[:space:]])qcom,[[:alnum:]_-]+-llcc([[:space:]]|$)'

# llcc_discover_nodes <output-file>
# Write the enabled LLCC node directories, one per line. Returns 1 when none.
llcc_discover_nodes() {
    : >"$1" 2>/dev/null || return 2
    dt_list_compatible_nodes "$LLCC_NODE_ERE" regex >"$1" 2>/dev/null || return 1
    [ -s "$1" ]
}

# llcc_reg_names <node-dir>
# Print the reg-names entries one per line. Returns 1 when absent.
llcc_reg_names() {
    [ -r "$1/reg-names" ] || return 1
    tr '\000' '\n' <"$1/reg-names" | sed '/^$/d'
}

# llcc_layout <node-dir>
# Check the register layout the driver maps. On return LLCC_BANKS holds the
# number of llcc<N>_base banks, LLCC_BCAST 0 or 1, LLCC_BCAST_AND 0 or 1 and
# LLCC_LAYOUT_REASON the first defect. Returns 0 when consistent, 1 otherwise.
# shellcheck disable=SC2034 # Read by callers.
llcc_layout() {
    LLCC_BANKS=0
    LLCC_BCAST=0
    LLCC_BCAST_AND=0
    LLCC_LAYOUT_REASON=""
    ll_names=$(llcc_reg_names "$1") || {
        LLCC_LAYOUT_REASON="reg-names property missing in $1"
        return 1
    }
    ll_ranges=$(dt_reg_ranges "$1" 2>/dev/null | wc -l | tr -d ' ')
    ll_count=$(printf '%s\n' "$ll_names" | wc -l | tr -d ' ')
    if [ "$ll_ranges" != "$ll_count" ]; then
        LLCC_LAYOUT_REASON="reg has $ll_ranges entries but reg-names has $ll_count ($(printf '%s' "$ll_names" | tr '\n' ' '))"
        return 1
    fi
    LLCC_BANKS=$(printf '%s\n' "$ll_names" | grep -c -E '^llcc[0-9]+_base$')
    LLCC_BCAST=$(printf '%s\n' "$ll_names" | grep -c -x 'llcc_broadcast_base')
    LLCC_BCAST_AND=$(printf '%s\n' "$ll_names" | grep -c -x 'llcc_broadcast_and_base')
    ll_dup=$(printf '%s\n' "$ll_names" | sort | uniq -d | tr '\n' ' ')
    if [ -n "$ll_dup" ]; then
        LLCC_LAYOUT_REASON="duplicate reg-names: $ll_dup"
        return 1
    fi
    if [ "$LLCC_BANKS" -lt 1 ]; then
        LLCC_LAYOUT_REASON="no llcc<N>_base bank in reg-names: $(printf '%s' "$ll_names" | tr '\n' ' ')"
        return 1
    fi
    ll_i=0
    while [ "$ll_i" -lt "$LLCC_BANKS" ]; do
        if ! printf '%s\n' "$ll_names" | grep -q -x "llcc${ll_i}_base"; then
            LLCC_LAYOUT_REASON="bank llcc${ll_i}_base missing: the driver maps banks 0..$((LLCC_BANKS - 1)) in order"
            return 1
        fi
        ll_i=$((ll_i + 1))
    done
    if [ "$LLCC_BANKS" -gt 1 ] && [ "$LLCC_BCAST" -ne 1 ]; then
        LLCC_LAYOUT_REASON="$LLCC_BANKS banks but no llcc_broadcast_base: slice attributes are programmed through the broadcast region"
        return 1
    fi
    if [ "$LLCC_BCAST_AND" -eq 1 ] && [ "$LLCC_BCAST" -ne 1 ]; then
        LLCC_LAYOUT_REASON="llcc_broadcast_and_base without llcc_broadcast_base"
        return 1
    fi
    return 0
}

# llcc_iomem_unclaimed <node-dir> <output-file>
# Write one "<name> <hex-start>" line per reg entry that /proc/iomem does not
# list as claimed (the driver maps each region with devm_ioremap_resource).
# Returns 0 when all are claimed, 1 when some are not, 2 when the check cannot
# run (translation failed, /proc/iomem unreadable or addresses hidden).
llcc_iomem_unclaimed() {
    : >"$2" 2>/dev/null || return 2
    [ -r /proc/iomem ] || return 2
    if ! grep -q -E '^[[:space:]]*0*[1-9a-f][0-9a-f]*-' /proc/iomem; then
        return 2
    fi
    li_ranges=$(dt_translate_reg_ranges "$1" 2>/dev/null) || return 2
    li_names=$(llcc_reg_names "$1") || return 2
    li_n=0
    while read -r li_start li_size; do
        li_n=$((li_n + 1))
        li_name=$(printf '%s\n' "$li_names" | sed -n "${li_n}p")
        li_hex=$(printf '%x' "$li_start" 2>/dev/null) || return 2
        : "$li_size"
        if ! grep -q -i -E "^[[:space:]]*0*${li_hex}-" /proc/iomem; then
            printf '%s %s\n' "$li_name" "$li_hex" >>"$2"
        fi
    done <<EOF_RANGES
$li_ranges
EOF_RANGES
    [ ! -s "$2" ]
}

# llcc_digest <node-dir>
# Print a checksum of the properties that provision the slices' register
# windows and interrupts.
llcc_digest() {
    for ld_prop in compatible reg reg-names interrupts interrupt-names; do
        if [ -r "$1/$ld_prop" ]; then
            printf '%s ' "$ld_prop"
            cksum <"$1/$ld_prop" | awk '{ printf "%s:%s", $1, $2 }'
            printf '\n'
        fi
    done | cksum | awk '{ print $1 }'
}

# llcc_bound_driver <node-dir>
# Print the driver bound to the platform device of <node-dir>. Returns 1 when
# there is no platform device or it is unbound.
llcc_bound_driver() {
    lb_dev=$(find_platform_device_for_dt_node "$1") || return 1
    platform_device_driver_name "$lb_dev"
}

# llcc_state_line <node-dir>
# Print "<node> driver=<name> digest=<n> banks=<n>" for one node: the state a
# repeated check must find unchanged.
llcc_state_line() {
    ls_drv=$(llcc_bound_driver "$1" 2>/dev/null) || ls_drv=unbound
    llcc_layout "$1" >/dev/null 2>&1 || true
    printf '%s driver=%s digest=%s banks=%s\n' "$1" "$ls_drv" "$(llcc_digest "$1")" "$LLCC_BANKS"
}

# llcc_memory_traffic <megabytes>
# Copy <megabytes> MiB through memory (a client of the system cache) and print
# the dd exit status. The traffic is the background load of the mixed case.
llcc_memory_traffic() {
    dd if=/dev/zero of=/dev/null bs=1M count="$1" >/dev/null 2>&1
    printf '%s\n' "$?"
}
