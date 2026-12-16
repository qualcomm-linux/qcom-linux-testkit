#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure zram compression KPIs per algorithm: compression ratio, memory
# saving including allocator overhead, and write/read throughput, with
# optional minimum thresholds.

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

TESTNAME="ZRAM_Compression_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ALGORITHMS="auto"
SIZE_MB=64
RUNS=3
MIN_RATIO=""
MIN_WRITE_MBPS=""
MIN_READ_MBPS=""
REQUIRED=0

usage() {
    cat <<EOF
Usage: $0 [options]

  --algorithms auto|ALG[,ALG...]  Algorithms to measure (default auto: all offered)
  --size-mb N                     Dataset size in MiB, 8 to 1024 (default $SIZE_MB)
  --runs N                        Measurements per algorithm, median reported, 1 to 20 (default $RUNS)
  --min-ratio R                   Fail an algorithm whose compression ratio is below R
  --min-write-mbps N              Fail an algorithm whose median write MiB/s is below N
  --min-read-mbps N               Fail an algorithm whose median read MiB/s is below N
  --required 0|1                  1 reports FAIL instead of SKIP when zram is unavailable

Without thresholds the suite collects the KPIs and passes when every
measurement completed with verified data.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --algorithms|--size-mb|--runs|--min-ratio|--min-write-mbps|--min-read-mbps|--required)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --algorithms) ALGORITHMS=$2 ;;
                --size-mb) SIZE_MB=$2 ;;
                --runs) RUNS=$2 ;;
                --min-ratio) MIN_RATIO=$2 ;;
                --min-write-mbps) MIN_WRITE_MBPS=$2 ;;
                --min-read-mbps) MIN_READ_MBPS=$2 ;;
                --required) REQUIRED=$2 ;;
            esac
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

case "$SIZE_MB$RUNS" in
    *[!0-9]*|'') test_result_finish FAIL "--size-mb and --runs must be integers, got '$SIZE_MB' and '$RUNS'" ;;
esac
if [ "$SIZE_MB" -lt 8 ] || [ "$SIZE_MB" -gt 1024 ]; then
    test_result_finish FAIL "--size-mb must be from 8 to 1024, got $SIZE_MB"
fi
if [ "$RUNS" -lt 1 ] || [ "$RUNS" -gt 20 ]; then
    test_result_finish FAIL "--runs must be from 1 to 20, got $RUNS"
fi
for t in "$MIN_RATIO" "$MIN_WRITE_MBPS" "$MIN_READ_MBPS"; do
    case "$t" in
        ''|null) ;;
        *[!0-9.]*|.|*.*.*) test_result_finish FAIL "Thresholds must be positive numbers, got '$t'" ;;
    esac
done
[ "$MIN_RATIO" = "null" ] && MIN_RATIO=""
[ "$MIN_WRITE_MBPS" = "null" ] && MIN_WRITE_MBPS=""
[ "$MIN_READ_MBPS" = "null" ] && MIN_READ_MBPS=""
case "$REQUIRED" in
    0|1) ;;
    *) test_result_finish FAIL "--required must be 0 or 1, got '$REQUIRED'" ;;
esac
case "$ALGORITHMS" in
    ''|*[!A-Za-z0-9,_-]*) test_result_finish FAIL "--algorithms must be auto or a comma-separated algorithm list, got '$ALGORITHMS'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr dd head wc cat sync sort date; then
    test_result_finish SKIP "Image-provided utilities for zram KPI measurement are unavailable (awk sed tr dd head wc cat sync sort date)"
fi
DIGEST=$(zram_digest_tool) ||
    test_result_finish SKIP "No digest tool is available (sha256sum, md5sum or cksum) to verify measured data"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
KPI_TSV="$OUT_DIR/zram_kpi.tsv"

PAGE_SIZE=$(kernel_page_size) ||
    test_result_finish FAIL "Cannot determine the kernel page size from getconf or /proc/self/smaps"
PAGES=$((SIZE_MB * 1048576 / PAGE_SIZE))
DATA_BYTES=$((PAGES * PAGE_SIZE))
# Representative of anonymous memory: mostly compressible, some zero-filled
# and some incompressible pages.
COMP_PAGES=$((PAGES * 6 / 10))
ZERO_PAGES=$((PAGES * 2 / 10))
RAND_PAGES=$((PAGES - COMP_PAGES - ZERO_PAGES))
avail_kb=$(awk '$1 == "MemAvailable:" { print $2 }' /proc/meminfo 2>/dev/null)
case "$avail_kb" in
    ''|*[!0-9]*) test_result_finish FAIL "Cannot read MemAvailable from /proc/meminfo" ;;
