#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# KPI: dma_map/dma_unmap latency of an IOMMU-attached platform device measured
# with the kernel DMA map benchmark, per granule, thread count and direction.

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
# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_dma_map_benchmark.sh"

TESTNAME="IOMMU_DMA_Map_Benchmark_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

GRANULES="1 511 512"
THREADS="1 auto"
DIRECTIONS="bidirectional to-device from-device"
DMA_BITS=32
SECONDS_RUN=3
SAMPLES=3
WARMUP_SECONDS=1
DEVICE=""
MAP_MODE=single
MAX_MAP_NS=""
MAX_UNMAP_NS=""
# num_free_entries is a system-wide DMA-API debug counter other drivers move
# too, so a mapping leak is a drop larger than this many entries.
FREE_ENTRIES_SLACK=64
FAULT_REGEX='dma_map_benchmark|map_benchmark|arm-smmu|iommu|DMA-API'
CLIENT="$TOOLS/dma_map_benchmark.py"
# May hold an interpreter plus arguments (host tests), so it is expanded unquoted.
PYTHON=${DMB_PYTHON:-python3}
OUT_DIR=""
CLEANED=0

usage() {
    cat <<EOF2
Usage: $0 [options]
  --granules "LIST"     pages per mapping (1..1024), default "$GRANULES"
  --threads "LIST"      benchmark threads, "auto" = online CPUs, default "$THREADS"
  --directions "LIST"   bidirectional to-device from-device, default all
  --dma-bits N          DMA mask bits set during the run, default $DMA_BITS
  --seconds N           seconds per sample (1..300), default $SECONDS_RUN
  --samples N           measured samples per cell, default $SAMPLES
  --warmup-seconds N    one discarded run before the matrix, default $WARMUP_SECONDS
  --map-mode single|sg  dma_map_single or dma_map_sg, default $MAP_MODE
  --device NAME         platform device to bind (it is unbound from its
                        current driver and restored on exit); default is the
                        first unbound IOMMU-attached platform device
  --max-map-ns N        optional goal: median map latency per cell
  --max-unmap-ns N      optional goal: median unmap latency per cell
  --help
EOF2
}

in_range() {
    is_uint "$1" || return 1
    if [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]; then
        return 0
    fi
    return 1
}

# cell_stats <values in 100 ns units>
# Set CS_MED, CS_MIN and CS_MAX in nanoseconds.
cell_stats() {
    # shellcheck disable=SC2086
    cs_out=$(dmb_stats $1)
    IFS=' ' read -r cs_a cs_b cs_c <<EOF3
$cs_out
EOF3
    CS_MED=$((cs_a * 100))
    CS_MIN=$((cs_b * 100))
    CS_MAX=$((cs_c * 100))
}

is_uint() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --granules) GRANULES="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --threads) THREADS="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --directions) DIRECTIONS="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --dma-bits) DMA_BITS="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --seconds) SECONDS_RUN="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --samples) SAMPLES="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --warmup-seconds) WARMUP_SECONDS="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --map-mode) MAP_MODE="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --device) DEVICE="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --max-map-ns) MAX_MAP_NS="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --max-unmap-ns) MAX_UNMAP_NS="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done

for v in DMA_BITS SECONDS_RUN SAMPLES WARMUP_SECONDS; do
    eval "val=\${$v}"
    is_uint "$val" || test_result_finish FAIL "Invalid $v '$val', expected an unsigned integer"
done
if ! in_range "$SECONDS_RUN" 1 300; then
    test_result_finish FAIL "Invalid --seconds $SECONDS_RUN, the driver accepts 1..300"
fi
[ "$SAMPLES" -ge 1 ] || test_result_finish FAIL "Invalid --samples 0"
for g in $GRANULES; do
    if ! in_range "$g" 1 1024; then
        test_result_finish FAIL "Invalid granule '$g', the driver accepts 1..1024"
    fi
done
for t in $THREADS; do
    [ "$t" = auto ] && continue
    if ! in_range "$t" 1 1024; then
        test_result_finish FAIL "Invalid thread count '$t', expected auto or 1..1024"
    fi
