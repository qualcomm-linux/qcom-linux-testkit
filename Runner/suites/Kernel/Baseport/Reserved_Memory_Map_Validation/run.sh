#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the device-tree reserved-memory map: every enabled region the DT
# describes is reserved by the kernel at the DT address and size (dynamic
# regions inside their alloc-ranges and alignment), no two regions overlap,
# no-map regions stay out of the System RAM Linux maps, mapped regions are
# recorded as reserved inside System RAM, and DMA pools were initialized.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
INIT_ENV=""
SEARCH="$SCRIPT_DIR"
while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH")
done
if [ -z "$INIT_ENV" ]; then
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    exit 1
fi
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_memory_map.sh"

TESTNAME="Reserved_Memory_Map_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

usage() {
    cat <<EOF
Usage: $0 [--help]

Compares the runtime device-tree /reserved-memory nodes with the regions the
kernel reserved at boot and with /proc/iomem. Needs root, because the kernel
hides /proc/iomem addresses from other users.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed sort grep od tr cat readlink; then
    test_result_finish SKIP "Image-provided utilities for the reserved-memory map check are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

if [ "$(id -u)" -ne 0 ]; then
    test_result_finish SKIP "The reserved-memory map check needs root: /proc/iomem shows zero addresses to other users"
fi
if ! DT_ROOT=$(dt_runtime_root); then
    test_result_finish SKIP "No runtime device tree is exposed (/sys/firmware/devicetree/base or /proc/device-tree)"
fi
RMEM="$DT_ROOT/reserved-memory"
if [ ! -d "$RMEM" ]; then
    test_result_finish SKIP "The runtime device tree has no /reserved-memory node, so no reserved region is described"
fi

# __reserved_mem_check_root(): the kernel ignores every region unless the
# node repeats the root cell sizes and has a ranges property.
root_na=$(dt_property_u32_cells "$DT_ROOT" '#address-cells' 2>/dev/null || printf '1\n')
root_ns=$(dt_property_u32_cells "$DT_ROOT" '#size-cells' 2>/dev/null || printf '1\n')
rmem_na=$(dt_property_u32_cells "$RMEM" '#address-cells' 2>/dev/null || printf 'absent\n')
rmem_ns=$(dt_property_u32_cells "$RMEM" '#size-cells' 2>/dev/null || printf 'absent\n')
if [ "$rmem_na" != "$root_na" ] || [ "$rmem_ns" != "$root_ns" ] || [ ! -e "$RMEM/ranges" ]; then
    test_result_finish FAIL "/reserved-memory has #address-cells=$rmem_na #size-cells=$rmem_ns ranges=$([ -e "$RMEM/ranges" ] && echo present || echo absent), but the kernel only accepts the root cell sizes ($root_na, $root_ns) with a ranges property, so it ignored every reserved region"
fi

if ! cat /proc/iomem >"$OUT_DIR/iomem.txt" 2>"$OUT_DIR/iomem.err"; then
    test_result_finish FAIL "Reading /proc/iomem failed: $(cat "$OUT_DIR/iomem.err")"
fi
if ! iomem_addresses_visible "$OUT_DIR/iomem.txt"; then
    test_result_finish SKIP "/proc/iomem shows only zero addresses (kernel.kptr_restrict or a missing CAP_SYS_ADMIN), so region placement cannot be checked"
fi
iomem_entries "$OUT_DIR/iomem.txt" >"$OUT_DIR/iomem-entries.txt"
iomem_ranges "$OUT_DIR/iomem-entries.txt" "System RAM" >"$OUT_DIR/system-ram.ranges"
iomem_ranges "$OUT_DIR/iomem-entries.txt" reserved 1 >"$OUT_DIR/ram-reserved.ranges"
if [ ! -s "$OUT_DIR/system-ram.ranges" ]; then
    test_result_finish FAIL "/proc/iomem lists no System RAM, so the memory map Linux uses is not reported"
fi
log_info "System RAM ranges: $(wc -l <"$OUT_DIR/system-ram.ranges" | tr -d ' '), nested reserved ranges: $(wc -l <"$OUT_DIR/ram-reserved.ranges" | tr -d ' ')"

BOOT_LOG="$OUT_DIR/boot-kernel.log"
kernel_boot_log_capture "$BOOT_LOG"
case $? in
    0) BOOT_OK=1 ;;
    *)
        BOOT_OK=0
        log_warn "The kernel log is unreadable or no longer reaches early boot, the regions the kernel reserved cannot be compared with the device tree"
        ;;