esac
if [ "$avail_kb" -lt $((SIZE_MB * 3 * 1024)) ]; then
    test_result_finish SKIP "MemAvailable is ${avail_kb} kB, $((SIZE_MB * 3 * 1024)) kB is needed for --size-mb $SIZE_MB, lower --size-mb"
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
trap 'test_result_finish FAIL "zram KPI measurement interrupted"' HUP INT TERM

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

zram_hot_add || test_result_finish FAIL "Reading $ZRAM_CONTROL_DIR/hot_add did not create a zram device"
ZID=$ZRAM_NEW_ID
ZDEV="/dev/zram$ZID"
OFFERED=$(zram_algorithms "$ZID" | tr '\n' ' ')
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
    test_result_finish FAIL "Cannot write the $DATA_BYTES byte dataset under $OUT_DIR"
REF_DIGEST=$("$DIGEST" <"$DATASET" | awk '{ print $1 }')
# Read the source once so write timings measure zram, not the source storage.
cat "$DATASET" >/dev/null

IOFLAG_R=""
DIRECT_NOTE="page cache flushed before reads"
if zram_init "$ZID" "${SELECTED%% *}" "$DATA_BYTES" &&
   dd if=/dev/zero of="$ZDEV" bs="$PAGE_SIZE" count=1 2>/dev/null &&
   dd if="$ZDEV" of=/dev/null bs="$PAGE_SIZE" count=1 iflag=direct 2>/dev/null; then
    IOFLAG_R="iflag=direct"
    DIRECT_NOTE="direct I/O reads"
fi
zram_reset_wait "$ZID" || test_result_finish FAIL "zram$ZID did not reset within 10 s after the direct I/O probe, it is still open or holds data"
log_info "Measuring $SELECTED with $PAGES pages of $PAGE_SIZE bytes, $RUNS runs each, $DIRECT_NOTE"

# mbps <bytes> <start-ns> <end-ns>
# Print MiB/s with two decimals. Returns 1 when the interval is not positive,
# which happens when a run is shorter than the clock resolution (10 ms with
# the /proc/uptime fallback of get_clock_ns).
mbps() {
    awk -v b="$1" -v s="$2" -v e="$3" 'BEGIN { d = (e - s) / 1e9; if (d <= 0) exit 1; printf "%.2f\n", b / 1048576 / d }'
}

# median <values...>
median() {
    printf '%s\n' "$@" | sort -n | awk '{ v[NR] = $1 } END { if (NR % 2) print v[(NR + 1) / 2]; else printf "%.2f", (v[NR / 2] + v[NR / 2 + 1]) / 2 }'
}

