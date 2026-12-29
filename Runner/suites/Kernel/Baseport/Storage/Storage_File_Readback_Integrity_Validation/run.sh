#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# ---------- Repo env + helpers ----------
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
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"

TESTNAME="Storage_File_Readback_Integrity_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
MOUNT_DIR=""
DEVICE=""
MAX_MIB=64
SEED=1226
TIMEOUT=120
WORK_DIR=""
CLIENT="$TOOLS/storage_integrity_client.py"

usage() {
    cat <<EOF2
Usage: $0 [--mount DIR] [--device NAME] [--max-mib N] [--seed N] [--timeout S]

  --mount DIR     Directory on the file system to test. A private directory is
                  created in it and removed afterwards. Default: the current
                  working directory, nothing is written outside it.
  --device NAME   Block device expected to hold the tested directory, for
                  example sda9 or /dev/mmcblk0p5 (a partition or its disk).
                  The test FAILs when the directory is on another device.
  --max-mib N     Size of the largest file, 1 to 4096 MiB (default $MAX_MIB),
                  reduced to fit the free space
  --seed N        Seed of the written pattern, 0 to 4294967000 (default $SEED)
  --timeout S     Bound for each write or read step, 30 to 3600 s (default $TIMEOUT)
EOF2
}

# parse_args <args...>: read the options. Returns 1 on bad input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --mount|--device|--max-mib|--seed|--timeout)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --mount) MOUNT_DIR="$2" ;;
                    --device) DEVICE="${2#/dev/}" ;;
                    --max-mib) MAX_MIB="$2" ;;
                    --seed) SEED="$2" ;;
                    *) TIMEOUT="$2" ;;
                esac
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
    is_decimal_in_range "$MAX_MIB" 1 4096 && is_decimal_in_range "$SEED" 0 4294967000 &&
        is_decimal_in_range "$TIMEOUT" 30 3600
}

# cleanup: stop a running step and remove the test files; the evidence stays.
cleanup() {
    managed_timeout_cancel_bounded 2 >/dev/null 2>&1 || true
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR" || return 1
    fi
    return 0
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $* (--max-mib 1..4096, --seed 0..4294967000, --timeout 30..3600)"
fi
LC_ALL=C
export LC_ALL
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"
if ! check_dependencies awk sed df du sync mv rm dd head tail wc tr dirname; then
    test_result_finish SKIP "image lacks the shell utilities needed to write and read back files"
fi
if ! command -v sha256sum >/dev/null 2>&1 && ! command -v python3 >/dev/null 2>&1; then
    test_result_finish SKIP "neither sha256sum (coreutils or busybox) nor python3 is installed, so no digest can compare the data read back"
fi
[ -r "$CLIENT" ] || test_result_finish FAIL "client $CLIENT is missing from the checkout"

# ---- Target directory and its storage ----
if [ -n "$MOUNT_DIR" ]; then
    [ -d "$MOUNT_DIR" ] || test_result_finish FAIL "--mount $MOUNT_DIR is not a directory"
    WORK_DIR=$(mktemp -d "$MOUNT_DIR/testkit-readback.XXXXXX" 2>"$OUT_DIR/mktemp.err") ||
        test_result_finish FAIL "cannot create a test directory in --mount $MOUNT_DIR: $(read_last_line "$OUT_DIR/mktemp.err")"
else
    WORK_DIR="$OUT_DIR/data"
    mkdir "$WORK_DIR" || test_result_finish FAIL "cannot create $WORK_DIR in the current directory"
fi
if ! storage_target_describe "$WORK_DIR"; then
    test_result_finish SKIP "$STORAGE_TARGET_REASON; run from a storage-backed directory or pass --mount <dir on UFS/eMMC/USB>"
fi
blk=$STORAGE_BLOCK
fs_type=$STORAGE_FS_TYPE
# With queue/iostats 0 the sectors-read counter does not move, so it cannot
# show whether a read reached the device.
iostats=$(block_device_iostats "$blk") || iostats=unknown
log_info "Block I/O accounting of $blk: queue/iostats=$iostats"
if [ -n "$DEVICE" ]; then
    case " $blk $STORAGE_DISK $STORAGE_STACK " in
        *" $DEVICE "*)
            test_result_record PASS "target directory is on the requested device $DEVICE (partition $blk, stack $STORAGE_STACK)"
            ;;
        *)
            test_result_finish FAIL "target directory $WORK_DIR is on $blk (disk $STORAGE_DISK, stack $STORAGE_STACK), not on the requested --device $DEVICE"
            ;;
    esac
