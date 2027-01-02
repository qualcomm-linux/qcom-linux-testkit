#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Physical memory map helpers: /proc/iomem parsing, the kernel's boot record
# of device-tree reserved-memory regions (drivers/of/of_reserved_mem.c) and
# address range set operations. Addresses are handled as decimal numbers,
# exact below 2^53, which covers the physical address space of current arm64
# SoCs. Source after functestlib.sh.

# MEMMAP_FAULT_MODULES: kernel paths and symbols that attribute a fault to
# the memory map, CMA, DMA-BUF heap, page allocator and reclaim code the
# memory suites exercise, including memory-safety reports (KASAN, KFENCE).
# Faults elsewhere, for example a display vblank WARNING, are reported but
# not counted against them by kernel_fault_report. Driver DMA mapping
# through the IOMMU is left out: every driver's stack passes through it.
# shellcheck disable=SC2034
MEMMAP_FAULT_MODULES='(^|[^a-z])mm/|cma_|cma:|dma[-_]?buf|dma[-_]?heap|system_heap|alloc_contig|alloc_pages|page_alloc|get_page_from_freelist|rmqueue|free_pcppages|free_unref|free_frozen|__free_pages|folio_alloc|bad page|migrate_pages|migrate_folio|compaction|kcompactd|oom_|out of memory|vmalloc|memblock|reserved_mem|of_reserved|swiotlb|memremap|kmem_cache|kmalloc|kfree|slab|slub|shrink_|zswap|zram|exit_mmap|zap_pte|kasan|kfence'

# iomem_entries <iomem-file>
# Print one "<depth>|<start>|<end>|<name>" line per /proc/iomem entry, with
# decimal inclusive bounds and the nesting depth (0 for top-level entries,
# from the two-space indentation the kernel prints per level).
iomem_entries() {
    [ -r "$1" ] || return 1
    awk '
        function hexval(h,   i, v) {
            h = tolower(h)
            v = 0
            for (i = 1; i <= length(h); i++)
                v = v * 16 + index("0123456789abcdef", substr(h, i, 1)) - 1
            return v
        }
        {
            line = $0
            match(line, /^ */)
            depth = int(RLENGTH / 2)
            line = substr(line, RLENGTH + 1)
            sep = index(line, " : ")
            if (!sep) next
            range = substr(line, 1, sep - 1)
            name = substr(line, sep + 3)
            dash = index(range, "-")
            if (!dash) next
            printf "%d|%.0f|%.0f|%s\n", depth, hexval(substr(range, 1, dash - 1)), hexval(substr(range, dash + 1)), name
        }
    ' "$1"
}

# iomem_addresses_visible <iomem-file>
# Return 0 when /proc/iomem shows real addresses. The kernel prints every
# range as zero to readers without CAP_SYS_ADMIN.
iomem_addresses_visible() {
    [ -r "$1" ] || return 1
    grep -Eq '^ *[0-9a-fA-F]*[1-9a-fA-F][0-9a-fA-F]*-' "$1"
}

# iomem_ranges <entries-file> <name> [min-depth]
# From iomem_entries output, print "<start> <end>" for every entry named
# exactly <name> at <min-depth> (default 0) or deeper. Top-level "System RAM"
# is the memory Linux maps; nested "reserved" entries are the memblock
# reservations arm64 records inside it.
iomem_ranges() {
    [ -r "$1" ] || return 1
    awk -F'|' -v want="$2" -v mind="${3:-0}" '$4 == want && $1 >= mind { print $2, $3 }' "$1"
}

# rmem_boot_regions <kernel-log>
# Print "<name>|<start>|<end>|<nomap|map>|<reusable|non-reusable>" for every
# region the kernel reserved for a device-tree reserved-memory node, from the
# "OF: reserved mem: <base>..<end> (<KiB>) <map> <reuse> <name>" boot line
# that fdt_init_reserved_mem_node() prints for static and dynamic regions.
rmem_boot_regions() {
    [ -r "$1" ] || return 1
    sed -n 's/.*OF: reserved mem: 0x\([0-9a-fA-F]*\)\.\.0x\([0-9a-fA-F]*\) ([0-9]* KiB) \([a-z]*\) \([a-z-]*\) \(.*\)$/\5|\1|\2|\3|\4/p' "$1" |
        awk -F'|' '
            function hexval(h,   i, v) {
                h = tolower(h)
                v = 0
                for (i = 1; i <= length(h); i++)
                    v = v * 16 + index("0123456789abcdef", substr(h, i, 1)) - 1
                return v
            }
            { sub(/[ \r]+$/, "", $1); printf "%s|%.0f|%.0f|%s|%s\n", $1, hexval($2), hexval($3), $4, $5 }
        '
}