esac
rmem_boot_regions "$BOOT_LOG" >"$OUT_DIR/boot-regions.txt" 2>/dev/null || : >"$OUT_DIR/boot-regions.txt"
rmem_boot_initialized "$BOOT_LOG" >"$OUT_DIR/boot-initialized.txt" 2>/dev/null || : >"$OUT_DIR/boot-initialized.txt"
if [ "$BOOT_OK" -eq 1 ] && [ ! -s "$OUT_DIR/boot-regions.txt" ]; then
    log_warn "The boot log has no 'OF: reserved mem:' region lines, the kernel boot record of reserved regions is not available"
    BOOT_OK=0
fi
if rmem_boot_errors "$BOOT_LOG" >"$OUT_DIR/boot-errors.txt" 2>/dev/null; then
    while IFS= read -r err_line; do
        test_result_record FAIL "The kernel reported a reserved-memory error at boot: ${err_line#*] }"
    done <"$OUT_DIR/boot-errors.txt"
fi

: >"$OUT_DIR/regions.txt"
: >"$OUT_DIR/extra-entries.txt"
nodes=0
record_ok=0
record_fail=0
dynamic_ok=0
pools_ok=0
if ! dt_list_enabled_reserved_memory_nodes "$DT_ROOT" >"$OUT_DIR/dt-nodes.txt"; then
    test_result_finish SKIP "/reserved-memory has no enabled child node, so no reserved region is described"
