#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the CMA areas and every DMA-BUF heap that exports one: the boot
# record of each area matches CmaTotal and lies in System RAM outside no-map
# carveouts, invalid DMA_HEAP_IOCTL_ALLOC requests are rejected with the
# documented errno without touching the area, an oversized request fails with
# ENOMEM, the area can be exhausted with zeroed, non-overlapping buffers, and
# it is fully reusable after release, cycle after cycle.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_dmabuf.sh"

TESTNAME="CMA_Heap_Lifecycle_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

BUFFER_KB=1024
CYCLES=3
HEAP=""

usage() {
    cat <<EOF
Usage: $0 [--buffer-kb KB] [--cycles N] [--heap NAME] [--help]

  --buffer-kb  Buffer size for the exhaustion cycles, a multiple of the page
               size in KiB from 4 to 16384 (default $BUFFER_KB).
  --cycles     Exhaust and release cycles per heap, 1 to 50 (default $CYCLES).
  --heap       Test only /dev/dma_heap/NAME (NAME or the full path) instead of every CMA heap.

Needs root: the DMA heaps, /proc/iomem addresses and the kernel log.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --buffer-kb|--cycles|--heap)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
            case "$1" in
                --buffer-kb) BUFFER_KB=$2 ;;
                --cycles) CYCLES=$2 ;;
                --heap) HEAP=$2 ;;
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

PAGE_KB=$(($(getconf PAGESIZE 2>/dev/null || echo 4096) / 1024))
if ! is_unsigned_number "$BUFFER_KB" || [ "$BUFFER_KB" -lt 4 ] || [ "$BUFFER_KB" -gt 16384 ] ||
   [ $((BUFFER_KB % PAGE_KB)) -ne 0 ]; then
    test_result_finish FAIL "--buffer-kb must be a multiple of the ${PAGE_KB} KiB page from 4 to 16384, got '$BUFFER_KB'"
fi
if ! is_unsigned_number "$CYCLES" || [ "$CYCLES" -lt 1 ] || [ "$CYCLES" -gt 50 ]; then
    test_result_finish FAIL "--cycles must be an integer from 1 to 50, got '$CYCLES'"
fi
HEAP=${HEAP#/dev/dma_heap/}
case "$HEAP" in
    *[!A-Za-z0-9,._+@-]*) test_result_finish FAIL "--heap must be a /dev/dma_heap entry name, got '$HEAP'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed sort grep cat; then
    test_result_finish SKIP "Image-provided utilities for the CMA heap check are unavailable (awk sed sort grep cat)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
# Seed the clock before the first step so console timestamps can be
# correlated with the lab and kernel logs; every duration stays monotonic.
ensure_reasonable_clock || log_warn "The system clock is still implausible after ensure_reasonable_clock: $(date 2>/dev/null)"
wait_for_time_sync || :
log_info "Clock: $(date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null), uptime $(cut -d' ' -f1 /proc/uptime 2>/dev/null) s"

if [ "$(id -u)" -ne 0 ]; then
    test_result_finish SKIP "The CMA heap check needs root for /dev/dma_heap, /proc/iomem addresses and the kernel log"
fi
if ! CMA_TOTAL_KB=$(meminfo_kb CmaTotal) || [ "$CMA_TOTAL_KB" -eq 0 ]; then
    test_result_finish SKIP "/proc/meminfo reports no CmaTotal, the kernel has no CMA area (CONFIG_CMA and a cma= size, CONFIG_CMA_SIZE_MBYTES or a reusable shared-dma-pool node are needed)"
fi
if ! PYTHON=$(dmabuf_heap_find_python); then
    test_result_finish SKIP "Python 3 is not installed, the DMA_HEAP_IOCTL_ALLOC client needs it"
fi
if [ -n "$HEAP" ]; then
    [ -c "/dev/dma_heap/$HEAP" ] || test_result_finish FAIL "--heap $HEAP: /dev/dma_heap/$HEAP is not a character device, available: $(dmabuf_heap_names)"
    printf '/dev/dma_heap/%s\n' "$HEAP" >"$OUT_DIR/heaps.txt"
elif ! dmabuf_cma_heap_paths >"$OUT_DIR/heaps.txt"; then
    test_result_finish SKIP "CmaTotal is $CMA_TOTAL_KB kB but no /dev/dma_heap entry exports a CMA area (CONFIG_DMABUF_HEAPS_CMA), available: $(dmabuf_heap_names)"
