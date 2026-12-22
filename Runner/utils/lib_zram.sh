#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Shared zram device lifecycle and accounting helpers.
#
# Suites only use zram devices they create through hot_add, so an existing
# system zram swap device is never reconfigured. Each device created here is
# recorded in ZRAM_OWNED_IDS and released by zram_release_owned, which suites
# call from their cleanup callback.
#
# The sysfs ABI is documented in Documentation/admin-guide/blockdev/zram.rst
# and Documentation/ABI/testing/sysfs-block-zram of the running kernel.

# shellcheck disable=SC2034 # ZRAM_* results are read by sourcing runners.
ZRAM_CONTROL_DIR="/sys/class/zram-control"
ZRAM_OWNED_IDS=""
ZRAM_MODULE_LOADED=0
ZRAM_REASON=""

# zram_prepare_control
# Make the zram hot_add control available, loading a modular driver if needed.
# Sets ZRAM_REASON. Sets ZRAM_MODULE_LOADED=1 when this call loaded zram.
# Returns: 0 ready, 2 zram not available in this kernel, 1 load or ABI failure.
zram_prepare_control() {
    ZRAM_REASON=""
    if [ ! -d "$ZRAM_CONTROL_DIR" ]; then
        zpc_state=$(kernel_config_state CONFIG_ZRAM 2>/dev/null || printf '%s\n' unknown)
        case "$zpc_state" in
            m|unknown)
                if command -v modprobe >/dev/null 2>&1 &&
                   modprobe zram num_devices=0 >/dev/null 2>&1; then
                    ZRAM_MODULE_LOADED=1
                    log_info "Loaded the zram module for this test"
                fi
                ;;
        esac
        if [ ! -d "$ZRAM_CONTROL_DIR" ]; then
            case "$zpc_state" in
                y)
                    ZRAM_REASON="CONFIG_ZRAM=y but $ZRAM_CONTROL_DIR is missing, the zram driver did not register"
                    return 1
                    ;;
                m)
                    ZRAM_REASON="CONFIG_ZRAM=m but the zram module could not be loaded, install the matching kernel modules"
                    return 1
                    ;;
                unknown)
                    ZRAM_REASON="zram is unavailable: $ZRAM_CONTROL_DIR is missing, modprobe zram failed and the kernel config is unreadable"
                    return 2
                    ;;
                *)
                    ZRAM_REASON="zram is not enabled in this kernel (CONFIG_ZRAM=$zpc_state), enable CONFIG_ZRAM to use compressed RAM block devices"
                    return 2
                    ;;
            esac
        fi
    fi
    if [ ! -r "$ZRAM_CONTROL_DIR/hot_add" ] || [ ! -w "$ZRAM_CONTROL_DIR/hot_remove" ]; then
        ZRAM_REASON="$ZRAM_CONTROL_DIR lacks readable hot_add or writable hot_remove, run as root on a kernel with zram hot add support"
        return 1
    fi
    return 0
}

# zram_hot_add
# Create a new zram device and print its numeric id. The id is recorded in
# ZRAM_OWNED_IDS for zram_release_owned. Callers must not run this in a
# command substitution, because the ownership record would be lost; the id is
# returned in ZRAM_NEW_ID instead.
# Returns: 0 on success, 1 when the kernel refused to add a device.
zram_hot_add() {
    ZRAM_NEW_ID=""
    zha_id=$(cat "$ZRAM_CONTROL_DIR/hot_add" 2>/dev/null) || return 1
    case "$zha_id" in
        ''|*[!0-9]*)
            return 1
            ;;
    esac
    ZRAM_OWNED_IDS="$ZRAM_OWNED_IDS $zha_id"
    ZRAM_NEW_ID=$zha_id
    return 0
}

# zram_sysfs <id>
# Print the sysfs block directory of a zram device.
zram_sysfs() {
    printf '/sys/block/zram%s\n' "$1"
}