fi
while IFS= read -r node; do
    name=${node##*/}
    nomap=map
    dt_node_has_property "$node" no-map && nomap=nomap
    reuse=non-reusable
    dt_node_has_property "$node" reusable && reuse=reusable
    compat=$(dt_property_text "$node" compatible 2>/dev/null || true)
    rec=$(awk -F'|' -v n="$name" '$1 == n { print; exit }' "$OUT_DIR/boot-regions.txt")

    if [ -e "$node/reg" ]; then
        if ! dt_reg_ranges "$node" >"$OUT_DIR/reg.tmp"; then
            test_result_record FAIL "Reserved-memory node $name has a reg property that does not match #address-cells=$root_na #size-cells=$root_ns"
            continue
        fi
        entry=0
        while read -r r_start r_size; do
            entry=$((entry + 1))
            [ "$r_size" != 0 ] || continue
            r_end=$((r_start + r_size - 1))
            if [ "$entry" -eq 1 ]; then
                nodes=$((nodes + 1))
                printf '%s %s %s %s %s static\n' "$name" "$r_start" "$r_end" "$nomap" "$reuse" >>"$OUT_DIR/regions.txt"
            else
                # __reserved_mem_reserve_reg() reserves only the first entry.
                printf '%s#%s %s %s %s %s extra\n' "$name" "$entry" "$r_start" "$r_end" "$nomap" "$reuse" >>"$OUT_DIR/extra-entries.txt"
            fi
        done <"$OUT_DIR/reg.tmp"
        [ "$BOOT_OK" -eq 1 ] || continue
        first=$(awk 'NR == 1 && $2 != 0 { print $1, $1 + $2 - 1 }' "$OUT_DIR/reg.tmp" | awk '{ printf "%.0f %.0f\n", $1, $2 }')
        [ -n "$first" ] || continue
        if [ -z "$rec" ]; then
            test_result_record FAIL "Reserved-memory node $name ($(memmap_hex "${first% *}")..$(memmap_hex "${first#* }")) has no 'OF: reserved mem:' boot record, the kernel did not keep this region"
            record_fail=$((record_fail + 1))
            continue
        fi
        rec_range=$(printf '%s\n' "$rec" | awk -F'|' '{ print $2, $3 }')
        rec_flags=$(printf '%s\n' "$rec" | awk -F'|' '{ print $4, $5 }')
        if [ "$rec_range" != "$first" ]; then
            test_result_record FAIL "The kernel reserved $name at $(memmap_hex "${rec_range% *}")..$(memmap_hex "${rec_range#* }") but the device tree places it at $(memmap_hex "${first% *}")..$(memmap_hex "${first#* }")"
            record_fail=$((record_fail + 1))
        elif [ "$rec_flags" != "$nomap $reuse" ]; then
            test_result_record FAIL "The kernel reserved $name as '$rec_flags' but the device tree describes it as '$nomap $reuse'"
            record_fail=$((record_fail + 1))
        else
            record_ok=$((record_ok + 1))
        fi
    elif [ -e "$node/size" ]; then
        if ! d_size=$(dt_property_number "$node" size); then
            test_result_record FAIL "Reserved-memory node $name has an unreadable or empty size property"
            continue
        fi
        nodes=$((nodes + 1))
        if [ "$BOOT_OK" -ne 1 ]; then
            test_result_record SKIP "Dynamic reserved-memory node $name ($d_size bytes) was not checked, its placement is only in the boot log"
            continue
        fi
        if [ -z "$rec" ]; then
            test_result_record FAIL "Dynamic reserved-memory node $name ($d_size bytes) has no 'OF: reserved mem:' boot record, the kernel did not allocate it"
            continue
        fi
        d_start=$(printf '%s\n' "$rec" | awk -F'|' '{ print $2 }')
        d_end=$(printf '%s\n' "$rec" | awk -F'|' '{ print $3 }')
        printf '%s %s %s %s %s dynamic\n' "$name" "$d_start" "$d_end" "$nomap" "$reuse" >>"$OUT_DIR/regions.txt"
        d_ok=1
        if [ $((d_end - d_start + 1)) -ne "$d_size" ]; then
            test_result_record FAIL "The kernel allocated $((d_end - d_start + 1)) bytes for $name, the device tree size is $d_size"
            d_ok=0
        fi
        if d_align=$(dt_property_number "$node" alignment 2>/dev/null) && [ "$d_align" -gt 0 ] &&
           [ $((d_start % d_align)) -ne 0 ]; then
            test_result_record FAIL "The kernel placed $name at $(memmap_hex "$d_start"), which is not aligned to its device-tree alignment $(memmap_hex "$d_align")"
            d_ok=0
        fi
        if [ -e "$node/alloc-ranges" ]; then
            if ! dt_reg_ranges "$node" alloc-ranges >"$OUT_DIR/alloc.tmp"; then
                test_result_record FAIL "Reserved-memory node $name has a malformed alloc-ranges property"
                d_ok=0
            elif ! awk -v s="$d_start" -v e="$d_end" '$1 <= s + 0 && $1 + $2 - 1 >= e + 0 { f = 1 } END { exit !f }' "$OUT_DIR/alloc.tmp"; then
                test_result_record FAIL "The kernel placed $name at $(memmap_hex "$d_start")..$(memmap_hex "$d_end"), outside every device-tree alloc-ranges entry"
                d_ok=0
            fi
        fi
        [ "$d_ok" -eq 1 ] && dynamic_ok=$((dynamic_ok + 1))
    else
        log_info "Reserved-memory node $name has neither reg nor size, it describes no region"
        continue
    fi

    case " $compat " in
        *" shared-dma-pool "*|*" restricted-dma-pool "*)
            [ "$BOOT_OK" -eq 1 ] || continue
            init=$(awk -F'|' -v n="$name" '$1 == n { print $2; exit }' "$OUT_DIR/boot-initialized.txt")
            if [ -z "$init" ]; then
                test_result_record FAIL "DMA pool $name ($compat) was reserved but no reserved-memory driver initialized it, enable CONFIG_DMA_CMA (reusable), CONFIG_DMA_DECLARE_COHERENT or CONFIG_DMA_RESTRICTED_POOL"
                continue
            fi
            pools_ok=$((pools_ok + 1))
            cma_dir="/sys/kernel/debug/cma/$name"
            if [ "$reuse" = "reusable" ] && [ -r "$cma_dir/base_pfn" ] && [ -r "$cma_dir/count" ]; then
                page=$(getconf PAGESIZE 2>/dev/null || printf '4096\n')
                c_start=$(( $(cat "$cma_dir/base_pfn") * page ))
                c_size=$(( $(cat "$cma_dir/count") * page ))
                p_range=$(awk -v n="$name" '$1 == n { print $2, $3; exit }' "$OUT_DIR/regions.txt")
                if [ -n "$p_range" ] && { [ "$c_start" -ne "${p_range% *}" ] || [ $((c_start + c_size - 1)) -ne "${p_range#* }" ]; }; then
                    test_result_record FAIL "CMA area $name covers $(memmap_hex "$c_start") + $c_size bytes in debugfs, not its reserved region $(memmap_hex "${p_range% *}")..$(memmap_hex "${p_range#* }")"
                fi
            fi
            ;;
    esac
done <"$OUT_DIR/dt-nodes.txt"
rm -f "$OUT_DIR/reg.tmp" "$OUT_DIR/alloc.tmp"

if [ "$nodes" -eq 0 ]; then
    test_result_finish SKIP "No enabled reserved-memory node describes a region (reg or size)"
fi
if [ "$BOOT_OK" -eq 1 ]; then
    if [ "$record_fail" -eq 0 ] && [ "$record_ok" -gt 0 ]; then
        test_result_record PASS "All $record_ok static reserved-memory regions match the kernel boot record in address, size and map type"
    fi
    [ "$dynamic_ok" -gt 0 ] && test_result_record PASS "$dynamic_ok dynamic reserved-memory regions were allocated with their size, alignment and alloc-ranges"
    [ "$pools_ok" -gt 0 ] && test_result_record PASS "$pools_ok DMA pools were initialized by their reserved-memory driver"
else
    test_result_record SKIP "The kernel boot record of reserved regions is unavailable, only the /proc/iomem placement was checked"
fi

awk '{ print $1, $2, $3 }' "$OUT_DIR/regions.txt" >"$OUT_DIR/named.ranges"
if range_list_overlapping_pairs "$OUT_DIR/named.ranges" >"$OUT_DIR/overlaps.txt"; then
    while read -r a_name a_start a_end b_name b_start b_end; do
        test_result_record FAIL "Reserved regions $a_name ($(memmap_hex "$a_start")..$(memmap_hex "$a_end")) and $b_name ($(memmap_hex "$b_start")..$(memmap_hex "$b_end")) overlap"
    done <"$OUT_DIR/overlaps.txt"
else
    test_result_record PASS "No two of the $(wc -l <"$OUT_DIR/named.ranges" | tr -d ' ') reserved regions overlap"
fi

placed=0
misplaced=0
cat "$OUT_DIR/regions.txt" "$OUT_DIR/extra-entries.txt" >"$OUT_DIR/placement.txt"
while read -r p_name p_start p_end p_map _p_reuse p_kind; do
    note=""
    [ "$p_kind" = "extra" ] && note=", an extra reg entry that the kernel does not reserve (only the first reg entry is used)"
    if [ "$p_map" = "nomap" ]; then
        if hit=$(range_list_overlap "$OUT_DIR/system-ram.ranges" "$p_start" "$p_end"); then
            test_result_record FAIL "no-map region $p_name ($(memmap_hex "$p_start")..$(memmap_hex "$p_end")$note) overlaps System RAM $(memmap_hex "${hit% *}")..$(memmap_hex "${hit#* }"), so Linux maps memory reserved for firmware or a remote processor"
            misplaced=$((misplaced + 1))
            continue
        fi
    else
        if ! range_list_covers "$OUT_DIR/system-ram.ranges" "$p_start" "$p_end"; then
            test_result_record FAIL "Mapped reserved region $p_name ($(memmap_hex "$p_start")..$(memmap_hex "$p_end")$note) is not inside System RAM, so the kernel cannot map it; add no-map or move it into DDR"
            misplaced=$((misplaced + 1))
            continue
        fi
        if ! range_list_covers "$OUT_DIR/ram-reserved.ranges" "$p_start" "$p_end"; then
            test_result_record FAIL "Mapped reserved region $p_name ($(memmap_hex "$p_start")..$(memmap_hex "$p_end")$note) is not fully marked reserved inside System RAM in /proc/iomem, so the page allocator can hand it out"
            misplaced=$((misplaced + 1))
            continue
        fi
    fi
    placed=$((placed + 1))
done <"$OUT_DIR/placement.txt"
if [ "$misplaced" -eq 0 ] && [ "$placed" -gt 0 ]; then
    test_result_record PASS "All $placed reserved regions are placed correctly in /proc/iomem (no-map outside System RAM, mapped regions reserved inside it)"
fi

test_result_finish