# rmem_boot_initialized <kernel-log>
# Print "<name>|<compatible>" for every reserved-memory region a reserved
# memory driver (such as shared-dma-pool or restricted-dma-pool) initialized.
rmem_boot_initialized() {
    [ -r "$1" ] || return 1
    sed -n 's/.*OF: reserved mem: initialized node \(.*\), compatible id \(.*\)$/\1|\2/p' "$1" | sed 's/[ \r]*$//'
}

# rmem_boot_errors <kernel-log>
# Print the kernel messages of drivers/of/of_reserved_mem.c and the DMA pool
# setup that mean a reserved-memory node was ignored, not reserved, released
# or overlaps another region.
rmem_boot_errors() {
    [ -r "$1" ] || return 1
    grep -E 'Reserved memory: (failed to reserve memory|unsupported node format|incorrect alignment of CMA region|unable to setup CMA region)|OF: reserved mem: (failed to allocate memory for node|node .* compatible matching fail|not enough space for all defined regions|too many defined dynamic regions|invalid (size|alignment) property|OVERLAP DETECTED)|overlaps with .* \(0x' "$1"
}

# range_list_covers <ranges-file> <start> <end>
# Return 0 when the union of the "<start> <end>" lines (decimal, inclusive)
# in <ranges-file> covers every address from <start> to <end>.
range_list_covers() {
    [ -r "$1" ] || return 1
    sort -n "$1" | awk -v s="$2" -v e="$3" '
        BEGIN { next_needed = s + 0; done = 0 }
        !done && $1 <= next_needed && $2 >= next_needed {
            next_needed = $2 + 1
            if (next_needed > e + 0) done = 1
        }
        END { exit !done }
    '
}

# range_list_overlap <ranges-file> <start> <end>
# Print the first "<start> <end>" line of <ranges-file> that shares an
# address with <start>..<end> (inclusive) and return 0, or return 1.
range_list_overlap() {
    [ -r "$1" ] || return 1
    awk -v s="$2" -v e="$3" '$1 <= e + 0 && $2 >= s + 0 { print; found = 1; exit } END { exit !found }' "$1"
}

# range_list_overlapping_pairs <named-ranges-file>
# For "<name> <start> <end>" lines, print "<name> <start> <end> <name> <start>
# <end>" for each pair of entries that share an address, comparing each entry
# with the ones that start before it ends. Returns 0 when a pair is found.
range_list_overlapping_pairs() {
    [ -r "$1" ] || return 1
    sort -k2,2n -k3,3n "$1" | awk '
        {
            for (i = 1; i <= n; i++)
                if (e[i] >= $2 + 0) {
                    print nm[i], s[i], e[i], $1, $2, $3
                    found = 1
                }
            n++; nm[n] = $1; s[n] = $2; e[n] = $3
        }
        END { exit !found }
    '
}

# range_list_format <start-size-file>
# Print "<start> <size>" lines (decimal, as dt_reg_ranges prints them) as one
# comma-separated "0x<start>..0x<end>" list for messages.
range_list_format() {
    [ -r "$1" ] || return 1
    awk '
        function hx(v,   s, d) {
            s = ""
            do {
                d = v % 16
                s = substr("0123456789abcdef", d + 1, 1) s
                v = (v - d) / 16
            } while (v > 0)
            return "0x" s
        }
        { out = out sep hx($1) ".." hx($1 + $2 - 1); sep = "," }
        END { print out }
    ' "$1"
}

# memmap_hex <decimal>
# Print a decimal address as 0x-prefixed hexadecimal for messages.
memmap_hex() {
    printf '0x%x\n' "$1" 2>/dev/null || printf '%s\n' "$1"
}

# memmap_ranges_hex <ranges-file>
# Print "<start>..<end> <size> kB [rest]" in hex for each decimal
# "<start> <end> [rest]" line, for console evidence. Shell printf keeps
# 64-bit addresses that awk %x can truncate.
memmap_ranges_hex() {
    while read -r mrh_start mrh_end mrh_rest; do
        [ -n "$mrh_end" ] || continue
        printf '0x%x..0x%x %s kB%s\n' "$mrh_start" "$mrh_end" $(((mrh_end - mrh_start + 1) / 1024)) \
            "${mrh_rest:+ $mrh_rest}" 2>/dev/null || printf '%s %s %s\n' "$mrh_start" "$mrh_end" "$mrh_rest"
    done <"$1"
}