# zram_algorithms <id>
# Print the compression algorithms the device offers, one per line, without
# the brackets that mark the current selection.
zram_algorithms() {
    tr ' ' '\n' <"$(zram_sysfs "$1")/comp_algorithm" 2>/dev/null |
        sed 's/^\[//; s/\]$//' |
        awk 'NF { print $1 }'
}

# zram_current_algorithm <id>
# Print the algorithm shown in brackets in comp_algorithm.
zram_current_algorithm() {
    tr ' ' '\n' <"$(zram_sysfs "$1")/comp_algorithm" 2>/dev/null |
        sed -n 's/^\[\(.*\)\]$/\1/p'
}

# zram_init <id> <algorithm> <disksize-bytes>
# Select the compression algorithm and initialize the device size.
# Sets ZRAM_REASON on failure. Returns 0 when initstate reports 1.
zram_init() {
    zi_dir=$(zram_sysfs "$1")
    ZRAM_REASON=""
    if ! printf '%s\n' "$2" >"$zi_dir/comp_algorithm" 2>/dev/null; then
        ZRAM_REASON="zram$1 rejected compression algorithm $2"
        return 1
    fi
    zi_cur=$(zram_current_algorithm "$1")
    if [ "$zi_cur" != "$2" ]; then
        ZRAM_REASON="zram$1 selected '$zi_cur' after writing algorithm $2"
        return 1
    fi
    if ! printf '%s\n' "$3" >"$zi_dir/disksize" 2>/dev/null; then
        ZRAM_REASON="zram$1 rejected disksize $3 bytes with algorithm $2"
        return 1
    fi
    zi_state=$(cat "$zi_dir/initstate" 2>/dev/null || true)
    if [ "$zi_state" != "1" ]; then
        ZRAM_REASON="zram$1 initstate is '$zi_state' after setting disksize"
        return 1
    fi
    zi_size=$(cat "$zi_dir/disksize" 2>/dev/null || true)
    if [ "$zi_size" != "$3" ]; then
        ZRAM_REASON="zram$1 disksize reads '$zi_size', expected $3"
        return 1
    fi
    return 0
}

# zram_reset <id>
# Reset a device, freeing its memory. Returns 0 when initstate reads 0 and
# no stored data remains.
zram_reset() {
    zr_dir=$(zram_sysfs "$1")
    [ -d "$zr_dir" ] || return 0
    printf '1\n' >"$zr_dir/reset" 2>/dev/null || return 1
    zr_state=$(cat "$zr_dir/initstate" 2>/dev/null || true)
    [ "$zr_state" = "0" ] || return 1
    zr_orig=$(zram_mm_stat_field "$1" orig_data_size 2>/dev/null || printf '0\n')
    [ "$zr_orig" = "0" ]
}

# zram_reset_wait <id> [seconds]
# Reset a zram device, waiting up to [seconds] (default 10) for transient
# openers to close it. udev opens a block device to probe it after a write
# is closed, and reset returns EBUSY while any opener remains.
zram_reset_wait() {
    zrw_left=${2:-10}
    if command -v udevadm >/dev/null 2>&1; then
        udevadm settle --timeout=5 >/dev/null 2>&1 || true
    fi
    while :; do
        zram_reset "$1" && return 0
        [ "$zrw_left" -gt 0 ] || return 1
        sleep 1
        zrw_left=$((zrw_left - 1))
    done
}

# zram_mm_stat_field <id> <field>
# Print one mm_stat field by its documented name.
zram_mm_stat_field() {
    awk -v want="$2" '
        BEGIN {
            split("orig_data_size compr_data_size mem_used_total mem_limit mem_used_max same_pages pages_compacted huge_pages huge_pages_since", n, " ")
            for (i = 1; i in n; i++) {
                idx[n[i]] = i
            }
        }
        NR == 1 {
            if (!(want in idx) || NF < idx[want]) {
                exit 1
            }
            print $idx[want]
            found = 1
        }
        END {
            exit !found
        }
    ' "$(zram_sysfs "$1")/mm_stat" 2>/dev/null
}