fi
log_info "CmaTotal $CMA_TOTAL_KB kB, CMA heaps: $(tr '\n' ' ' <"$OUT_DIR/heaps.txt")"

# Area placement: the boot records of the CMA areas against CmaTotal,
# System RAM and the no-map carveouts, three independent sources.
if memmap_iomem_capture "$OUT_DIR/iomem"; then
    if kernel_boot_log_capture "$OUT_DIR/boot-kernel.log" && memmap_cma_boot_areas "$OUT_DIR/boot-kernel.log" >"$OUT_DIR/cma-areas.txt"; then
        boot_kb=$(awk '{ s += ($2 - $1 + 1) / 1024 } END { printf "%.0f\n", s }' "$OUT_DIR/cma-areas.txt")
        memmap_ranges_hex "$OUT_DIR/cma-areas.txt" >"$OUT_DIR/cma-areas-hex.txt"
        log_file_with_label cma-area "$OUT_DIR/cma-areas-hex.txt" 40
        log_info "[CMA-AREA] sum=$boot_kb kB CmaTotal=$CMA_TOTAL_KB kB"
        if [ "$boot_kb" -eq "$CMA_TOTAL_KB" ]; then
            test_result_record PASS "The $(wc -l <"$OUT_DIR/cma-areas.txt" | tr -d ' ') CMA areas reported at boot add up to CmaTotal ($CMA_TOTAL_KB kB)"
        else
            test_result_record FAIL "The CMA areas reported at boot add up to $boot_kb kB but /proc/meminfo CmaTotal is $CMA_TOTAL_KB kB, see $OUT_DIR/cma-areas.txt"
        fi
        rmem_boot_regions "$OUT_DIR/boot-kernel.log" | awk -F'|' '$4 == "nomap" { print $2, $3 }' >"$OUT_DIR/nomap.ranges"
        memmap_ranges_hex "$OUT_DIR/iomem/system-ram.ranges" >"$OUT_DIR/system-ram-hex.txt"
        memmap_ranges_hex "$OUT_DIR/nomap.ranges" >"$OUT_DIR/nomap-hex.txt"
        log_file_with_label system-ram "$OUT_DIR/system-ram-hex.txt" 40
        log_file_with_label nomap "$OUT_DIR/nomap-hex.txt" 60
        placed=0
        while read -r a_start a_end a_kind; do
            if ! range_list_covers "$OUT_DIR/iomem/system-ram.ranges" "$a_start" "$a_end"; then
                test_result_record FAIL "The $a_kind CMA area $(memmap_hex "$a_start")..$(memmap_hex "$a_end") is not inside System RAM in /proc/iomem, the page allocator cannot use it"
            elif hit=$(range_list_overlap "$OUT_DIR/nomap.ranges" "$a_start" "$a_end"); then
                test_result_record FAIL "The $a_kind CMA area $(memmap_hex "$a_start")..$(memmap_hex "$a_end") overlaps the no-map carveout $(memmap_hex "${hit% *}")..$(memmap_hex "${hit#* }")"
            else
                placed=$((placed + 1))
            fi
        done <"$OUT_DIR/cma-areas.txt"
        [ "$placed" -gt 0 ] && test_result_record PASS "$placed CMA areas lie in System RAM and outside every no-map carveout"
    else
        test_result_record SKIP "The kernel log no longer holds the boot CMA records ('cma: Reserved' or 'created CMA memory pool'), area placement was not checked"
    fi
else
    test_result_record SKIP "/proc/iomem is unreadable or hides addresses, CMA area placement was not checked"
fi

# CMA accounting comes from /proc/vmstat (every cma_alloc() counts one
# cma_alloc_success or cma_alloc_fail) and, on debug builds, from the
# per-area "used" page count in debugfs.
if ! proc_vmstat_value cma_alloc_success >/dev/null; then
    test_result_record SKIP "/proc/vmstat has no cma_alloc_success counter, allocations cannot be attributed to the CMA area"
fi
BUF_BYTES=$((BUFFER_KB * 1024))
MAX_BUFS=$((CMA_TOTAL_KB / BUFFER_KB + 2))
KMARK=$(kernel_log_mark 2>/dev/null || printf '0\n')

vm() {
    proc_vmstat_value "$1" 2>/dev/null || printf 'na\n'
}
delta() {
    case "$1$2" in
        *na*) printf 'na\n' ;;
        *) printf '%s\n' $(($2 - $1)) ;;
    esac
}