fi

# ---- Sizes bounded by free space ----
free_kb=$(dir_free_kb "$WORK_DIR") || test_result_finish FAIL "df cannot report the free space of $WORK_DIR"
SMALL=4096
MID=1048576
SEG_A=1048576
SEG_B=1049088
CUT_IN=1000
big_mib=$MAX_MIB
# Keep 64 MiB and a tenth of the free space for the rest of the system.
avail_mib=$(( (free_kb - free_kb / 10) / 1024 - 64 - 4 ))
[ "$avail_mib" -ge 1 ] ||
    test_result_finish SKIP "$WORK_DIR has $((free_kb / 1024)) MiB free; a 1 MiB largest file needs 69 MiB plus a tenth of the free space as headroom, free space or pass --mount"
if [ "$big_mib" -gt "$avail_mib" ]; then
    log_warn "Largest file reduced from $big_mib MiB to $avail_mib MiB to fit $((free_kb / 1024)) MiB free"
    big_mib=$avail_mib
fi
BIG=$((big_mib * 1048576))
log_info "Plan: files 4 KiB, 1 MiB, $big_mib MiB, sequence 1 MiB + 1 MiB + 512 B cut at 1 MiB + $CUT_IN B, seed=$SEED, free=$((free_kb / 1024)) MiB, timeout=${TIMEOUT}s"
if command -v python3 >/dev/null 2>&1; then
    log_info "Writer: bundled client, seeded pattern, fsync of file and directory"
else
    log_info "Writer: /dev/urandom through tee and sha256sum, then sync (python3 is not installed)"
fi
digest_tool=python3
command -v sha256sum >/dev/null 2>&1 && digest_tool=sha256sum
log_info "Readback digest: $digest_tool"
MARK=$(kernel_log_mark 2>/dev/null || printf '0\n')

# ---- Write, fsync, drop caches, read back and compare ----
# Writes go through the page cache and fsync (ext4_sync_file); drop_caches
# (drop_pagecache_sb -> invalidate_mapping_pages) frees the clean pages, so
# the buffered reread submits bios whose completion adds the sectors read to
# the partition and its disk (blk_account_io_completion -> part_stat_add),
# shown as the third field of /sys/class/block/<partition>/stat.
set -- small "$SMALL" "$SEED" mid "$MID" "$((SEED + 1))" big "$BIG" "$((SEED + 2))"
FILE_CACHE_DROP_MODE=none
readback_proven=0
while [ "$#" -ge 3 ]; do
    name=$1 size=$2 seed=$3
    shift 3
    f="$WORK_DIR/$name.dat"
    if file_write_pattern "$f" "$seed" "$size" "$OUT_DIR/write-$name.log" "$TIMEOUT"; then
        log_info "WRITE $name: $(grep -m 1 '^WRITE ' "$OUT_DIR/write-$name.log" || printf 'bytes=%s sha256=%s method=%s' "$size" "$FILE_WRITE_SHA256" "$FILE_WRITE_METHOD")"
        eval "sha_$name=\$FILE_WRITE_SHA256"
    else
        log_file_with_label WRITE "$OUT_DIR/write-$name.log" 20
        test_result_record FAIL "$FILE_WRITE_REASON"
    fi
