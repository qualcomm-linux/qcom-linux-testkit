#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate zram block storage: data written to a test-owned zram device reads
# back unchanged with every compression algorithm, and mm_stat accounts for
# the stored, same-filled and compressed pages.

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

TESTNAME="ZRAM_Block_Integrity_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ALGORITHMS="auto"
SIZE_MB=16
REQUIRED=0

usage() {
    cat <<EOF
Usage: $0 [--algorithms auto|ALG[,ALG...]] [--size-mb N] [--required 0|1] [--help]

  --algorithms  Compression algorithms to validate. auto (default) validates
                every algorithm the zram device offers.
  --size-mb     Dataset size per algorithm in MiB, 1 to 1024 (default $SIZE_MB).
  --required    1 reports FAIL instead of SKIP when zram is unavailable
                (default $REQUIRED).
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --algorithms)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--algorithms needs a value"
            ALGORITHMS=$2
            shift 2
            ;;
        --size-mb)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--size-mb needs a value"
            SIZE_MB=$2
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

case "$SIZE_MB" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--size-mb must be an integer from 1 to 1024, got '$SIZE_MB'" ;;
esac
[ "$SIZE_MB" -le 1024 ] || test_result_finish FAIL "--size-mb must be at most 1024, got $SIZE_MB"
case "$REQUIRED" in
    0|1) ;;
    *) test_result_finish FAIL "--required must be 0 or 1, got '$REQUIRED'" ;;
esac
case "$ALGORITHMS" in
    ''|*[!A-Za-z0-9,_-]*) test_result_finish FAIL "--algorithms must be auto or a comma-separated algorithm list, got '$ALGORITHMS'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr dd head wc cat sync; then
    test_result_finish SKIP "Image-provided utilities for zram validation are unavailable (awk sed tr dd head wc cat sync)"
fi
DIGEST=$(zram_digest_tool) ||
    test_result_finish SKIP "No digest tool is available (sha256sum, md5sum or cksum) to compare zram read-back data"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

PAGE_SIZE=$(kernel_page_size) ||
    test_result_finish FAIL "Cannot determine the kernel page size from getconf or /proc/self/smaps"
PAGES=$((SIZE_MB * 1048576 / PAGE_SIZE))
[ "$PAGES" -ge 8 ] || test_result_finish FAIL "--size-mb $SIZE_MB gives fewer than 8 pages of $PAGE_SIZE bytes"
COMP_PAGES=$((PAGES / 2))
ZERO_PAGES=$((PAGES / 4))
RAND_PAGES=$((PAGES - COMP_PAGES - ZERO_PAGES))
DATA_BYTES=$((PAGES * PAGE_SIZE))
log_info "Dataset: $PAGES pages of $PAGE_SIZE bytes, compressible=$COMP_PAGES zero=$ZERO_PAGES random=$RAND_PAGES digest=$DIGEST"
# The dataset file, its page cache and the zram copy are all in memory at
# once, so require three times the dataset in MemAvailable.
avail_kb=$(meminfo_kb MemAvailable) ||
    test_result_finish FAIL "Cannot read MemAvailable from /proc/meminfo"
need_kb=$((SIZE_MB * 3 * 1024))
log_info "MemAvailable ${avail_kb} kB, $need_kb kB needed for --size-mb $SIZE_MB"
if [ "$avail_kb" -lt "$need_kb" ]; then
    test_result_finish SKIP "MemAvailable is ${avail_kb} kB, $need_kb kB is needed for --size-mb $SIZE_MB, lower --size-mb"
fi

# cleanup
# Release every test-owned zram device and delete the generated dataset, its
# digest stays in the log. Safe to run more than once.
cleanup() {
    [ -n "${DATASET:-}" ] && rm -f "$DATASET"
    if ! zram_release_owned; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "zram validation interrupted"' HUP INT TERM

zram_prepare_control
case $? in
    0) ;;
    2)
        if [ "$REQUIRED" -eq 1 ]; then
            test_result_finish FAIL "$ZRAM_REASON"
        fi
        test_result_finish SKIP "$ZRAM_REASON"
        ;;
    *)
        test_result_finish FAIL "$ZRAM_REASON"
        ;;
esac

LOG_MARK=$(kernel_log_mark || printf '0\n')
zram_hot_add || test_result_finish FAIL "Reading $ZRAM_CONTROL_DIR/hot_add did not create a zram device"
ZID=$ZRAM_NEW_ID
ZDEV="/dev/zram$ZID"
log_info "Created test-owned zram$ZID"
[ -b "$ZDEV" ] || test_result_finish FAIL "hot_add returned $ZID but block device $ZDEV is missing"

OFFERED=$(zram_algorithms "$ZID" | tr '\n' ' ')
log_info "zram$ZID offers compression algorithms: $OFFERED"
[ -n "$OFFERED" ] || test_result_finish FAIL "zram$ZID comp_algorithm lists no compression algorithm"
if [ "$ALGORITHMS" = "auto" ]; then
    SELECTED=$OFFERED
else
    SELECTED=$(printf '%s\n' "$ALGORITHMS" | tr ',' ' ')
    for alg in $SELECTED; do
        case " $OFFERED " in
            *" $alg "*) ;;
            *) test_result_finish FAIL "Requested compression algorithm $alg is not offered by zram$ZID (offered: $OFFERED)" ;;
        esac
    done
fi