# memmap_regions_log <regions-file> <label> [max-lines]
# Log the regions of memmap_collect_regions as "[label] <name>
# <start>..<end> <size> kB <map|nomap> <reusable|non-reusable>" in hex, at
# most [max-lines] (default 80) with a note of the omitted count.
memmap_regions_log() {
    mrl_max=${3:-80}
    mrl_n=0
    while read -r mrl_name mrl_start mrl_end mrl_map mrl_reuse; do
        mrl_n=$((mrl_n + 1))
        [ "$mrl_n" -le "$mrl_max" ] || continue
        log_info "[$2] $mrl_name $(memmap_hex "$mrl_start")..$(memmap_hex "$mrl_end") $(((mrl_end - mrl_start + 1) / 1024)) kB $mrl_map $mrl_reuse"
    done <"$1"
    [ "$mrl_n" -le "$mrl_max" ] || log_info "[$2] ... $((mrl_n - mrl_max)) of $mrl_n regions omitted, see $1"
    return 0
}

# memmap_iomem_capture <out-dir>
# Save /proc/iomem under <out-dir> and derive iomem-entries.txt,
# system-ram.ranges and ram-reserved.ranges (nested reservations).
# Returns 1 when /proc/iomem is unreadable, 2 when it hides addresses.
memmap_iomem_capture() {
    mic_dir="$1"
    mkdir -p "$mic_dir" || return 1
    cat /proc/iomem >"$mic_dir/iomem.txt" 2>/dev/null || return 1
    iomem_addresses_visible "$mic_dir/iomem.txt" || return 2
    iomem_entries "$mic_dir/iomem.txt" >"$mic_dir/iomem-entries.txt"
    iomem_ranges "$mic_dir/iomem-entries.txt" "System RAM" | sort -n >"$mic_dir/system-ram.ranges"
    iomem_ranges "$mic_dir/iomem-entries.txt" reserved 1 | sort -n >"$mic_dir/ram-reserved.ranges"
    [ -s "$mic_dir/system-ram.ranges" ]
}