done
file_page_cache_drop "$OUT_DIR/evict.log" "$WORK_DIR/small.dat" "$WORK_DIR/mid.dat" "$WORK_DIR/big.dat"
set -- small "$SMALL" "$SEED" mid "$MID" "$((SEED + 1))" big "$BIG" "$((SEED + 2))"
while [ "$#" -ge 3 ]; do
    name=$1 size=$2 seed=$3
    shift 3
    f="$WORK_DIR/$name.dat"
    eval "want=\${sha_$name:-}"
    [ -n "$want" ] || continue
    # The size is taken after the digest, so no earlier read fills the cache.
    sec0=$(block_device_read_sectors "/sys/class/block/$blk") || sec0=""
    got=$(file_sha256 "$f") || got="unreadable"
    sec1=$(block_device_read_sectors "/sys/class/block/$blk") || sec1=""
    got_size=$(wc -c <"$f" | tr -d ' ')
    io_read=NA
    [ -n "$sec0" ] && [ -n "$sec1" ] && io_read=$(( (sec1 - sec0) * 512 ))
    log_info "READBACK $name: size=$got_size expected_size=$size sha256=$got expected=$want cache=$FILE_CACHE_DROP_MODE ${blk}_read_bytes=$io_read (sectors $sec0 -> $sec1, iostats=$iostats)"
    if [ "$iostats" = 0 ] && [ "$io_read" != NA ]; then
        log_warn "$name: $blk has queue/iostats=0, so its read counter is not maintained (delta $io_read bytes); the device-read check is not made"
        io_read=NA
    fi
    if [ "$got_size" != "$size" ] || [ "$got" != "$want" ]; then
        if [ "$FILE_WRITE_METHOD" = client ]; then
            python3 "$CLIENT" compare --path "$f" --seed "$seed" --size "$size" >"$OUT_DIR/compare-$name.log" 2>&1
            log_file_with_label COMPARE "$OUT_DIR/compare-$name.log"
        fi
        test_result_record FAIL "$name file ($size bytes) read back after fsync and cache drop differs: size=$got_size sha256=$got, written sha256=$want on $blk ($fs_type)"
        continue
    fi
    # Without a cache drop the reread may come from memory: the data matched,
    # but device readback is not proven.
    if [ "$FILE_CACHE_DROP_MODE" = none ]; then
        test_result_record SKIP "$name file ($size bytes) matched, but the page cache could not be dropped ($PAGE_CACHE_DROP_STATUS; no python3 for per-file eviction), so it may have been read from memory and readback from $blk is not proven (${blk}_read_bytes=$io_read); run as root or install python3"
        continue
    fi
    # A cleared cache must make the reread fetch the file from the device.
    # Other readers of the partition can only raise the count.
    if [ "$io_read" != NA ] && [ "$size" -ge "$MID" ] &&
       [ "$io_read" -lt $((size / 2)) ]; then
        test_result_record FAIL "$name file matched, but only $io_read of $size bytes were read from $blk after the $FILE_CACHE_DROP_MODE cache drop, so the page cache was not cleared"
        continue
    fi
    test_result_record PASS "$name file ($size bytes) read back intact from $blk after fsync and $FILE_CACHE_DROP_MODE cache drop (${blk}_read_bytes=$io_read)"
    readback_proven=$((readback_proven + 1))
done

# ---- O_DIRECT reads bypass the page cache (ext4_dio_read_iter, iomap) ----
set -- small "$SMALL" mid "$MID" big "$BIG"
while [ "$#" -ge 2 ]; do
    name=$1 size=$2
    shift 2
    f="$WORK_DIR/$name.dat"
    eval "want=\${sha_$name:-}"
    [ -n "$want" ] || continue
    file_sha256_direct "$f" "$OUT_DIR/direct-$name.log" "$TIMEOUT"
    rc=$?
    log_info "DIRECT $name: rc=$rc sha256=${FILE_DIRECT_SHA256:-none} expected=$want $(grep -m 1 '^HASH ' "$OUT_DIR/direct-$name.log" | sed 's/^HASH //')"
    case "$rc" in
        0)
            if [ "$FILE_DIRECT_SHA256" = "$want" ]; then
                test_result_record PASS "O_DIRECT read of the $name file ($size bytes) matches what was written"
                readback_proven=$((readback_proven + 1))
            else
                test_result_record FAIL "O_DIRECT read of the $name file ($size bytes) differs: sha256=$FILE_DIRECT_SHA256, written $want on $blk ($fs_type)"
            fi
            ;;
        3)
            test_result_record SKIP "O_DIRECT reads are not available on $fs_type at $WORK_DIR: $FILE_DIRECT_REASON"
            break
            ;;
        *)
            log_file_with_label DIRECT "$OUT_DIR/direct-$name.log" 20
            test_result_record FAIL "$FILE_DIRECT_REASON"
            ;;
    esac
done

# ---- Rename, append, truncate and extend keep the content ----
# rename(2) (ext4_rename2) and O_APPEND writes must keep both segments. The
# file is then cut CUT_IN bytes into a block and extended again: for a size
# that is not block aligned, ext4_truncate zeroes the rest of the last block
# (ext4_block_zero_eof, fs/ext4/inode.c:5444) and so does ext4_truncate_up
# for the old size (inode.c:6897). The bytes before the cut must keep their
# data and everything past it must read as zeros, so data cut off by the
# truncate is never visible again.
seq_tmp="$WORK_DIR/seq.tmp"
seq_dat="$WORK_DIR/seq.dat"
seq_ok=1
if ! file_write_pattern "$seq_tmp" "$((SEED + 10))" "$SEG_A" "$OUT_DIR/write-seq-a.log" "$TIMEOUT"; then
    test_result_record FAIL "sequence: $FILE_WRITE_REASON"
    seq_ok=0