printf 'algorithm\truns\tcompression_ratio\tmemory_saving_ratio\tsame_pages\thuge_pages\twrite_mibps_median\tread_mibps_median\n' >"$KPI_TSV"
for alg in $SELECTED; do
    writes=""
    reads=""
    run=1
    alg_ok=1
    while [ "$run" -le "$RUNS" ]; do
        zram_reset_wait "$ZID" || { test_result_record FAIL "$alg: zram$ZID did not reset within 10 s before run $run"; alg_ok=0; break; }
        zram_init "$ZID" "$alg" "$DATA_BYTES" || { test_result_record FAIL "$ZRAM_REASON"; alg_ok=0; break; }
        t0=$(get_clock_ns) || test_result_finish FAIL "No clock source for throughput measurement"
        dd if="$DATASET" of="$ZDEV" bs="$PAGE_SIZE" count="$PAGES" conv=fsync 2>"$OUT_DIR/dd-write.log" ||
            { test_result_record FAIL "$alg: write failed: $(tail -n 1 "$OUT_DIR/dd-write.log")"; alg_ok=0; break; }
        t1=$(get_clock_ns)
        [ -n "$IOFLAG_R" ] || zram_drop_device_cache "$ZDEV" || true
        # Time the zram read alone. The digest runs in a separate untimed
        # pass, so a slow hash cannot lower the read figure.
        t2=$(get_clock_ns)
        # shellcheck disable=SC2086 # Optional dd flag is intentionally split.
        dd if="$ZDEV" of=/dev/null bs="$PAGE_SIZE" count="$PAGES" $IOFLAG_R 2>"$OUT_DIR/dd-read.log" ||
            { test_result_record FAIL "$alg: read failed: $(tail -n 1 "$OUT_DIR/dd-read.log")"; alg_ok=0; break; }
        t3=$(get_clock_ns)
        [ -n "$IOFLAG_R" ] || zram_drop_device_cache "$ZDEV" || true
        # shellcheck disable=SC2086 # Optional dd flag is intentionally split.
        back=$(dd if="$ZDEV" bs="$PAGE_SIZE" count="$PAGES" $IOFLAG_R 2>>"$OUT_DIR/dd-read.log" | "$DIGEST" | awk '{ print $1 }')
        if [ "$back" != "$REF_DIGEST" ]; then
            test_result_record FAIL "$alg: run $run read back different data ($back, expected $REF_DIGEST)"
            alg_ok=0
            break
        fi
        if w_run=$(mbps "$DATA_BYTES" "$t0" "$t1") && r_run=$(mbps "$DATA_BYTES" "$t2" "$t3"); then
            writes="$writes $w_run"
            reads="$reads $r_run"
        else
            log_warn "$alg run $run finished within the clock resolution, its throughput is not counted"
        fi
        run=$((run + 1))
    done
    [ "$alg_ok" -eq 1 ] || continue
    zram_log_stats "$ZID" "$alg"
    if [ -z "$writes" ]; then
        if [ -n "$MIN_WRITE_MBPS$MIN_READ_MBPS" ]; then
            test_result_record FAIL "$alg: no run lasted longer than the clock resolution, raise --size-mb to measure throughput against the requested thresholds"
            continue
        fi
        writes=" unmeasured"
        reads=" unmeasured"
    fi
    orig=$(zram_mm_stat_field "$ZID" orig_data_size || printf '0\n')
    compr=$(zram_mm_stat_field "$ZID" compr_data_size || printf '0\n')
    used=$(zram_mm_stat_field "$ZID" mem_used_total || printf '0\n')
    same=$(zram_mm_stat_field "$ZID" same_pages || printf '0\n')
    huge=$(zram_mm_stat_field "$ZID" huge_pages || printf '0\n')
    stored=$(((PAGES - same) * PAGE_SIZE))
    ratio=$(awk -v o="$stored" -v c="$compr" 'BEGIN { if (c > 0) printf "%.2f", o / c; else print "0" }')
    saving=$(awk -v o="$orig" -v u="$used" 'BEGIN { if (u > 0) printf "%.2f", o / u; else print "0" }')
    if [ "$writes" = " unmeasured" ]; then
        w_med=unmeasured
        r_med=unmeasured
    else
        # shellcheck disable=SC2086 # Space-separated measurement lists.
        w_med=$(median $writes)
        # shellcheck disable=SC2086 # Space-separated measurement lists.
        r_med=$(median $reads)
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$alg" "$RUNS" "$ratio" "$saving" "$same" "$huge" "$w_med" "$r_med" >>"$KPI_TSV"
    log_info "[KPI] $alg compression_ratio=$ratio memory_saving_ratio=$saving write_mibps=$w_med (runs:$writes) read_mibps=$r_med (runs:$reads)"

    gate_fail=""
    if [ -n "$MIN_RATIO" ] && awk -v v="$ratio" -v m="$MIN_RATIO" 'BEGIN { exit !(v < m) }'; then
        gate_fail="$gate_fail compression ratio $ratio < $MIN_RATIO"
    fi
    if [ -n "$MIN_WRITE_MBPS" ] && awk -v v="$w_med" -v m="$MIN_WRITE_MBPS" 'BEGIN { exit !(v < m) }'; then
        gate_fail="$gate_fail write $w_med MiB/s < $MIN_WRITE_MBPS"
    fi
    if [ -n "$MIN_READ_MBPS" ] && awk -v v="$r_med" -v m="$MIN_READ_MBPS" 'BEGIN { exit !(v < m) }'; then
        gate_fail="$gate_fail read $r_med MiB/s < $MIN_READ_MBPS"
    fi
    if [ -n "$gate_fail" ]; then
        test_result_record FAIL "$alg below KPI threshold:$gate_fail"
    else
        test_result_record PASS "$alg: compression ratio $ratio, memory saving $saving, write $w_med MiB/s, read $r_med MiB/s"
    fi
done

log_info "KPI table: $KPI_TSV"
while IFS= read -r kpi_line; do
    log_info "[KPI] $kpi_line"
done <"$KPI_TSV"

if ! zram_release_owned; then
    test_result_record FAIL "Test-owned zram$ZID could not be reset and removed"
fi
test_result_finish