DATASET="$OUT_DIR/dataset.bin"
zram_write_dataset "$DATASET" "$PAGE_SIZE" "$COMP_PAGES" "$ZERO_PAGES" "$RAND_PAGES" ||
    test_result_finish FAIL "Cannot write the $DATA_BYTES byte reference dataset under $OUT_DIR"
REF_DIGEST=$("$DIGEST" <"$DATASET" | awk '{ print $1 }')
log_info "Reference $DIGEST: $REF_DIGEST"

first=1
for alg in $SELECTED; do
    if [ "$first" -eq 0 ] && ! zram_reset_wait "$ZID"; then
        test_result_record FAIL "zram$ZID did not reset before testing $alg"
        break
    fi
    first=0
    if ! zram_init "$ZID" "$alg" "$DATA_BYTES"; then
        test_result_record FAIL "$ZRAM_REASON"
        continue
    fi
    rd_before=$(zram_block_sectors "$ZID" read || printf '0\n')
    if ! dd if="$DATASET" of="$ZDEV" bs="$PAGE_SIZE" count="$PAGES" conv=fsync 2>"$OUT_DIR/dd-write-$alg.log"; then
        test_result_record FAIL "Writing $DATA_BYTES bytes to $ZDEV with $alg failed: $(tail -n 1 "$OUT_DIR/dd-write-$alg.log")"
        continue
    fi
    zram_drop_device_cache "$ZDEV" ||
        log_warn "Could not flush the $ZDEV page cache, read-back may be served from cache"
    zram_log_stats "$ZID" "$alg after write"

    orig=$(zram_mm_stat_field "$ZID" orig_data_size || printf 'unreadable\n')
    compr=$(zram_mm_stat_field "$ZID" compr_data_size || printf 'unreadable\n')
    same=$(zram_mm_stat_field "$ZID" same_pages || printf 'unreadable\n')
    huge=$(zram_mm_stat_field "$ZID" huge_pages || printf 'unreadable\n')
    case "$orig$compr$same" in
        *[!0-9]*)
            test_result_record FAIL "zram$ZID mm_stat is unreadable with $alg (orig=$orig compr=$compr same=$same)"
            continue
            ;;
    esac
    alg_ok=1
    if [ "$orig" -ne "$DATA_BYTES" ]; then
        test_result_record FAIL "$alg: mm_stat orig_data_size=$orig, expected $DATA_BYTES for $PAGES written pages"
        alg_ok=0
    fi
    if [ "$same" -lt "$ZERO_PAGES" ]; then
        test_result_record FAIL "$alg: same_pages=$same, expected at least $ZERO_PAGES zero-filled pages"
        alg_ok=0
    fi
    stored_bytes=$(((PAGES - same) * PAGE_SIZE))
    if [ "$stored_bytes" -gt 0 ] && [ "$compr" -ge "$stored_bytes" ]; then
        test_result_record FAIL "$alg: compr_data_size=$compr did not reduce the $stored_bytes bytes of non-same-filled pages"
        alg_ok=0
    fi

    back=$(dd if="$ZDEV" bs="$PAGE_SIZE" count="$PAGES" 2>"$OUT_DIR/dd-read-$alg.log" | "$DIGEST" | awk '{ print $1 }')
    rd_after=$(zram_block_sectors "$ZID" read || printf '0\n')
    if [ "$back" != "$REF_DIGEST" ]; then
        test_result_record FAIL "$alg: data read back from $ZDEV differs ($DIGEST $back, expected $REF_DIGEST)"
        alg_ok=0
    fi
    rd_sectors=$((rd_after - rd_before))
    if [ "$rd_sectors" -lt $((DATA_BYTES / 512)) ]; then
        test_result_record FAIL "$alg: only $rd_sectors sectors were read from $ZDEV, expected $((DATA_BYTES / 512)), the read-back did not reach zram"
        alg_ok=0
    fi
    f_rd=$(zram_io_stat_field "$ZID" failed_reads || printf 'unreadable\n')
    f_wr=$(zram_io_stat_field "$ZID" failed_writes || printf 'unreadable\n')
    if [ "$f_rd" != "0" ] || [ "$f_wr" != "0" ]; then
        test_result_record FAIL "$alg: io_stat reports failed_reads=$f_rd failed_writes=$f_wr"
        alg_ok=0
    fi
    if [ "$alg_ok" -eq 1 ]; then
        ratio=$(awk -v o="$stored_bytes" -v c="$compr" 'BEGIN { if (c > 0) printf "%.2f", o / c; else print "inf" }')
        test_result_record PASS "$alg: $PAGES pages read back intact, same_pages=$same huge_pages=$huge compression ratio of stored pages $ratio"
    fi
done

if ! zram_release_owned; then
    test_result_record FAIL "Test-owned zram$ZID could not be reset and removed"
elif [ -d "$(zram_sysfs "$ZID")" ]; then
    test_result_record FAIL "zram$ZID still exists after hot_remove"
else
    log_info "Removed test-owned zram$ZID"
fi

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if zram_scan_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-other-faults.log"; then
        log_file_with_label_escaped KERNEL-FAULT "$OUT_DIR/kernel-faults.log" 20
        test_result_record FAIL "Kernel logged zram, block or fault messages during the test, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
    if [ -s "$OUT_DIR/kernel-other-faults.log" ]; then
        log_warn "The kernel logged $(wc -l <"$OUT_DIR/kernel-other-faults.log") WARNING lines outside the zram, swap and bio submission paths, not counted against zram: $(head -n 1 "$OUT_DIR/kernel-other-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, zram driver messages during the test were not checked"
fi

test_result_finish