fi
sha_a=$FILE_WRITE_SHA256
if [ "$seq_ok" -eq 1 ] && ! mv "$seq_tmp" "$seq_dat" 2>"$OUT_DIR/mv.err"; then
    test_result_record FAIL "sequence: rename of $seq_tmp to $seq_dat failed: $(read_last_line "$OUT_DIR/mv.err")"
    seq_ok=0
fi
if [ "$seq_ok" -eq 1 ] && ! file_write_pattern "$seq_dat" "$((SEED + 11))" "$SEG_B" "$OUT_DIR/write-seq-b.log" "$TIMEOUT" append; then
    test_result_record FAIL "sequence: append: $FILE_WRITE_REASON"
    seq_ok=0
fi
sha_b=$FILE_WRITE_SHA256
if [ "$seq_ok" -eq 1 ]; then
    file_page_cache_drop "$OUT_DIR/evict.log" "$seq_dat"
    s_size=$(wc -c <"$seq_dat" | tr -d ' ')
    s_a=$(file_sha256 "$seq_dat" 0 "$SEG_A") || s_a=unreadable
    s_b=$(file_sha256 "$seq_dat" "$SEG_A" "$SEG_B") || s_b=unreadable
    log_info "SEQUENCE after rename+append: tmp_exists=$([ -e "$seq_tmp" ] && echo 1 || echo 0) size=$s_size expected=$((SEG_A + SEG_B)) head=$s_a expected=$sha_a tail=$s_b expected=$sha_b"
    if [ -e "$seq_tmp" ] || [ "$s_size" != $((SEG_A + SEG_B)) ] || [ "$s_a" != "$sha_a" ] || [ "$s_b" != "$sha_b" ]; then
        test_result_record FAIL "rename and append: expected $((SEG_A + SEG_B)) bytes with both segments intact and no $seq_tmp, got size=$s_size head_ok=$([ "$s_a" = "$sha_a" ] && echo 1 || echo 0) tail_ok=$([ "$s_b" = "$sha_b" ] && echo 1 || echo 0) tmp_left=$([ -e "$seq_tmp" ] && echo 1 || echo 0)"
        seq_ok=0
    elif [ "$FILE_CACHE_DROP_MODE" = none ]; then
        test_result_record SKIP "rename and append: both segments matched, but the page cache could not be dropped ($PAGE_CACHE_DROP_STATUS), so readback from $blk is not proven"
    else
        test_result_record PASS "rename and append: $((SEG_A + SEG_B)) bytes, both segments intact after $FILE_CACHE_DROP_MODE cache drop"
    fi
fi
if [ "$seq_ok" -eq 1 ]; then
    CUT=$((SEG_A + CUT_IN))
    END=$((SEG_A + SEG_B))
    cut_sha=$(file_sha256 "$seq_dat" "$SEG_A" "$CUT_IN") || cut_sha=unreadable
    zero_sha=$(file_sha256 /dev/zero 0 "$((END - CUT))") || zero_sha=unavailable
    if command -v truncate >/dev/null 2>&1; then
        truncate -s "$CUT" "$seq_dat" 2>"$OUT_DIR/truncate.err" &&
            truncate -s "$END" "$seq_dat" 2>>"$OUT_DIR/truncate.err"
    else
        dd if=/dev/null of="$seq_dat" bs=1 seek="$CUT" 2>"$OUT_DIR/truncate.err" &&
            dd if=/dev/null of="$seq_dat" bs=1 seek="$END" 2>>"$OUT_DIR/truncate.err"
    fi
    trc=$?
    sync
    file_page_cache_drop "$OUT_DIR/evict.log" "$seq_dat"
    t_size=$(wc -c <"$seq_dat" | tr -d ' ')
    t_a=$(file_sha256 "$seq_dat" 0 "$SEG_A") || t_a=unreadable
    t_c=$(file_sha256 "$seq_dat" "$SEG_A" "$CUT_IN") || t_c=unreadable
    t_z=$(file_sha256 "$seq_dat" "$CUT" "$((END - CUT))") || t_z=unreadable
    log_info "SEQUENCE after truncate to $CUT (inside a block) and extend to $END: rc=$trc size=$t_size head=$t_a expected=$sha_a kept=$t_c expected=$cut_sha extension=$t_z zeros=$zero_sha cache=$FILE_CACHE_DROP_MODE"
    if [ "$trc" -ne 0 ]; then
        test_result_record FAIL "truncate of $seq_dat failed: $(read_last_line "$OUT_DIR/truncate.err")"
    elif [ "$t_size" != "$END" ] || [ "$t_a" != "$sha_a" ] || [ "$t_c" != "$cut_sha" ]; then
        test_result_record FAIL "truncate to $CUT bytes and extend: size=$t_size (expected $END), first segment intact=$([ "$t_a" = "$sha_a" ] && echo 1 || echo 0), $CUT_IN bytes before the cut intact=$([ "$t_c" = "$cut_sha" ] && echo 1 || echo 0)"
    elif [ "$t_z" != "$zero_sha" ]; then
        test_result_record FAIL "truncate inside a block then extend: the $((END - CUT)) bytes past the cut at $CUT are not zeros, so data cut off by truncate is visible again (sha256=$t_z, zeros=$zero_sha)"
    elif [ "$FILE_CACHE_DROP_MODE" = none ]; then
        test_result_record SKIP "truncate inside a block and extend: content matched, but the page cache could not be dropped ($PAGE_CACHE_DROP_STATUS), so readback from $blk is not proven"
    else
        test_result_record PASS "truncate to $CUT (inside a block) and extend to $END: data before the cut intact and the $((END - CUT)) bytes past it read as zeros after $FILE_CACHE_DROP_MODE cache drop"
    fi