done
for d in $DIRECTIONS; do
    case "$d" in
        bidirectional|to-device|from-device) ;;
        *) test_result_finish FAIL "Invalid direction '$d'" ;;
    esac
done
case "$MAP_MODE" in
    single|sg) ;;
    *) test_result_finish FAIL "Invalid --map-mode '$MAP_MODE', expected single or sg" ;;
esac
[ -z "$GRANULES" ] && test_result_finish FAIL "Empty --granules"
[ -z "$THREADS" ] && test_result_finish FAIL "Empty --threads"
[ -z "$DIRECTIONS" ] && test_result_finish FAIL "Empty --directions"
for v in MAX_MAP_NS MAX_UNMAP_NS; do
    eval "val=\${$v}"
    if [ -n "$val" ]; then
        is_uint "$val" || test_result_finish FAIL "Invalid goal $v '$val'"
    fi
done

cleanup() {
    [ "$CLEANED" -eq 1 ] && return 0
    CLEANED=1
    if [ -n "$DMB_DEV" ]; then
        if dmb_unbind; then
            log_info "Cleanup: $DMB_DEV unbound from $DMB_DRIVER, driver_override and previous driver restored"
        else
            log_fail "Cleanup: could not restore every state of $DMB_DEV (driver_override or previous driver)"
            test_result_record FAIL "Cleanup could not restore the state of $DMB_DEV" || true
            if [ "${TEST_RESULT_FINALIZED:-0}" -eq 1 ]; then
                printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
            fi
        fi
    fi
}
trap 'cleanup' EXIT
trap 'cleanup; test_result_finish FAIL "interrupted"' HUP INT TERM

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies python3 awk sort grep readlink; then
    test_result_finish SKIP "Image-provided utilities python3 awk sort grep readlink are unavailable for the DMA map benchmark client"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence directory under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "kernel: $(uname -r 2>/dev/null) cpus=$(online_cpu_count)"

# Prerequisites, device selection and bind (SKIP/FAIL finish the test).
dmb_prepare "$DEVICE" "$OUT_DIR"
target=$DMB_TARGET
mark=$DMB_MARK
node="$DMB_DEBUGFS/dma_map_benchmark"
log_info "Benchmark node $node ready for $target, map mode $MAP_MODE, dma_bits $DMA_BITS, ${SECONDS_RUN}s x $SAMPLES samples, warm-up ${WARMUP_SECONDS}s"

ncpu=$(online_cpu_count)
thread_list=""
for t in $THREADS; do
    [ "$t" = auto ] && t=$ncpu
    case " $thread_list " in
        *" $t "*) ;;
        *) thread_list="$thread_list $t" ;;
    esac
done
log_info "Matrix: granules='$GRANULES' threads='$thread_list' directions='$DIRECTIONS'"

# run_client <granule> <threads> <dir> <seconds>; line in $OUT_DIR/last.txt
run_client() {
    # shellcheck disable=SC2086
    if command -v timeout >/dev/null 2>&1; then
        timeout $(($4 + 120)) $PYTHON "$CLIENT" --node-path "$node" --granule "$1" --threads "$2" --dir "$3" --seconds "$4" --dma-bits "$DMA_BITS" --mode "$MAP_MODE" >"$OUT_DIR/last.txt" 2>&1
    else
        $PYTHON "$CLIENT" --node-path "$node" --granule "$1" --threads "$2" --dir "$3" --seconds "$4" --dma-bits "$DMA_BITS" --mode "$MAP_MODE" >"$OUT_DIR/last.txt" 2>&1
    fi
}

# Warm-up: one discarded run touches the page allocator and IOMMU page tables.
if [ "$WARMUP_SECONDS" -gt 0 ]; then
    for first_granule in $GRANULES; do break; done
    run_client "$first_granule" 1 bidirectional "$WARMUP_SECONDS"
    log_info "Warm-up (discarded): $(cat "$OUT_DIR/last.txt")"
fi

api_err0=$(dmb_api_read error_count || true)
api_free0=$(dmb_api_read num_free_entries || true)
if [ -n "$api_err0" ]; then
    log_info "DMA-API debug present: error_count=$api_err0 num_free_entries=${api_free0:-n/a}"
