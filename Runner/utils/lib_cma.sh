#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# shellcheck disable=SC2034 # State variables are consumed by the sourcing suites.
# Helpers for the CMA debugfs allocation suites (CONFIG_CMA_DEBUGFS).
#
# Kernel behaviour these helpers rely on (mm/cma_debug.c, mm/cma.c):
#   alloc  - write N: cma_alloc(cma, N, 0) and keep the block on a per-area list
#   free   - write N: release whole list entries until N pages are released;
#            an entry larger than the rest is split only when order_per_bit is 0
#   used   - cma->count - cma->available_count (pages). Older kernels report
#            bitmap_weight << order_per_bit, so N rounded up to the
#            order_per_bit granule is also an accepted growth.
#   maxchunk - largest free run in pages
# A successful cma_alloc counts CMA_ALLOC_SUCCESS (/proc/vmstat cma_alloc_success)
# and adds N to sysfs alloc_pages_success.

CMA_DEBUGFS_DIR="${CMA_DEBUGFS_DIR:-/sys/kernel/debug/cma}"
CMA_SYSFS_DIR="${CMA_SYSFS_DIR:-/sys/kernel/mm/cma}"
CMA_VMSTAT="${CMA_VMSTAT:-/proc/vmstat}"
CMA_PENDING_DIR=""
CMA_PENDING_N=0
CMA_CYCLE_MSG=""

# cma_rd <file>: print the first line of a file, empty when unreadable.
cma_rd() {
    head -n 1 "$1" 2>/dev/null
}

# cma_isnum <value>: 0 when the value is a non-empty decimal number.
cma_isnum() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    return 0
}

# cma_ispos <value>: 0 when the value is a decimal number greater than zero.
cma_ispos() {
    cma_isnum "$1" || return 1
    [ "$1" -gt 0 ]
}

# cma_set_pending <area-dir> <pages>: record a held block for interrupt cleanup.
cma_set_pending() {
    CMA_PENDING_DIR="$1"
    CMA_PENDING_N="$2"
}

# cma_clear_pending: forget the block recorded for interrupt cleanup.
cma_clear_pending() {
    CMA_PENDING_DIR=""
    CMA_PENDING_N=0
}

# cma_write <file> <value>: write one value to a debugfs control.
# CMA_WRITE_HOOK, when set, is a command run instead of the write (host tests).
cma_write() {
    if [ -n "${CMA_WRITE_HOOK:-}" ]; then
        sh "$CMA_WRITE_HOOK" "$1" "$2"
        return $?
    fi
    echo "$2" >"$1" 2>/dev/null
}

# cma_vm_counter <name>: print a /proc/vmstat counter, empty when absent.
cma_vm_counter() {
    awk -v k="$1" '$1 == k {print $2; exit}' "$CMA_VMSTAT" 2>/dev/null
}

# cma_sys_counter <area> <file>: print a sysfs per-area counter, empty if absent.
cma_sys_counter() {
    cma_rd "$CMA_SYSFS_DIR/$1/$2"
}

# cma_list_areas: print the names of the debugfs CMA areas that have an alloc file.
cma_list_areas() {
    for cma_d in "$CMA_DEBUGFS_DIR"/*; do
        [ -d "$cma_d" ] || continue
        [ -e "$cma_d/alloc" ] || continue
        echo "${cma_d##*/}"
    done
}

# cma_free_pages <area>: print count - used, empty when a value is unreadable.
cma_free_pages() {
    cma_fp_d="$CMA_DEBUGFS_DIR/$1"
    cma_fp_c=$(cma_rd "$cma_fp_d/count")
    cma_fp_u=$(cma_rd "$cma_fp_d/used")
    cma_isnum "$cma_fp_c" || return 1
    cma_isnum "$cma_fp_u" || return 1
    echo $((cma_fp_c - cma_fp_u))
}

# cma_round_up <pages> <order_per_bit>: pages rounded up to the bitmap granule.
cma_round_up() {
    cma_ru_g=$((1 << $2))
    echo $((($1 + cma_ru_g - 1) / cma_ru_g * cma_ru_g))
}

# cma_area_rmem_node <area>: print the reserved-memory DT node that declares
# the area (named <area> or <area>@<unit>); fails for an area without one,
# such as the default "reserved" area sized by cma= or CONFIG_CMA_SIZE_MBYTES.
cma_area_rmem_node() {
    carn_root=$(dt_runtime_root) || return 1
    for carn_node in "$carn_root/reserved-memory/$1" "$carn_root/reserved-memory/$1"@*; do
        if [ -d "$carn_node" ]; then
            printf '%s\n' "$carn_node"
            return 0
        fi
    done
    return 1
}