# zram_io_stat_field <id> <failed_reads|failed_writes|notify_free>
# Print one io_stat counter.
zram_io_stat_field() {
    case "$2" in
        failed_reads) zisf_col=1 ;;
        failed_writes) zisf_col=2 ;;
        notify_free) zisf_col=4 ;;
        *) return 1 ;;
    esac
    awk -v c="$zisf_col" 'NR == 1 && NF >= c { print $c; found = 1 } END { exit !found }' \
        "$(zram_sysfs "$1")/io_stat" 2>/dev/null
}

# zram_block_sectors <id> <read|write>
# Print the sectors read or written according to the block layer stat file.
zram_block_sectors() {
    case "$2" in
        read) zbs_col=3 ;;
        write) zbs_col=7 ;;
        *) return 1 ;;
    esac
    awk -v c="$zbs_col" 'NR == 1 && NF >= c { print $c; found = 1 } END { exit !found }' \
        "$(zram_sysfs "$1")/stat" 2>/dev/null
}

# zram_log_stats <id> <label>
# Log mm_stat and io_stat of a device for the run evidence.
zram_log_stats() {
    zls_dir=$(zram_sysfs "$1")
    log_info "[zram$1 $2] mm_stat: $(cat "$zls_dir/mm_stat" 2>/dev/null || printf 'unreadable')"
    log_info "[zram$1 $2] io_stat: $(cat "$zls_dir/io_stat" 2>/dev/null || printf 'unreadable')"
}

# zram_pid_descends_from <pid> <ancestor-pid>
# Return 0 when <pid> is <ancestor-pid> or one of its descendants, following
# the parent links in /proc/<pid>/stat.
zram_pid_descends_from() {
    zpd_pid=$1
    zpd_depth=0
    while [ -n "$zpd_pid" ] && [ "$zpd_pid" -gt 1 ] && [ "$zpd_depth" -lt 64 ]; do
        [ "$zpd_pid" = "$2" ] && return 0
        # The command name in field 2 may contain spaces, so parse after ")".
        zpd_pid=$(sed 's/.*) //' "/proc/$zpd_pid/stat" 2>/dev/null | awk '{ print $2 }')
        zpd_depth=$((zpd_depth + 1))
    done
    return 1
}