# memmap_collect_regions <dt-root> <boot-regions-file> <out-file>
# Write "<name> <start> <end> <map|nomap> <reusable|non-reusable>" for every
# enabled reserved-memory node: the first reg entry of static nodes, and the
# boot record of dynamic (size) nodes when <boot-regions-file> has one.
# Returns 1 when the device tree has no enabled reserved-memory node.
memmap_collect_regions() {
    mcr_root="$1"
    mcr_boot="$2"
    mcr_out="$3"
    : >"$mcr_out"
    mcr_nodes=$(dt_list_enabled_reserved_memory_nodes "$mcr_root") || return 1
    for mcr_node in $mcr_nodes; do
        mcr_name=${mcr_node##*/}
        mcr_map=map
        dt_node_has_property "$mcr_node" no-map && mcr_map=nomap
        mcr_reuse=non-reusable
        dt_node_has_property "$mcr_node" reusable && mcr_reuse=reusable
        if [ -e "$mcr_node/reg" ]; then
            dt_reg_ranges "$mcr_node" 2>/dev/null | awk -v n="$mcr_name" -v m="$mcr_map" -v r="$mcr_reuse" '
                NR == 1 && $2 != 0 { printf "%s %.0f %.0f %s %s\n", n, $1, $1 + $2 - 1, m, r }
            ' >>"$mcr_out"
        elif [ -e "$mcr_node/size" ] && [ -r "$mcr_boot" ]; then
            awk -F'|' -v n="$mcr_name" '$1 == n { printf "%s %.0f %.0f %s %s\n", $1, $2, $3, $4, $5; exit }' "$mcr_boot" >>"$mcr_out"
        fi
    done
    [ -s "$mcr_out" ]
}

# memmap_check_regions <regions-file> <system-ram.ranges> <ram-reserved.ranges>
# Check the regions from memmap_collect_regions against a /proc/iomem capture:
# no overlap between regions, no-map regions outside System RAM, mapped
# regions inside System RAM and fully covered by nested reserved entries.
# Prints one line per violation and returns 1 when there is any.
memmap_check_regions() {
    mck_bad=0
    awk '{ print $1, $2, $3 }' "$1" >"$1.named"
    range_list_overlapping_pairs "$1.named" >"$1.pairs" && {
        while read -r a_n a_s a_e b_n b_s b_e; do
            printf 'regions %s (%s..%s) and %s (%s..%s) overlap\n' "$a_n" "$(memmap_hex "$a_s")" "$(memmap_hex "$a_e")" "$b_n" "$(memmap_hex "$b_s")" "$(memmap_hex "$b_e")"
            mck_bad=1
        done <"$1.pairs"
    }
    while read -r p_name p_start p_end p_map _p_reuse; do
        if [ "$p_map" = "nomap" ]; then
            if mck_hit=$(range_list_overlap "$2" "$p_start" "$p_end"); then
                printf 'no-map region %s (%s..%s) overlaps System RAM %s..%s\n' "$p_name" "$(memmap_hex "$p_start")" "$(memmap_hex "$p_end")" "$(memmap_hex "${mck_hit% *}")" "$(memmap_hex "${mck_hit#* }")"
                mck_bad=1
            fi
        elif ! range_list_covers "$2" "$p_start" "$p_end"; then
            printf 'mapped region %s (%s..%s) is not inside System RAM\n' "$p_name" "$(memmap_hex "$p_start")" "$(memmap_hex "$p_end")"
            mck_bad=1
        elif ! range_list_covers "$3" "$p_start" "$p_end"; then
            printf 'mapped region %s (%s..%s) is not fully reserved in /proc/iomem\n' "$p_name" "$(memmap_hex "$p_start")" "$(memmap_hex "$p_end")"
            mck_bad=1
        fi
    done <"$1"
    rm -f "$1.named" "$1.pairs"
    [ "$mck_bad" -eq 0 ]
}

# memmap_cma_snapshot <out-file>
# Write "<name> <base_pfn> <count> <used>" for every CMA area in debugfs.
# Returns 1 when debugfs exposes no CMA area.
memmap_cma_snapshot() {
    : >"$1"
    for mcs_dir in /sys/kernel/debug/cma/*; do
        if [ ! -r "$mcs_dir/base_pfn" ] || [ ! -r "$mcs_dir/count" ]; then
            continue
        fi
        mcs_used=0
        [ -r "$mcs_dir/used" ] && mcs_used=$(cat "$mcs_dir/used")
        printf '%s %s %s %s\n' "${mcs_dir##*/}" "$(cat "$mcs_dir/base_pfn")" "$(cat "$mcs_dir/count")" "$mcs_used" >>"$1"
    done
    [ -s "$1" ]
}

# memmap_cma_compare <baseline-snapshot> <current-snapshot>
# Print a line per CMA area whose base or size changed or vanished, or whose
# used page count exceeds its size. Returns 1 when there is any.
memmap_cma_compare() {
    awk '
        NR == FNR { base[$1] = $2; cnt[$1] = $3; next }
        { seen[$1] = 1 }
        ($1 in base) && ($2 != base[$1] || $3 != cnt[$1]) {
            printf "CMA area %s moved or resized (base_pfn %s count %s, was %s %s)\n", $1, $2, $3, base[$1], cnt[$1]; bad = 1
        }
        $4 + 0 > $3 + 0 { printf "CMA area %s uses %s pages of %s\n", $1, $4, $3; bad = 1 }
        END {
            for (n in base) if (!(n in seen)) { printf "CMA area %s disappeared\n", n; bad = 1 }
            exit bad
        }
    ' "$1" "$2"
}

# memmap_load_regions <out-dir> <dt-root>
# Capture the boot log, parse the kernel's reserved-memory records and build
# <out-dir>/regions.txt with memmap_collect_regions. The boot log may be
# unavailable, then only static (reg) regions are listed.
# Returns 1 when no region could be collected.
memmap_load_regions() {
    mlr_dir="$1"
    mkdir -p "$mlr_dir" || return 1
    : >"$mlr_dir/boot-regions.txt"
    if kernel_boot_log_capture "$mlr_dir/boot-kernel.log"; then
        rmem_boot_regions "$mlr_dir/boot-kernel.log" >"$mlr_dir/boot-regions.txt" 2>/dev/null || :
    fi
    memmap_collect_regions "$2" "$mlr_dir/boot-regions.txt" "$mlr_dir/regions.txt"
}

# memmap_lines_changed <reference-file> <current-file>
# Print "- <line>" for each line only in <reference-file> and "+ <line>" for
# each line only in <current-file>.
memmap_lines_changed() {
    awk 'NR == FNR { ref[$0] = 1; next }
        { cur[$0] = 1 }
        END {
            for (k in ref) if (!(k in cur)) print "- " k
            for (k in cur) if (!(k in ref)) print "+ " k
        }' "$1" "$2" 2>/dev/null
}

# memmap_ranges_changed <baseline-ranges> <current-ranges> [max]
# Print, on one line for messages, the "<start> <end>" ranges only in the
# baseline ("-0x..-0x..") and only in the current capture ("+0x..-0x.."),
# in hex, at most [max] (default 8) with the count of the rest.
memmap_ranges_changed() {
    memmap_lines_changed "$1" "$2" | sort -k2,2n >"$2.changed" 2>/dev/null
    mrc_out=""
    mrc_n=0
    while read -r mrc_sign mrc_start mrc_end; do
        [ -n "$mrc_end" ] || continue
        mrc_n=$((mrc_n + 1))
        [ "$mrc_n" -le "${3:-8}" ] || continue
        mrc_out="$mrc_out${mrc_out:+, }$mrc_sign$(memmap_hex "$mrc_start")..$(memmap_hex "$mrc_end")"
    done <"$2.changed"
    [ "$mrc_n" -le "${3:-8}" ] || mrc_out="$mrc_out, and $((mrc_n - ${3:-8})) more"
    printf '%s\n' "${mrc_out:-no range differs (order or format change)}"
}

# memmap_check_cycle <base-dir> <cycle-dir> <label>
# Capture /proc/iomem and the CMA areas into <cycle-dir> and compare them
# with the baseline in <base-dir> (iomem.txt-derived ranges, regions.txt,
# cma.txt): region placement rules, unchanged System RAM and reserved ranges,
# unchanged and not over-used CMA areas, constant CmaTotal.
# Prints one line per violation and returns 1 when there is any.
memmap_check_cycle() {
    mcc_bad=0
    memmap_iomem_capture "$2" || {
        printf '%s: /proc/iomem unreadable or empty\n' "$3"
        return 1
    }
    memmap_check_regions "$1/regions.txt" "$2/system-ram.ranges" "$2/ram-reserved.ranges" >"$2/violations.txt" || mcc_bad=1
    cmp -s "$1/system-ram.ranges" "$2/system-ram.ranges" || {
        printf 'System RAM ranges changed since the baseline: %s\n' "$(memmap_ranges_changed "$1/system-ram.ranges" "$2/system-ram.ranges")" >>"$2/violations.txt"
        mcc_bad=1
    }
    cmp -s "$1/ram-reserved.ranges" "$2/ram-reserved.ranges" || {
        printf 'reserved ranges inside System RAM changed since the baseline: %s\n' "$(memmap_ranges_changed "$1/ram-reserved.ranges" "$2/ram-reserved.ranges")" >>"$2/violations.txt"
        mcc_bad=1
    }
    if [ -s "$1/cma.txt" ]; then
        memmap_cma_snapshot "$2/cma.txt" || : >"$2/cma.txt"
        memmap_cma_compare "$1/cma.txt" "$2/cma.txt" >>"$2/violations.txt" || mcc_bad=1
    fi
    mcc_cma=$(meminfo_kb CmaTotal 2>/dev/null || printf 'none')
    [ "$mcc_cma" = "$(cat "$1/cmatotal.txt" 2>/dev/null)" ] || {
        printf 'CmaTotal is %s kB, baseline %s kB\n' "$mcc_cma" "$(cat "$1/cmatotal.txt" 2>/dev/null)" >>"$2/violations.txt"
        mcc_bad=1
    }
    awk -v l="$3" '{ print l ": " $0 }' "$2/violations.txt"
    [ "$mcc_bad" -eq 0 ]
}

# memmap_baseline <out-dir>
# Record the reference state for memmap_check_cycle from the current system:
# ranges, CMA areas and CmaTotal. Regions.txt must exist (memmap_load_regions).
# Returns 1 when /proc/iomem cannot be captured, 2 when the baseline itself
# violates the placement rules (violations are printed).
memmap_baseline() {
    memmap_iomem_capture "$1" || return 1
    memmap_cma_snapshot "$1/cma.txt" || : >"$1/cma.txt"
    meminfo_kb CmaTotal >"$1/cmatotal.txt" 2>/dev/null || printf 'none\n' >"$1/cmatotal.txt"
    memmap_check_regions "$1/regions.txt" "$1/system-ram.ranges" "$1/ram-reserved.ranges" || return 2
    return 0
}

# memmap_baseline_log <base-dir>
# Log the baseline of memmap_baseline on the console: the reserved regions
# checked, the System RAM ranges, the reserved ranges inside System RAM and
# the CMA areas, each bounded.
memmap_baseline_log() {
    log_info "[BASELINE] $(wc -l <"$1/regions.txt" | tr -d ' ') reserved regions, $(wc -l <"$1/system-ram.ranges" | tr -d ' ') System RAM ranges, $(wc -l <"$1/ram-reserved.ranges" | tr -d ' ') reserved ranges inside System RAM, CmaTotal $(cat "$1/cmatotal.txt" 2>/dev/null) kB"
    memmap_regions_log "$1/regions.txt" region 80
    memmap_ranges_hex "$1/system-ram.ranges" >"$1/system-ram-hex.txt"
    log_file_with_label system-ram "$1/system-ram-hex.txt" 40
    memmap_ranges_hex "$1/ram-reserved.ranges" >"$1/ram-reserved-hex.txt"
    log_file_with_label ram-reserved "$1/ram-reserved-hex.txt" 60
    [ -s "$1/cma.txt" ] && log_info "[cma-area] columns: name base_pfn count used"
    log_file_with_label cma-area "$1/cma.txt" 20
    return 0
}

# memmap_iomem_readers_start <work-dir> <readers> <reference-file>
# Start <readers> concurrent loops that read /proc/iomem until
# memmap_iomem_readers_stop and compare its System RAM and reserved lines
# with <reference-file> (the same lines of a baseline read). Each reader
# writes "reads=N mismatches=M" to <work-dir>/reader-<n>.res and keeps its
# first differing read as reader-<n>.diff. Logs one "[RUN] iomem-reader <n>"
# line per reader. Sets MEMMAP_READER_PIDS.
memmap_iomem_readers_start() {
    MEMMAP_READER_DIR="$1"
    MEMMAP_READER_PIDS=""
    mkdir -p "$MEMMAP_READER_DIR" || return 1
    cp "$3" "$MEMMAP_READER_DIR/reference" 2>/dev/null || :
    mirs_i=1
    while [ "$mirs_i" -le "$2" ]; do
        (
            mirs_reads=0
            mirs_bad=0
            while [ ! -e "$MEMMAP_READER_DIR/stop" ]; do
                grep -E 'System RAM|reserved' /proc/iomem >"$MEMMAP_READER_DIR/reader-$mirs_i.cur" 2>/dev/null
                mirs_reads=$((mirs_reads + 1))
                if ! cmp -s "$3" "$MEMMAP_READER_DIR/reader-$mirs_i.cur"; then
                    [ "$mirs_bad" -eq 0 ] && cp "$MEMMAP_READER_DIR/reader-$mirs_i.cur" "$MEMMAP_READER_DIR/reader-$mirs_i.diff"
                    mirs_bad=$((mirs_bad + 1))
                fi
            done
            rm -f "$MEMMAP_READER_DIR/reader-$mirs_i.cur"
            printf 'reads=%s mismatches=%s\n' "$mirs_reads" "$mirs_bad" >"$MEMMAP_READER_DIR/reader-$mirs_i.res"
        ) &
        MEMMAP_READER_PIDS="$MEMMAP_READER_PIDS $!"
        log_info "[RUN] iomem-reader $mirs_i pid=$!: until $MEMMAP_READER_DIR/stop exists, grep -E 'System RAM|reserved' /proc/iomem and cmp with $3"
        mirs_i=$((mirs_i + 1))
    done
    return 0
}

# memmap_iomem_readers_stop <timeout-seconds>
# Stop the readers of memmap_iomem_readers_start and print one line per
# reader that saw a changed map (with the first lines of its first differing
# read against the reference), read nothing or did not exit. Sets
# MEMMAP_READER_TOTAL to the reads of all readers. Returns 1 when any line
# was printed.
memmap_iomem_readers_stop() {
    MEMMAP_READER_TOTAL=0
    [ -n "${MEMMAP_READER_PIDS:-}" ] || return 0
    : >"$MEMMAP_READER_DIR/stop"
    # shellcheck disable=SC2086 # One word per pid.
    wait_pids_bounded "$1" "$MEMMAP_READER_DIR/exit-status" $MEMMAP_READER_PIDS
    MEMMAP_READER_PIDS=""
    mirt_bad=0
    mirt_i=0
    while read -r _mirt_pid mirt_rc; do
        mirt_i=$((mirt_i + 1))
        mirt_res=$(cat "$MEMMAP_READER_DIR/reader-$mirt_i.res" 2>/dev/null)
        case "$mirt_rc:$mirt_res" in
            "0:reads="[1-9]*" mismatches=0")
                mirt_n=${mirt_res#reads=}
                MEMMAP_READER_TOTAL=$((MEMMAP_READER_TOTAL + ${mirt_n%% *}))
                ;;
            *)
                mirt_diff=""
                if [ -r "$MEMMAP_READER_DIR/reader-$mirt_i.diff" ] && [ -r "$MEMMAP_READER_DIR/reference" ]; then
                    mirt_diff=$(memmap_lines_changed "$MEMMAP_READER_DIR/reference" "$MEMMAP_READER_DIR/reader-$mirt_i.diff" |
                        head -n 6 | tr '\n' ';')
                fi
                printf 'reader %s: exit %s, %s%s\n' "$mirt_i" "$mirt_rc" "${mirt_res:-no result}" \
                    "${mirt_diff:+, first differing read (- only in the reference, + only in the read): $mirt_diff}"
                mirt_bad=1
                ;;
        esac
    done <"$MEMMAP_READER_DIR/exit-status"
    [ "$mirt_bad" -eq 0 ]
}

