#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Physical memory map helpers: /proc/iomem parsing, the kernel's boot record
# of device-tree reserved-memory regions (drivers/of/of_reserved_mem.c) and
# address range set operations. Addresses are handled as decimal numbers,
# exact below 2^53, which covers the physical address space of current arm64
# SoCs. Source after functestlib.sh.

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
