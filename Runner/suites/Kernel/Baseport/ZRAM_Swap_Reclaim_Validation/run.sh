#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate zram as a swap device under memory reclaim: a memory-limited cgroup
# writes more tmpfs data than its limit, the kernel swaps the excess to a
# test-owned zram device, and the data reads back intact after swap-in.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_zram.sh"

TESTNAME="ZRAM_Swap_Reclaim_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ALGORITHM="default"
WORK_MB=64
LIMIT_MB=16
REQUIRED=0
CGROUP_ROOT="/sys/fs/cgroup"

usage() {
    cat <<EOF
Usage: $0 [--algorithm default|ALG] [--work-mb N] [--limit-mb N] [--required 0|1] [--help]

  --algorithm  Compression algorithm of the zram swap device. default keeps
               the kernel default selection.
  --work-mb    tmpfs data written by the memory-limited cgroup, 8 to 1024 MiB
               (default $WORK_MB).
  --limit-mb   cgroup memory.max, at least 4 MiB and at most half of
               --work-mb (default $LIMIT_MB).
  --required   1 reports FAIL instead of SKIP when zram, swap tools or the
               cgroup v2 memory controller are unavailable (default $REQUIRED).
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --algorithm)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--algorithm needs a value"
            ALGORITHM=$2
            shift 2
            ;;
        --work-mb)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--work-mb needs a value"
            WORK_MB=$2
            shift 2
            ;;
        --limit-mb)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--limit-mb needs a value"
            LIMIT_MB=$2
            shift 2
            ;;
        --required)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--required needs a value"
            REQUIRED=$2
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done

for v in "$WORK_MB" "$LIMIT_MB"; do
    case "$v" in
        ''|*[!0-9]*) test_result_finish FAIL "--work-mb and --limit-mb must be positive integers, got '$WORK_MB' and '$LIMIT_MB'" ;;
    esac
done
if [ "$WORK_MB" -lt 8 ] || [ "$WORK_MB" -gt 1024 ]; then
    test_result_finish FAIL "--work-mb must be from 8 to 1024, got $WORK_MB"
fi
if [ "$LIMIT_MB" -lt 4 ] || [ $((LIMIT_MB * 2)) -gt "$WORK_MB" ]; then
    test_result_finish FAIL "--limit-mb must be at least 4 and at most half of --work-mb ($WORK_MB), got $LIMIT_MB"
fi
case "$REQUIRED" in
    0|1) ;;
    *) test_result_finish FAIL "--required must be 0 or 1, got '$REQUIRED'" ;;
esac
case "$ALGORITHM" in
    ''|*[!A-Za-z0-9_-]*) test_result_finish FAIL "--algorithm must be default or one algorithm name, got '$ALGORITHM'" ;;
esac

# not_applicable <reason>
# SKIP an unavailable prerequisite, or FAIL it when --required 1 was given.
not_applicable() {
    if [ "$REQUIRED" -eq 1 ]; then
        test_result_finish FAIL "$1"
    fi
    test_result_finish SKIP "$1"
}

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr dd head wc cat sync mount umount mkswap swapon swapoff; then
    not_applicable "Image-provided utilities for zram swap validation are unavailable (awk sed tr dd head wc cat sync mount umount mkswap swapon swapoff)"
fi
DIGEST=$(zram_digest_tool) ||
    not_applicable "No digest tool is available (sha256sum, md5sum or cksum) to compare swapped data"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

PAGE_SIZE=$(kernel_page_size) ||
    test_result_finish FAIL "Cannot determine the kernel page size from getconf or /proc/self/smaps"
WORK_BYTES=$((WORK_MB * 1048576))
PAGES=$((WORK_BYTES / PAGE_SIZE))
COMP_PAGES=$((PAGES * 3 / 4))
RAND_PAGES=$((PAGES - COMP_PAGES))
SWAP_BYTES=$((WORK_BYTES * 2))

avail_kb=$(meminfo_kb MemAvailable) ||
    test_result_finish FAIL "Cannot read MemAvailable from /proc/meminfo"
if [ "$avail_kb" -lt $((WORK_MB * 3 * 1024)) ]; then
    not_applicable "MemAvailable is ${avail_kb} kB, at least $((WORK_MB * 3 * 1024)) kB is needed for --work-mb $WORK_MB, lower --work-mb"