# memmap_cma_boot_areas <kernel-log>
# Print "<start> <end> <default|dt>" (decimal, inclusive) for every CMA area
# the kernel reported at boot: the default area from mm/cma.c ("cma: Reserved
# <N> MiB at <base>") and each device-tree pool from kernel/dma/contiguous.c
# ("Reserved memory: created CMA memory pool at <base>, size <N> MiB").
# Returns 1 when the log has no such line.
memmap_cma_boot_areas() {
    [ -r "$1" ] || return 1
    sed -n \
        -e 's/.*cma: Reserved \([0-9]*\) MiB at 0x\([0-9a-fA-F]*\).*/\2 \1 default/p' \
        -e 's/.*Reserved memory: created CMA memory pool at 0x\([0-9a-fA-F]*\), size \([0-9]*\) MiB.*/\1 \2 dt/p' "$1" |
        awk '
            function hexval(h,   i, v) {
                h = tolower(h)
                v = 0
                for (i = 1; i <= length(h); i++)
                    v = v * 16 + index("0123456789abcdef", substr(h, i, 1)) - 1
                return v
            }
            { s = hexval($1); printf "%.0f %.0f %s\n", s, s + $2 * 1048576 - 1, $3; n++ }
            END { exit !n }
        '
}

# memmap_iomem_reference <out-file>
# Save the System RAM and reserved lines of /proc/iomem, the reference that
# memmap_iomem_readers_start compares every read with.
memmap_iomem_reference() {
    grep -E 'System RAM|reserved' /proc/iomem >"$1" 2>/dev/null && [ -s "$1" ]
}