# cma_area_vm_assigned <area>
# A CMA area comes from a reusable reserved-memory pool, so the page allocator
# owns its free pages. When the pool's memory-region consumer lists
# qcom,vmids, that driver hands the region to other VMs with
# qcom_scm_assign_mem (fastrpc does this for the whole remote heap at probe)
# without allocating it from the area. Linux then has no access to those
# pages and allocating from the area resets the SoC with a stage-2 fault.
# Print "<node> reusable=<0|1> consumer <node> qcom,vmids=<cells>" and return
# 0 for such an area, 1 otherwise.
cma_area_vm_assigned() {
    cava_node=$(cma_area_rmem_node "$1") || return 1
    cava_cons=$(dt_reserved_memory_consumers "$cava_node") || return 1
    cava_root=$(dt_runtime_root) || return 1
    cava_reusable=0
    dt_node_has_property "$cava_node" reusable && cava_reusable=1
    while IFS= read -r cava_c; do
        [ -n "$cava_c" ] || continue
        dt_node_has_property "$cava_c" qcom,vmids || continue
        printf '%s reusable=%s consumer %s qcom,vmids=%s\n' "${cava_node#"$cava_root"}" \
            "$cava_reusable" "${cava_c#"$cava_root"}" "$(dt_property_u32_cells "$cava_c" qcom,vmids)"
        return 0
    done <<EOF
$cava_cons
EOF
    return 1
}

# cma_vm_assigned_reason <area> <evidence>: the FAIL text for such an area.
cma_vm_assigned_reason() {
    echo "CMA area $1 is hyp-assigned away from Linux: $2, used=$(cma_rd "$CMA_DEBUGFS_DIR/$1/used") pages; not allocated because a Linux access resets the SoC. Fix: declare the pool no-map, or allocate the heap from the pool before qcom_scm_assign_mem"
}

# cma_release_pending: free whatever the interrupted cycle still holds.
cma_release_pending() {
    if [ -n "$CMA_PENDING_DIR" ] && [ "$CMA_PENDING_N" -gt 0 ]; then
        cma_write "$CMA_PENDING_DIR/free" "$CMA_PENDING_N"
        log_info "cleanup: freed $CMA_PENDING_N pages of $CMA_PENDING_DIR"
    fi
    CMA_PENDING_DIR=""
    CMA_PENDING_N=0
}

# cma_stable_used <area>: print used when two reads agree (area idle), else fail.
cma_stable_used() {
    cma_su_try=0
    while [ "$cma_su_try" -lt 3 ]; do
        cma_su_a=$(cma_rd "$CMA_DEBUGFS_DIR/$1/used")
        cma_su_b=$(cma_rd "$CMA_DEBUGFS_DIR/$1/used")
        if cma_isnum "$cma_su_a" && [ "$cma_su_a" = "$cma_su_b" ]; then
            echo "$cma_su_a"
            return 0
        fi
        cma_su_try=$((cma_su_try + 1))
    done
    return 1
}

# cma_wait_used <area> <expected> [tries]: poll used until it equals expected.
cma_wait_used() {
    cma_wu_try=0
    cma_wu_max="${3:-5}"
    while [ "$cma_wu_try" -lt "$cma_wu_max" ]; do
        cma_wu_v=$(cma_rd "$CMA_DEBUGFS_DIR/$1/used")
        [ "$cma_wu_v" = "$2" ] && return 0
        cma_wu_try=$((cma_wu_try + 1))
        sleep 1
    done
    return 1
}