# zram_stop_test_users <id>
# Kill processes started by this test shell that still hold /dev/zram<id>
# open, such as dd children of an interrupted worker. Openers outside this
# test, such as udev probes, are left alone.
zram_stop_test_users() {
    zstu_dev="/dev/zram$1"
    for zstu_fd in /proc/[0-9]*/fd/*; do
        [ "$(readlink "$zstu_fd" 2>/dev/null)" = "$zstu_dev" ] || continue
        zstu_pid=${zstu_fd#/proc/}
        zstu_pid=${zstu_pid%%/*}
        [ "$zstu_pid" = "$$" ] && continue
        if zram_pid_descends_from "$zstu_pid" "$$"; then
            kill "$zstu_pid" 2>/dev/null || true
        fi
    done
    return 0
}

# zram_scan_kernel_faults <kernel-log> <output-file> [other-faults-file]
# Save to <output-file> the kernel messages that report a fault in the zram,
# swap or bio submission path during a test window:
# - the BUG/WARNING/Oops blocks whose header or stack names zram, zsmalloc,
#   zcomp, mm/swapfile.c, mm/page_io.c, the swap entry, swap-in and swapoff
#   functions, or submit_bio, bio_endio and blk-core (kernel_log_filter_faults);
# - the swap I/O and swap entry errors of mm/page_io.c and mm/swapfile.c:
#   "Write-error on swap-device", "Read-error on swap-device", "Write error
#   <N> on dio swapfile" and "Bad swap file/offset entry";
# - every other zram and zsmalloc line, except the routine device add,
#   remove, capacity change and "Adding <N>k swap" lines, "Modules linked
#   in:" lists and systemd unit messages about the system zram swap;
# - crash, oops, panic, hung task and lockup reports of any task.
# At v7.4 a WARN header ends with ", CPU#<n>: <comm>/<pid>"
# (kernel/panic.c __warn), so the header and stack are attributed without
# that suffix. A task name such as swapper/0 or kswapd0 does not blame zram.
# The saved lines are the original ones.
# Other WARNING headers, for example a softirq driver warning, a shrinker
# warning from kswapd or a blk-mq storage driver warning, go to
# [other-faults-file] so the caller can report them without blaming zram.
# Messages are matched case-sensitively, so "debug:" does not match "BUG:".
# Returns 0 when <output-file> is not empty, 1 when the log is clean.
zram_scan_kernel_faults() {
    zskf_stack='zram|zsmalloc|zs_(malloc|free|map|unmap|compact|obj)|zcomp|mm/swapfile\.c|mm/page_io\.c|swap_(read|write|entry|entries|free|range|cluster|put|dup|alloc|cache)|__swap_|swapin|swapoff|folio_alloc_swap|submit_bio|bio_endio|blk-core'
    awk '{ l = $0; if (index(l, "WARNING:")) sub(/, CPU#[0-9]+: .*$/, "", l); print l }' "$1" >"$2.attr" 2>/dev/null
    kernel_log_filter_faults "$2.attr" "$zskf_stack" >"$2.blocks" 2>/dev/null || true
    # Restore the original header lines of the attributed blocks.
    awk -v src="$1" '
        FILENAME == src {
            l = $0
            if (index(l, "WARNING:")) sub(/, CPU#[0-9]+: .*$/, "", l)
            if (!(l in raw)) raw[l] = $0
            next
        }
        { print (($0 in raw) ? raw[$0] : $0) }
    ' "$1" "$2.blocks" >"$2.lines" 2>/dev/null
    grep -E 'zram|zsmalloc|Write-error on swap-device|Read-error on swap-device|Write error -?[0-9]+ on dio swapfile|Bad swap (file|offset) entry|BUG:|Oops|Unable to handle kernel|Kernel panic|kernel BUG at|Internal error:|hung_task|blocked for more than|soft lockup|hard LOCKUP' \
        "$1" 2>/dev/null |
        grep -Ev 'zram[0-9]*: detected capacity change|Adding [0-9]+k swap|zram: Added device|zram: Removed device|systemd\[[0-9]+\]: |Modules linked in:' >>"$2.lines"
    # Fault blocks come first and stay whole. A zram frame or message they
    # already hold is not listed again.
    awk '!seen[$0]++' "$2.lines" >"$2" 2>/dev/null
    rm -f "$2.attr" "$2.blocks" "$2.lines"
    if [ -n "${3:-}" ]; then
        awk -v listed="$2" '
            FILENAME == listed { seen[$0] = 1; next }
            /WARNING:/ && !($0 in seen)
        ' "$2" "$1" >"$3" 2>/dev/null || true
    fi
    [ -s "$2" ]
}

# zram_release_owned
# Release every device created by zram_hot_add: swapoff, unmount, reset and
# hot_remove. Unloads the module only when this test loaded it. Safe to call
# more than once. Returns 1 when any owned device could not be released.
zram_release_owned() {
    zro_failed=0
    zro_left=""
    for zro_id in $ZRAM_OWNED_IDS; do
        zro_dev="/dev/zram$zro_id"
        if [ -r /proc/swaps ] &&
           awk -v d="$zro_dev" '$1 == d { f = 1 } END { exit !f }' /proc/swaps; then
            swapoff "$zro_dev" 2>/dev/null || {
                log_fail "Cannot swapoff test-owned $zro_dev"
                zro_failed=1
                zro_left="$zro_left $zro_id"
                continue
            }
        fi
        if [ -r /proc/mounts ]; then
            awk -v d="$zro_dev" '$1 == d { print $2 }' /proc/mounts |
                while IFS= read -r zro_mnt; do
                    umount "$zro_mnt" 2>/dev/null || true
                done
            if awk -v d="$zro_dev" '$1 == d { f = 1 } END { exit !f }' /proc/mounts; then
                log_fail "Test-owned $zro_dev is still mounted"
                zro_failed=1
                zro_left="$zro_left $zro_id"
                continue
            fi
        fi
        # Stop leftover test I/O, then allow a few seconds for transient
        # openers such as udev probes to close the device.
        zram_stop_test_users "$zro_id"
        if ! zram_reset_wait "$zro_id"; then
            log_fail "Cannot reset test-owned zram$zro_id, it is still open or holds data"
            zro_failed=1
            zro_left="$zro_left $zro_id"
            continue
        fi
        if [ -d "$(zram_sysfs "$zro_id")" ] &&
           ! printf '%s\n' "$zro_id" >"$ZRAM_CONTROL_DIR/hot_remove" 2>/dev/null; then
            log_fail "Cannot hot_remove test-owned zram$zro_id"
            zro_failed=1
            zro_left="$zro_left $zro_id"
            continue
        fi
    done
    ZRAM_OWNED_IDS=$zro_left
    if [ "$zro_failed" -eq 0 ] && [ "$ZRAM_MODULE_LOADED" -eq 1 ]; then
        if modprobe -r zram >/dev/null 2>&1; then
            ZRAM_MODULE_LOADED=0
        else
            log_warn "The zram module loaded by this test is still in use"
        fi
    fi
    return "$zro_failed"
}

# zram_write_dataset <file> <page-size> <compressible-pages> <zero-pages> <random-pages> [tag]
# Write a mixed dataset: compressible text pages first, then zero-filled
# pages, then incompressible random pages. The optional tag is embedded in
# every text record so datasets of concurrent writers differ. Returns 1 if the
# file does not have the requested size.
zram_write_dataset() {
    zwd_file=$1
    zwd_ps=$2
    : >"$zwd_file" || return 1
    if [ "$3" -gt 0 ]; then
        awk -v bytes="$(($2 * $3))" -v tag="${6:-zram}" '
            BEGIN {
                n = 0
                while (n < bytes) {
                    line = sprintf("%s testkit compressible record %010d abcdefghijklmnopqrstuvwxyz 0123456789\n", tag, n)
                    printf "%s", line
                    n += length(line)
                }
            }
        ' | head -c "$(($2 * $3))" >>"$zwd_file" || return 1
    fi
    if [ "$4" -gt 0 ]; then
        dd if=/dev/zero bs="$zwd_ps" count="$4" 2>/dev/null >>"$zwd_file" || return 1
    fi
    if [ "$5" -gt 0 ]; then
        dd if=/dev/urandom bs="$zwd_ps" count="$5" 2>/dev/null >>"$zwd_file" || return 1
    fi
    zwd_size=$(wc -c <"$zwd_file" | tr -d ' ')
    [ "$zwd_size" -eq $(($2 * ($3 + $4 + $5))) ]
}

# zram_digest_tool
# Print the strongest available digest command: sha256sum, md5sum or cksum.
# Each prints the digest as its first field when reading stdin.
zram_digest_tool() {
    for zdt in sha256sum md5sum cksum; do
        if command -v "$zdt" >/dev/null 2>&1; then
            printf '%s\n' "$zdt"
            return 0
        fi
    done
    return 1
}

# zram_drop_device_cache <device>
# Ensure later reads of a block device reach the driver, not the page cache.
# Returns 0 when the cache was flushed through blockdev or drop_caches.
zram_drop_device_cache() {
    sync
    if command -v blockdev >/dev/null 2>&1 && blockdev --flushbufs "$1" 2>/dev/null; then
        return 0
    fi
    printf '1\n' >/proc/sys/vm/drop_caches 2>/dev/null
}