fi

# cgroup v2 with the memory controller delegated to children of the root.
if ! awk '$3 == "cgroup2" && $2 == "/sys/fs/cgroup" { f = 1 } END { exit !f }' /proc/mounts 2>/dev/null; then
    not_applicable "cgroup v2 is not mounted at $CGROUP_ROOT, a memory-limited cgroup is needed to force reclaim to swap"
fi
case " $(cat "$CGROUP_ROOT/cgroup.subtree_control" 2>/dev/null) " in
    *" memory "*) ;;
    *) not_applicable "The cgroup v2 memory controller is not enabled in $CGROUP_ROOT/cgroup.subtree_control, enable it (systemd does this by default)" ;;
esac

TMPFS_DIR="$OUT_DIR/tmpfs"
CGROUP_DIR="$CGROUP_ROOT/testkit-zram-swap-$$"
TMPFS_MOUNTED=0
CGROUP_CREATED=0
ZDEV=""

# cleanup
# Remove test data, unmount the tmpfs, remove the cgroup and release the
# test-owned zram swap device. Safe to run more than once.
cleanup() {
    cl_failed=0
    [ -n "${DATASET:-}" ] && rm -f "$DATASET"
    # Every process in the test cgroup belongs to this test, such as a writer
    # left behind when the runner was interrupted.
    if [ "$CGROUP_CREATED" -eq 1 ] && [ -r "$CGROUP_DIR/cgroup.procs" ]; then
        while IFS= read -r cl_pid; do
            kill "$cl_pid" 2>/dev/null || true
        done <"$CGROUP_DIR/cgroup.procs"
        sleep 1
    fi
    if [ "$TMPFS_MOUNTED" -eq 1 ]; then
        rm -f "$TMPFS_DIR/data.bin" 2>/dev/null || true
        if umount "$TMPFS_DIR" 2>/dev/null; then
            TMPFS_MOUNTED=0
        else
            log_fail "Cannot unmount the test tmpfs at $TMPFS_DIR"
            cl_failed=1
        fi
    fi
    if [ "$CGROUP_CREATED" -eq 1 ]; then
        if rmdir "$CGROUP_DIR" 2>/dev/null; then
            CGROUP_CREATED=0
        else
            log_fail "Cannot remove the test cgroup $CGROUP_DIR"
            cl_failed=1
        fi
    fi
    zram_release_owned || cl_failed=1
    if [ "$cl_failed" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "zram swap validation interrupted"' HUP INT TERM

zram_prepare_control
case $? in
    0) ;;
    2) not_applicable "$ZRAM_REASON" ;;
    *) test_result_finish FAIL "$ZRAM_REASON" ;;
esac

LOG_MARK=$(kernel_log_mark || printf '0\n')
zram_hot_add || test_result_finish FAIL "Reading $ZRAM_CONTROL_DIR/hot_add did not create a zram device"
ZID=$ZRAM_NEW_ID
ZDEV="/dev/zram$ZID"
log_info "Created test-owned zram$ZID"
[ "$ALGORITHM" = "default" ] && ALGORITHM=$(zram_current_algorithm "$ZID")
zram_init "$ZID" "$ALGORITHM" "$SWAP_BYTES" || test_result_finish FAIL "$ZRAM_REASON"
mkswap "$ZDEV" >"$OUT_DIR/mkswap.log" 2>&1 ||
    test_result_finish FAIL "mkswap $ZDEV failed: $(tail -n 1 "$OUT_DIR/mkswap.log")"
# Highest priority, so reclaim uses this device before any system swap.
# BusyBox swapon may be built without -p, then the default priority is used.
SWAP_PRIO=32767
if ! swapon -p "$SWAP_PRIO" "$ZDEV" 2>"$OUT_DIR/swapon.log"; then
    swapon "$ZDEV" 2>>"$OUT_DIR/swapon.log" ||
        test_result_finish FAIL "swapon $ZDEV failed: $(tail -n 1 "$OUT_DIR/swapon.log")"
    SWAP_PRIO=default
    if [ "$(awk 'NR > 1 && $1 !~ /^\/dev\/zram/ { n++ } END { print n + 0 }' /proc/swaps 2>/dev/null)" -gt 0 ]; then
        log_warn "swapon -p is unsupported, other active swap devices may share reclaim with $ZDEV"
    fi