fi

# ---- Free space is returned after delete ----
# The last unlink evicts the inode and frees its blocks (ext4_evict_inode ->
# ext4_truncate -> ext4_free_blocks, which adds them to the free cluster
# counter that ext4_statfs reports). The gain is measured across the delete
# only, so other writers during the run do not count.
files_kb=$(du -sk "$WORK_DIR" 2>/dev/null | awk '{ print $1 }')
free_full_kb=$(dir_free_kb "$WORK_DIR") || free_full_kb=""
rm -f "$WORK_DIR"/*.dat "$WORK_DIR"/*.tmp
sync
slack_kb=8192
free_after_kb=""
i=0
while [ -n "$free_full_kb" ] && is_unsigned_number "$files_kb" && [ "$i" -lt 10 ]; do
    free_after_kb=$(dir_free_kb "$WORK_DIR") || free_after_kb=""
    [ -n "$free_after_kb" ] && [ $((free_after_kb - free_full_kb)) -ge $((files_kb - slack_kb)) ] && break
    sleep 1
    sync
    i=$((i + 1))
done
log_info "FREE SPACE kB: before_writes=$free_kb with_files=${free_full_kb:-NA} files_allocated=${files_kb:-NA} after_delete=${free_after_kb:-NA} slack=$slack_kb waited=${i}s"
if [ -z "$free_full_kb" ] || [ -z "$free_after_kb" ] || ! is_unsigned_number "$files_kb"; then
    test_result_record FAIL "df or du cannot report the space of $WORK_DIR around the delete (with_files=${free_full_kb:-none} files=${files_kb:-none} after=${free_after_kb:-none} kB)"
elif [ $((free_after_kb - free_full_kb)) -ge $((files_kb - slack_kb)) ]; then
    test_result_record PASS "delete returned the space of the test files: $(( (free_after_kb - free_full_kb) / 1024 )) MiB freed for $((files_kb / 1024)) MiB allocated"
else
    test_result_record FAIL "delete returned $(( (free_after_kb - free_full_kb) / 1024 )) MiB of the $((files_kb / 1024)) MiB the test files held on $blk ($fs_type) within ${i}s, beyond the 8 MiB allowance for other writers"
fi

# ---- Kernel log of the run ----
storage_kernel_log_check "$MARK" "$OUT_DIR" "$blk" "the file write and readback"
case $? in
    0) test_result_record FAIL "storage faults or I/O errors on $blk were logged during the run, see $OUT_DIR" ;;
    1) log_info "No storage fault or I/O error on $blk was logged during the run" ;;
    *) log_warn "Kernel log unavailable, storage errors of the run could not be checked" ;;
esac
# Without a buffered read after a cache drop or an O_DIRECT read, no data
# was shown to come back from the device: the other checks do not make it
# a PASS.
if [ "$readback_proven" -eq 0 ]; then
    test_result_finish_skip_unless_failed "no file was read back from $blk: the page cache could not be dropped and O_DIRECT is not available (see the SKIP lines above)"
fi
test_result_finish