# cma_cycle <area> <pages>
# One alloc/free cycle with accounting checks, printing every value.
# Returns 0 PASS, 1 FAIL (CMA_CYCLE_MSG says why), 2 not testable now (area
# busy, or not enough contiguous free space for <pages>; CMA_CYCLE_MSG says why).
cma_cycle_once() {
    cc_area="$1"
    cc_n="$2"
    cc_d="$CMA_DEBUGFS_DIR/$cc_area"
    CMA_CYCLE_MSG=""
    CMA_CYCLE_LEAK=0
    cc_opb=$(cma_rd "$cc_d/order_per_bit")
    cma_isnum "$cc_opb" || { CMA_CYCLE_MSG="$cc_area: order_per_bit '$cc_opb' unreadable"; return 1; }
    if ! cc_u0=$(cma_stable_used "$cc_area"); then
        CMA_CYCLE_MSG="$cc_area: used is changing, another client owns the area"
        return 2
    fi
    cc_mc=$(cma_rd "$cc_d/maxchunk")
    if cma_isnum "$cc_mc" && [ "$cc_mc" -lt "$cc_n" ]; then
        CMA_CYCLE_MSG="$cc_area: largest free run $cc_mc pages is below the requested $cc_n"
        return 2
    fi
    cc_round=$(cma_round_up "$cc_n" "$cc_opb")
    cc_v0=$(cma_vm_counter cma_alloc_success)
    cc_s0=$(cma_sys_counter "$cc_area" alloc_pages_success)
    cc_r0=$(cma_sys_counter "$cc_area" release_pages_success)

    CMA_PENDING_DIR="$cc_d"
    CMA_PENDING_N="$cc_n"
    if ! cma_write "$cc_d/alloc" "$cc_n"; then
        CMA_PENDING_DIR=""
        CMA_PENDING_N=0
        cc_mc2=$(cma_rd "$cc_d/maxchunk")
        if cma_isnum "$cc_mc2" && [ "$cc_mc2" -ge "$cc_n" ]; then
            CMA_CYCLE_MSG="$cc_area: alloc of $cc_n pages failed although maxchunk=$cc_mc2 pages is free (used=$cc_u0)"
            return 1
        fi
        CMA_CYCLE_MSG="$cc_area: alloc of $cc_n pages failed, free space went to maxchunk=$cc_mc2 pages (raced with another client)"
        return 2
    fi
    cc_u1=$(cma_rd "$cc_d/used")
    cc_v1=$(cma_vm_counter cma_alloc_success)
    cc_s1=$(cma_sys_counter "$cc_area" alloc_pages_success)
    cc_rc=0
    cc_msg=""
    if ! cma_isnum "$cc_u1"; then
        cc_rc=1
        cc_msg="used unreadable after alloc"
    else
        cc_delta=$((cc_u1 - cc_u0))
        if [ "$cc_delta" -ne "$cc_n" ] && [ "$cc_delta" -ne "$cc_round" ]; then
            cc_rc=1
            cc_msg="used grew by $cc_delta pages, expected $cc_n (or $cc_round rounded to order_per_bit=$cc_opb)"
        fi
    fi
    if cma_isnum "$cc_v0" && cma_isnum "$cc_v1" && [ "$cc_v1" -le "$cc_v0" ]; then
        cc_rc=1
        cc_msg="$cc_msg; vmstat cma_alloc_success did not grow ($cc_v0 -> $cc_v1)"
    fi
    if cma_isnum "$cc_s0" && cma_isnum "$cc_s1" && [ $((cc_s1 - cc_s0)) -lt "$cc_n" ]; then
        cc_rc=1
        cc_msg="$cc_msg; sysfs alloc_pages_success grew by $((cc_s1 - cc_s0)), expected at least $cc_n"
    fi
    cma_write "$cc_d/free" "$cc_n"
    CMA_PENDING_DIR=""
    CMA_PENDING_N=0
    cc_ok_free=1
    cma_wait_used "$cc_area" "$cc_u0" 5 || cc_ok_free=0
    cc_u2=$(cma_rd "$cc_d/used")
    cc_r1=$(cma_sys_counter "$cc_area" release_pages_success)
    if [ "$cc_ok_free" -eq 0 ]; then
        cc_rc=1
        CMA_CYCLE_LEAK=1
        cc_msg="$cc_msg; used is $cc_u2 pages after free, baseline was $cc_u0"
    fi
    if cma_isnum "$cc_r0" && cma_isnum "$cc_r1" && [ $((cc_r1 - cc_r0)) -lt "$cc_n" ]; then
        cc_rc=1
        cc_msg="$cc_msg; sysfs release_pages_success grew by $((cc_r1 - cc_r0)), expected at least $cc_n"
    fi
    echo "cma_cycle area=$cc_area n=$cc_n opb=$cc_opb used:$cc_u0->$cc_u1->$cc_u2 vm_success:${cc_v0:-na}->${cc_v1:-na} sys_success:${cc_s0:-na}->${cc_s1:-na} sys_release:${cc_r0:-na}->${cc_r1:-na}"
    if [ "$cc_rc" -ne 0 ]; then
        CMA_CYCLE_MSG="$cc_area: n=$cc_n ${cc_msg#; }"
    fi
    return "$cc_rc"
}

# cma_cycle <area> <pages>
# cma_cycle_once, retried once when it FAILed without leaving pages held (a
# foreign CMA user can change used or pin pages between the reads). A cycle
# that left used above the baseline is never retried. Both attempts are printed.
cma_cycle() {
    cma_cycle_once "$1" "$2"
    cy_rc=$?
    if [ "$cy_rc" -eq 1 ] && [ "$CMA_CYCLE_LEAK" -eq 0 ]; then
        echo "cma_cycle retry: first attempt failed: $CMA_CYCLE_MSG"
        sleep 1
        cma_cycle_once "$1" "$2"
        cy_rc=$?
    fi
    return "$cy_rc"
}

# cma_dmesg_mark <file>: save the current kernel log for a later diff.
cma_dmesg_mark() {
    dmesg >"$1" 2>/dev/null
}

# cma_dmesg_faults <before-file> <after-file>: print new BUG/WARNING/Oops lines.
cma_dmesg_faults() {
    dmesg >"$2" 2>/dev/null
    diff "$1" "$2" 2>/dev/null | grep '^>' | grep -E 'BUG:|WARNING:|Oops|Call trace:|kernel NULL|Unable to handle' | head -n 20
}