fi
cat /proc/swaps >"$OUT_DIR/swaps-before.log" 2>/dev/null || true
awk -v d="$ZDEV" '$1 == d { f = 1 } END { exit !f }' /proc/swaps ||
    test_result_finish FAIL "$ZDEV is not listed in /proc/swaps after swapon"
log_info "zram$ZID is active swap with $ALGORITHM, $SWAP_BYTES bytes, priority $SWAP_PRIO"

mkdir -p "$TMPFS_DIR" || test_result_finish FAIL "Cannot create $TMPFS_DIR"
mount -t tmpfs -o "size=$((WORK_MB * 2))m" testkit-zram "$TMPFS_DIR" 2>"$OUT_DIR/mount.log" ||
    test_result_finish FAIL "Cannot mount a tmpfs at $TMPFS_DIR: $(tail -n 1 "$OUT_DIR/mount.log")"
TMPFS_MOUNTED=1
mkdir "$CGROUP_DIR" 2>/dev/null || test_result_finish FAIL "Cannot create cgroup $CGROUP_DIR"
CGROUP_CREATED=1
printf '%s\n' $((LIMIT_MB * 1048576)) >"$CGROUP_DIR/memory.max" 2>/dev/null ||
    test_result_finish FAIL "Cannot set $CGROUP_DIR/memory.max to $LIMIT_MB MiB"
if [ -w "$CGROUP_DIR/memory.swap.max" ]; then
    printf 'max\n' >"$CGROUP_DIR/memory.swap.max" 2>/dev/null ||
        test_result_finish FAIL "Cannot allow swap through $CGROUP_DIR/memory.swap.max"
fi
# With zswap enabled, reclaimed pages would stay in the zswap pool instead of
# reaching zram. Disable zswap for this cgroup only.
if [ -w "$CGROUP_DIR/memory.zswap.max" ]; then
    printf '0\n' >"$CGROUP_DIR/memory.zswap.max" 2>/dev/null ||
        test_result_finish FAIL "Cannot disable zswap for $CGROUP_DIR through memory.zswap.max"
    log_info "zswap disabled for the test cgroup"
fi

DATASET="$OUT_DIR/dataset.bin"
zram_write_dataset "$DATASET" "$PAGE_SIZE" "$COMP_PAGES" 0 "$RAND_PAGES" ||
    test_result_finish FAIL "Cannot write the $WORK_BYTES byte reference dataset under $OUT_DIR"
REF_DIGEST=$("$DIGEST" <"$DATASET" | awk '{ print $1 }')
zram_drop_device_cache "$ZDEV" || true
before_orig=$(zram_mm_stat_field "$ZID" orig_data_size || printf '0\n')

# The writer joins the cgroup first, so its tmpfs pages are charged there and
# reclaim beyond memory.max moves them to swap. Write through a shell
# redirection with cat: on target, coreutils dd writes to tmpfs were not
# charged to the writer's cgroup, so they never reached swap.
sh -c 'printf "%s\n" "$$" >"$1/cgroup.procs" && exec cat "$2" >"$3" 2>"$4"' \
    sh "$CGROUP_DIR" "$DATASET" "$TMPFS_DIR/data.bin" "$OUT_DIR/write.log"
write_rc=$?
cat "$CGROUP_DIR/memory.events" >"$OUT_DIR/memory.events" 2>/dev/null || true
cat "$CGROUP_DIR/memory.stat" >"$OUT_DIR/memory.stat" 2>/dev/null || true
swap_cur=$(cat "$CGROUP_DIR/memory.swap.current" 2>/dev/null || printf 'unavailable\n')
mem_peak=$(cat "$CGROUP_DIR/memory.peak" 2>/dev/null || printf 'unavailable\n')
shmem_charged=$(awk '$1 == "shmem" { print $2 }' "$OUT_DIR/memory.stat" 2>/dev/null)
zram_log_stats "$ZID" "after cgroup write"
cat /proc/swaps >"$OUT_DIR/swaps-after-write.log" 2>/dev/null || true
oom_kills=$(awk '$1 == "oom_kill" { print $2 }' "$OUT_DIR/memory.events" 2>/dev/null)
oom_kills=${oom_kills:-0}
log_info "cgroup memory.swap.current=$swap_cur memory.peak=$mem_peak shmem=${shmem_charged:-unavailable} oom_kill=$oom_kills"
if [ "$write_rc" -ne 0 ] || [ "$oom_kills" -ne 0 ]; then
    test_result_finish FAIL "Writing $WORK_MB MiB under a $LIMIT_MB MiB cgroup limit failed (rc=$write_rc oom_kill=$oom_kills), reclaim to zram swap did not make room: $(tail -n 1 "$OUT_DIR/write.log" 2>/dev/null)"