else
    log_info "DMA-API debug (CONFIG_DMA_API_DEBUG) not present, error_count and leak checks not applicable"
fi

TSV="$OUT_DIR/kpi.tsv"
printf 'granule\tthreads\tdir\tdma_bits\tsamples\tmap_ns_median\tmap_ns_min\tmap_ns_max\tunmap_ns_median\tunmap_ns_min\tunmap_ns_max\tmap_stddev_ns_median\tunmap_stddev_ns_median\n' >"$TSV"
log_info "KPI unit: nanoseconds per dma_map/dma_unmap call (kernel reports 100 ns units), workload: $MAP_MODE mode, ${SECONDS_RUN}s per sample"

cells=0
for g in $GRANULES; do
    for t in $thread_list; do
        for d in $DIRECTIONS; do
            cells=$((cells + 1))
            cell="granule=$g threads=$t dir=$d"
            maps=""; unmaps=""; mstd=""; ustd=""
            s=0
            bad=""
            while [ "$s" -lt "$SAMPLES" ]; do
                s=$((s + 1))
                run_client "$g" "$t" "$d" "$SECONDS_RUN"
                crc=$?
                line=$(cat "$OUT_DIR/last.txt")
                rc=$(dmb_field rc "$line" || true)
                if [ "$crc" -ne 0 ] || [ "$rc" != 0 ]; then
                    bad="client exit $crc, ioctl rc=${rc:-?} errno=$(dmb_field errname "$line" || true): $line"
                    break
                fi
                m=$(dmb_field map_100ns "$line" || true)
                u=$(dmb_field unmap_100ns "$line" || true)
                ms=$(dmb_field map_stddev "$line" || true)
                us=$(dmb_field unmap_stddev "$line" || true)
                if ! is_uint "$m" || ! is_uint "$u" || ! is_uint "$ms" || ! is_uint "$us"; then
                    bad="unparsable result line: $line"
                    break
                fi
                log_info "  $cell sample $s: map=$((m * 100))ns unmap=$((u * 100))ns map_stddev=$((ms * 100))ns unmap_stddev=$((us * 100))ns"
                if [ "$m" -gt 1000000000000 ] || [ "$u" -gt 1000000000000 ]; then
                    bad="negative or overflowed latency (map=$m unmap=$u in 100 ns units)"
                    break
                fi
                maps="$maps $m"; unmaps="$unmaps $u"; mstd="$mstd $ms"; ustd="$ustd $us"
            done
            if [ -n "$bad" ]; then
                test_result_record FAIL "$cell: $bad"
                continue
            fi
            cell_stats "$maps"; mmed=$CS_MED; mmin=$CS_MIN; mmax=$CS_MAX
            cell_stats "$unmaps"; umed=$CS_MED; umin=$CS_MIN; umax=$CS_MAX
            cell_stats "$mstd"; msmed=$CS_MED
            cell_stats "$ustd"; usmed=$CS_MED
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$g" "$t" "$d" "$DMA_BITS" "$SAMPLES" "$mmed" "$mmin" "$mmax" "$umed" "$umin" "$umax" "$msmed" "$usmed" >>"$TSV"
            log_info "  $cell median map=${mmed}ns [${mmin}..${mmax}] unmap=${umed}ns [${umin}..${umax}]"
            verdict=""
            # Latency is quantised to 100 ns per call: below that the kernel
            # reports 0. A 2M-sized mapping always costs more, so only there
            # a zero is a measurement defect; for one page both zero means
            # no data.
            if [ "$mmed" -eq 0 ] && [ "$umed" -eq 0 ]; then
                verdict="map and unmap median latency are both 0 ns, no data measured"
            elif [ "$g" -ge 511 ] && { [ "$mmed" -eq 0 ] || [ "$umed" -eq 0 ]; }; then
                verdict="zero median latency (map=${mmed}ns unmap=${umed}ns) for a $g-page mapping"
            fi
            if [ -z "$verdict" ] && [ -n "$MAX_MAP_NS" ] && [ "$mmed" -gt "$MAX_MAP_NS" ]; then
                verdict="median map ${mmed}ns exceeds goal ${MAX_MAP_NS}ns"
            fi
            if [ -z "$verdict" ] && [ -n "$MAX_UNMAP_NS" ] && [ "$umed" -gt "$MAX_UNMAP_NS" ]; then
                verdict="median unmap ${umed}ns exceeds goal ${MAX_UNMAP_NS}ns"
            fi
            if [ -n "$verdict" ]; then
                test_result_record FAIL "$cell: $verdict"
            else
                test_result_record PASS "$cell: median map=${mmed}ns unmap=${umed}ns over $SAMPLES samples"
            fi
        done
    done