while IFS= read -r heap_path; do
    heap_name=${heap_path##*/}
    log_info "Heap $heap_name"

    # Requests dma_heap_ioctl_allocate() or dma_heap_ioctl() rejects before
    # the heap runs: no cma_alloc() call, so neither counter moves.
    for c in zero-length nonzero-fd bad-fd-flags bad-heap-flags unknown-ioctl; do
        s0=$(vm cma_alloc_success)
        f0=$(vm cma_alloc_fail)
        log_info "[RUN] $PYTHON $TOOLS/dmabuf_heap_limits.py errno --heap $heap_path --case $c"
        out=$("$PYTHON" "$TOOLS/dmabuf_heap_limits.py" errno --heap "$heap_path" --case "$c" 2>&1)
        rc=$?
        ds=$(delta "$s0" "$(vm cma_alloc_success)")
        df=$(delta "$f0" "$(vm cma_alloc_fail)")
        log_info "[ERRNO] heap=$heap_name case=$c rc=$rc client='$out' cma_alloc_success=+$ds cma_alloc_fail=+$df expected=EINVAL"
        if [ "$rc" -eq 0 ] && [ "${out##*errno=}" = EINVAL ] && { [ "$ds$df" = 00 ] || [ "$ds" = na ]; }; then
            test_result_record PASS "$heap_name: $c request rejected with EINVAL, no CMA allocation attempted"
        elif [ "$rc" -eq 0 ] && [ "${out##*errno=}" = EINVAL ]; then
            test_result_record FAIL "$heap_name: $c request returned EINVAL but cma_alloc_success moved by $ds and cma_alloc_fail by $df, the rejected request reached the CMA allocator"
        else
            test_result_record FAIL "$heap_name: $c request was not rejected with EINVAL ($out, rc $rc), drivers/dma-buf/dma-heap.c validates it before allocating"
        fi
    done

    # A request larger than every CMA area reaches cma_alloc() and fails.
    over=$(((CMA_TOTAL_KB + 1024) * 1024))
    f0=$(vm cma_alloc_fail)
    log_info "[RUN] $PYTHON $TOOLS/dmabuf_heap_limits.py errno --heap $heap_path --case oversize --size $over"
    out=$("$PYTHON" "$TOOLS/dmabuf_heap_limits.py" errno --heap "$heap_path" --case oversize --size "$over" 2>&1)
    rc=$?
    df=$(delta "$f0" "$(vm cma_alloc_fail)")
    log_info "[ERRNO] heap=$heap_name case=oversize size_kb=$((over / 1024)) rc=$rc client='$out' cma_alloc_fail=+$df expected=ENOMEM"
    if [ "$rc" -eq 0 ] && [ "${out##*errno=}" = ENOMEM ] && { [ "$df" = na ] || [ "$df" -ge 1 ]; }; then
        test_result_record PASS "$heap_name: a $((over / 1024)) kB request, larger than CmaTotal, failed with ENOMEM and counted as a CMA allocation failure"
    else
        test_result_record FAIL "$heap_name: a $((over / 1024)) kB request larger than CmaTotal ($CMA_TOTAL_KB kB) gave '$out' (rc $rc, cma_alloc_fail +$df), expected ENOMEM"
    fi

    # Exhaust the area with zeroed, distinct buffers, release them and do it
    # again: a release that does not return its pages shrinks later cycles.
    first_n=""
    cyc=1
    cyc_fail=0
    while [ "$cyc" -le "$CYCLES" ]; do
        s0=$(vm cma_alloc_success)
        res="$OUT_DIR/$heap_name-exhaust-$cyc.txt"
        log_info "[RUN] $PYTHON $TOOLS/dmabuf_heap_limits.py exhaust --heap $heap_path --size $BUF_BYTES --max $MAX_BUFS --result $res >$OUT_DIR/$heap_name-exhaust-$cyc.log 2>&1"
        "$PYTHON" "$TOOLS/dmabuf_heap_limits.py" exhaust --heap "$heap_path" --size "$BUF_BYTES" --max "$MAX_BUFS" \
            --result "$res" >"$OUT_DIR/$heap_name-exhaust-$cyc.log" 2>&1
        rc=$?
        ds=$(delta "$s0" "$(vm cma_alloc_success)")
        line=$(cat "$res" 2>/dev/null)
        n=$(printf '%s\n' "$line" | sed -n 's/^allocated=\([0-9]*\) .*/\1/p')
        stop=$(printf '%s\n' "$line" | sed -n 's/.* stop=\([A-Z0-9a-z]*\) .*/\1/p')
        log_info "[EXHAUST] heap=$heap_name cycle=$cyc rc=$rc buffer_kb=$BUFFER_KB result='$line' cma_alloc_success=+$ds CmaFree=$(meminfo_kb CmaFree 2>/dev/null) kB"
        if [ "$rc" -ne 0 ] || [ -z "$n" ] || [ "$stop" != ENOMEM ] || [ "$n" -eq 0 ]; then
            log_file_with_label "exhaust-$heap_name-$cyc" "$OUT_DIR/$heap_name-exhaust-$cyc.log" 40
        fi
        if [ "$rc" -ne 0 ] || [ -z "$n" ]; then
            test_result_record FAIL "$heap_name cycle $cyc: exhaustion failed: ${line:-no result, see $OUT_DIR/$heap_name-exhaust-$cyc.log}"
            cyc_fail=1
            break
        fi
        if [ "$stop" != ENOMEM ]; then
            test_result_record FAIL "$heap_name cycle $cyc: $n buffers of $BUFFER_KB kB were allocated without ENOMEM, more than CmaTotal ($CMA_TOTAL_KB kB) can hold"
            cyc_fail=1
            break
        fi
        if [ "$n" -eq 0 ]; then
            test_result_record FAIL "$heap_name cycle $cyc: not even one $BUFFER_KB kB buffer could be allocated from a $CMA_TOTAL_KB kB CMA area"
            cyc_fail=1
            break
        fi
        if [ "$ds" != na ] && [ "$ds" -lt "$n" ]; then
            test_result_record FAIL "$heap_name cycle $cyc: $n buffers were allocated but cma_alloc_success grew only by $ds, the heap did not allocate them from CMA"
            cyc_fail=1
        fi
        printf '%s %s %s\n' "$cyc" "$n" "$(meminfo_kb CmaFree 2>/dev/null)" >>"$OUT_DIR/$heap_name-cycles.txt"
        if [ -z "$first_n" ]; then
            first_n=$n
        elif [ "$n" -lt $((first_n - 1)) ]; then
            test_result_record FAIL "$heap_name cycle $cyc: only $n buffers fit after release, $first_n did in cycle 1, released CMA pages were not returned"
            cyc_fail=1
        fi
        cyc=$((cyc + 1))
    done
    if [ "$cyc_fail" -eq 0 ]; then
        test_result_record PASS "$heap_name: $CYCLES exhaustion cycles each held $first_n zeroed, distinct $BUFFER_KB kB buffers ($((first_n * BUFFER_KB)) of $CMA_TOTAL_KB kB) until ENOMEM and got the area back after release"
    fi
done <"$OUT_DIR/heaps.txt"

# Expected messages: every deliberate ENOMEM (oversize and exhaustion)
# prints "cma_alloc...alloc failed, req-size" from mm/cma.c. They are benign
# here; any other CMA or DMA-BUF error, warning or failure is counted.
if kernel_log_since "$KMARK" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    kernel_fault_report "$OUT_DIR/kernel-during-test.log" "$MEMMAP_FAULT_MODULES" "$OUT_DIR" "the memory suite" || :
    memmap_kernel_log_scan "$OUT_DIR/kernel-during-test.log" kernel-cma-scan "$KMARK" 'cma|dma.?buf|dma_heap' \
        'error|fail|bug|warn' 'alloc failed, req-size'
    scan_rc=$?
    if [ -s "$OUT_DIR/kernel-faults.log" ]; then
        test_result_record FAIL "Kernel faults in the memory paths were logged during the CMA heap checks, first: $(head -n 1 "$OUT_DIR/kernel-faults.log" | cut -c1-200), see $OUT_DIR/kernel-faults.log"
    elif [ "$scan_rc" -eq 0 ]; then
        test_result_record FAIL "Unexpected CMA or DMA-BUF kernel messages during the checks, first counted line: $MEMMAP_SCAN_FIRST"
    else
        test_result_record PASS "No kernel faults and no CMA or DMA-BUF errors besides the expected ENOMEM reports"
    fi
else
    test_result_record SKIP "The kernel log is unavailable, kernel faults during the checks cannot be checked"
fi

test_result_finish