fi

after_orig=$(zram_mm_stat_field "$ZID" orig_data_size || printf '0\n')
swapped=$((after_orig - before_orig))
min_swapped=$(((WORK_MB - LIMIT_MB) * 1048576 / 2))
if [ "$swapped" -lt "$min_swapped" ]; then
    test_result_record FAIL "Only $swapped bytes reached zram$ZID, expected at least $min_swapped of the $((WORK_MB - LIMIT_MB)) MiB above the cgroup limit"
else
    test_result_record PASS "Reclaim moved $swapped bytes of cgroup tmpfs data to zram$ZID swap"
fi
compr=$(zram_mm_stat_field "$ZID" compr_data_size || printf '0\n')
if [ "$after_orig" -gt 0 ] && [ "$compr" -ge "$after_orig" ]; then
    test_result_record FAIL "zram$ZID compr_data_size=$compr did not reduce the $after_orig swapped bytes"
fi

back=$(sh -c 'printf "%s\n" "$$" >"$1/cgroup.procs" && exec cat "$2"' sh "$CGROUP_DIR" "$TMPFS_DIR/data.bin" |
    "$DIGEST" | awk '{ print $1 }')
if [ "$back" = "$REF_DIGEST" ]; then
    test_result_record PASS "Data swapped to zram$ZID read back intact after swap-in ($DIGEST $back)"
else
    test_result_record FAIL "Data read back after swap-in differs ($DIGEST $back, expected $REF_DIGEST)"
fi
f_rd=$(zram_io_stat_field "$ZID" failed_reads || printf 'unreadable\n')
f_wr=$(zram_io_stat_field "$ZID" failed_writes || printf 'unreadable\n')
if [ "$f_rd" != "0" ] || [ "$f_wr" != "0" ]; then
    test_result_record FAIL "zram$ZID io_stat reports failed_reads=$f_rd failed_writes=$f_wr"
fi

rm -f "$TMPFS_DIR/data.bin"
if swapoff "$ZDEV" 2>"$OUT_DIR/swapoff.log"; then
    left=$(zram_mm_stat_field "$ZID" orig_data_size || printf 'unreadable\n')
    freed=$(zram_io_stat_field "$ZID" notify_free || printf 'unreadable\n')
    zram_log_stats "$ZID" "after swapoff"
    # The mkswap header page stays stored, so the baseline taken after mkswap
    # is what must remain.
    case "$left" in
        ''|*[!0-9]*) test_result_record FAIL "zram$ZID mm_stat is unreadable after swapoff" ;;
        *)
            if [ "$left" -le "$before_orig" ]; then
                test_result_record PASS "Freed swap slots released the swapped zram$ZID data, $left bytes of swap metadata remain (notify_free=$freed)"
            else
                test_result_record FAIL "zram$ZID still stores $left bytes after the data was deleted and swap was turned off, only the $before_orig byte swap header should remain"
            fi
            ;;
    esac
else
    test_result_record FAIL "swapoff $ZDEV failed: $(tail -n 1 "$OUT_DIR/swapoff.log")"
fi

if ! cleanup; then
    test_result_record FAIL "Test-owned tmpfs, cgroup or zram$ZID could not be released"
fi

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if zram_scan_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-other-faults.log"; then
        log_file_with_label_escaped KERNEL-FAULT "$OUT_DIR/kernel-faults.log" 20
        test_result_record FAIL "Kernel logged zram, swap or fault messages during the test, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
    if [ -s "$OUT_DIR/kernel-other-faults.log" ]; then
        log_warn "The kernel logged $(wc -l <"$OUT_DIR/kernel-other-faults.log") WARNING lines outside the zram, swap and bio submission paths, not counted against zram: $(head -n 1 "$OUT_DIR/kernel-other-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, zram and swap messages during the test were not checked"
fi

test_result_finish