# memmap_load_start <work-dir> <workers> <mb-per-worker> <hold-seconds> <python> <cma-heap> <cma-bytes> <cma-clients> <readers> <iomem-reference>
# Start the concurrent load of the reserved-memory suites together:
# <workers> anonymous memory clients (mem_pressure_start with <python>,
# re-verifying their pages every 5 s), <cma-clients> allocators cycling <cma-bytes> buffers on
# <cma-heap> (dmabuf_cycle_clients_start, skipped when <cma-heap> is empty or
# <cma-clients> is 0) and <readers> /proc/iomem readers
# (memmap_iomem_readers_start). Needs lib_dmabuf.sh. Returns 2 when the
# memory client cannot run (MEM_PRESSURE_START_ERROR names the missing
# interpreter or script), 1 when a client set cannot start.
memmap_load_start() {
    mls_dir="$1"
    MEMMAP_LOAD_DIR="$1"
    MEM_PRESSURE_START_ERROR=""
    rm -rf "$mls_dir"
    mkdir -p "$mls_dir" || return 1
    mem_pressure_start "$mls_dir/memory" "$2" "$3" "$4" 5 "$5" || return $?
    if [ -n "$6" ] && [ "$8" -gt 0 ]; then
        dmabuf_cycle_clients_start "$mls_dir/cma" "$5" "$6" "$7" "$8" || return 1
    else
        DMABUF_CYCLE_PIDS=""
    fi
    if [ "$9" -gt 0 ]; then
        memmap_iomem_readers_start "$mls_dir/iomem" "$9" "${10}" || return 1
    else
        MEMMAP_READER_PIDS=""
    fi
    return 0
}