done

log_info "KPI table (ns per call, kernel resolution 100 ns):"
log_file_with_label KPI-TABLE "$TSV" 80
{
    printf 'kernel\t%s\n' "$(uname -r 2>/dev/null)"
    printf 'machine\t%s\n' "$(uname -m 2>/dev/null)"
    printf 'device\t%s\n' "$target"
    printf 'cpus\t%s\n' "$ncpu"
    printf 'map_mode\t%s\n' "$MAP_MODE"
    printf 'seconds\t%s\n' "$SECONDS_RUN"
} >"$OUT_DIR/provenance.tsv"
mkdir -p "$PWD/results" 2>/dev/null || true
cp "$TSV" "$PWD/results/$TESTNAME.kpi.tsv" 2>/dev/null || true

# DMA-API debug: no new errors, no leaked mappings after the whole matrix.
if [ -n "$api_err0" ]; then
    api_err1=$(dmb_api_read error_count || true)
    api_free1=$(dmb_api_read num_free_entries || true)
    log_info "DMA-API debug after: error_count $api_err0 -> ${api_err1:-?}, num_free_entries ${api_free0:-n/a} -> ${api_free1:-?}"
    if [ -z "$api_err1" ]; then
        log_warn "DMA-API error_count unreadable after the run, error growth unverified"
    elif [ "$api_err1" -gt "$api_err0" ]; then
        test_result_record FAIL "DMA-API debug error_count grew $api_err0 -> $api_err1 during the benchmark"
    else
        test_result_record PASS "DMA-API debug error_count unchanged at $api_err1"
    fi
    if [ -n "$api_free0" ] && [ -n "$api_free1" ]; then
        if [ "$api_free1" -lt $((api_free0 - FREE_ENTRIES_SLACK)) ]; then
            test_result_record FAIL "DMA-API num_free_entries fell $api_free0 -> $api_free1 (more than $FREE_ENTRIES_SLACK), mappings leaked"
        else
            test_result_record PASS "DMA-API num_free_entries $api_free0 -> $api_free1, no mapping leak"
        fi
    fi
fi

# Kernel evidence of the window, after the benchmark.
if [ -n "$mark" ] && kernel_log_since "$mark" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    kernel_log_filter_faults "$OUT_DIR/kernel-during-test.log" "$FAULT_REGEX" >"$OUT_DIR/kernel-faults.log" || true
    grep -E 'Unhandled (context|stream) fault|arm-smmu.*(fault|error)|DMA-API: |dma_map_benchmark: .*(failed|invalid)|dma_map_(single|sg) failed' "$OUT_DIR/kernel-during-test.log" >"$OUT_DIR/kernel-smmu.log" 2>/dev/null || true
    if [ -s "$OUT_DIR/kernel-faults.log" ] || [ -s "$OUT_DIR/kernel-smmu.log" ]; then
        log_file_with_label KERNEL-FAULTS "$OUT_DIR/kernel-faults.log" 60
        log_file_with_label KERNEL-SMMU "$OUT_DIR/kernel-smmu.log" 60
        test_result_record FAIL "Kernel log shows IOMMU, DMA-API or benchmark faults during the run (blocks above)"
    else
        test_result_record PASS "No IOMMU context fault, DMA-API warning or benchmark fault in the kernel log window"
    fi
else
    log_warn "Kernel log window unavailable (dmesg not readable), faults unverified"
fi

cleanup
if [ "$cells" -eq 0 ]; then
    test_result_finish FAIL "No benchmark cell ran"
fi
test_result_finish