# memmap_load_alive
# Return 0 while every memory client and CMA allocator of memmap_load_start
# still runs. Prints the first set that lost a process.
memmap_load_alive() {
    mem_pressure_alive || {
        printf 'a memory client exited while the load was held\n'
        return 1
    }
    for mla_pid in ${DMABUF_CYCLE_PIDS:-}; do
        kill -0 "$mla_pid" 2>/dev/null || {
            printf 'a CMA allocator exited while the load was held\n'
            return 1
        }
    done
    return 0
}

# memmap_load_stop <timeout-seconds>
# Stop everything memmap_load_start started and print one line per client
# that failed: a memory client whose pages changed or that was killed, a CMA
# allocator that saw a failed or corrupted cycle or completed none, and a
# /proc/iomem reader that saw a changed map. Sets MEMMAP_LOAD_CMA_CYCLES
# and MEMMAP_LOAD_IOMEM_READS. Returns 1 when any line was printed. Safe to
# call when nothing runs.
memmap_load_stop() {
    mlt_bad=0
    MEMMAP_LOAD_CMA_CYCLES=0
    MEMMAP_LOAD_IOMEM_READS=0
    mlt_dir=${MEM_PRESSURE_DIR:-}
    [ -n "$mlt_dir" ] || return 0
    # Called directly, never in a pipe: the waits must run in the shell that
    # started the clients.
    mem_pressure_stop "$1" >"$mlt_dir.memory-failures" || mlt_bad=1
    sed 's/^/memory /' "$mlt_dir.memory-failures"
    if [ -n "${DMABUF_CYCLE_PIDS:-}" ]; then
        dmabuf_cycle_clients_stop "$1" >"$mlt_dir.cma-failures" || mlt_bad=1
        sed 's/^/CMA /' "$mlt_dir.cma-failures"
        # shellcheck disable=SC2034 # Read by the calling suite.
        MEMMAP_LOAD_CMA_CYCLES=${DMABUF_CYCLE_TOTAL:-0}
    fi
    if [ -n "${MEMMAP_READER_PIDS:-}" ]; then
        memmap_iomem_readers_stop "$1" >"$mlt_dir.iomem-failures" || mlt_bad=1
        sed 's/^/iomem /' "$mlt_dir.iomem-failures"
        # shellcheck disable=SC2034 # Read by the calling suite.
        MEMMAP_LOAD_IOMEM_READS=${MEMMAP_READER_TOTAL:-0}
    fi
    [ "$mlt_bad" -eq 0 ]
}

# memmap_load_report
# Log every client's result from the last memmap_load_stop on the console:
# memory clients (mem_pressure_report), CMA allocators ("ok cycles=N" or
# the failure) and /proc/iomem readers ("reads=N mismatches=M").
memmap_load_report() {
    [ -n "${MEMMAP_LOAD_DIR:-}" ] || return 0
    mem_pressure_report
    for mlp_f in "$MEMMAP_LOAD_DIR"/cma/client-*.res "$MEMMAP_LOAD_DIR"/iomem/reader-*.res; do
        [ -r "$mlp_f" ] || continue
        mlp_kind=${mlp_f%/*}
        mlp_name=${mlp_f##*/}
        log_info "[${mlp_kind##*/}] ${mlp_name%.res}: $(cat "$mlp_f")"
    done
    return 0
}

# memmap_kernel_log_scan <kernel-log> <label> <mark> <select-ere> <count-ere> [benign-ere]
# Annotated verdict scan of a kernel log window (kernel_log_since output) for
# the memory suites. Matching is case-insensitive. A line is collected when
# it matches <select-ere> and <count-ere>; a collected line that also matches
# [benign-ere] is benign, every other collected line is counted. Logs the
# parameters (source, window start <mark> and KERNEL_LOG_SINCE_STATUS, lines
# read, the three patterns), each benign line as "benign(<matched text>)",
# each counted line as "counted(<matched text>)", bounded to 40 each, and the
# summary "collected=N benign=B counted=C". Writes the counted lines to
# <kernel-log>.counted and sets MEMMAP_SCAN_FIRST to the first of them.
# Returns 0 when a line was counted, 1 when none was.
memmap_kernel_log_scan() {
    MEMMAP_SCAN_FIRST=""
    mks_lines=$(awk 'END { print NR }' "$1" 2>/dev/null) || mks_lines=0
    log_info "[$2] scan: source=dmesg window=after mark '$3' (${KERNEL_LOG_SINCE_STATUS:-unknown}) lines_read=$mks_lines select='$4' count='$5' benign='${6:-none}'"
    awk -v sel="$4" -v cnt="$5" -v ben="${6:-}" -v out="$1.counted" -v ann="$1.annotated" '
        BEGIN { sel = tolower(sel); cnt = tolower(cnt); ben = tolower(ben); printf "" >out; printf "" >ann }
        {
            l = tolower($0)
            if (l !~ sel || !match(l, cnt)) next
            rule = substr($0, RSTART, RLENGTH)
            collected++
            if (ben != "" && match(l, ben)) {
                benign++
                if (benign <= 40) print "benign(" substr($0, RSTART, RLENGTH) ") " $0 >ann
                next
            }
            counted++
            print $0 >out
            if (counted <= 40) print "counted(" rule ") " $0 >ann
        }
        END {
            if (benign > 40) print "benign: " benign - 40 " more not shown" >ann
            if (counted > 40) print "counted: " counted - 40 " more not shown" >ann
            printf "summary: collected=%d benign=%d counted=%d\n", collected, benign, counted >ann
        }
    ' "$1" 2>/dev/null
    log_file_with_label_escaped "$2" "$1.annotated" 100
    [ -s "$1.counted" ] || return 1
    MEMMAP_SCAN_FIRST=$(head -n 1 "$1.counted" | cut -c1-200 | sed "s/<LAVA_/< LAVA_/g")
    return 0
}
