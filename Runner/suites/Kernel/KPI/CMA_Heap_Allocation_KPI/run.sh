#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# KPI: CMA DMA-BUF heap allocation latency on an idle system and while
# verifying memory clients hold most of MemAvailable. The pressure phase
# reports whether movable pages had entered the CMA area (CmaFree dropped
# against the idle phase), the case where allocations must migrate them out.
# Every allocation must succeed, read back zero and keep its written pattern.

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

TESTNAME="CMA_Heap_Allocation_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

SAMPLES=30
WARMUP=3
BUFFER_KB=4096
PRESSURE_PCT=70
MAX_MB=4096
HEAP=""
MAX_IDLE_MEDIAN_US=""
MAX_PRESSURE_MEDIAN_US=""

usage() {
    cat <<EOF
Usage: $0 [--samples N] [--warmup N] [--buffer-kb KB] [--pressure-pct P]
          [--max-mb MB] [--heap PATH] [--max-idle-median-us US]
          [--max-pressure-median-us US] [--help]

  --samples                 Measured allocations per phase, 5 to 10000 (default $SAMPLES).
  --warmup                  Unmeasured allocations first, 0 to 100 (default $WARMUP).
  --buffer-kb               Allocation size, page multiple, at most 16384 and an
                            eighth of CmaTotal (default $BUFFER_KB, lowered to fit).
  --pressure-pct            Share of MemAvailable the memory clients hold in the
                            pressure phase, 10 to 85 (default $PRESSURE_PCT).
  --max-mb                  Upper bound of that memory in MiB (default $MAX_MB).
  --heap                    CMA heap device path or /dev/dma_heap name, default the
                            first CMA heap found.
  --max-idle-median-us      Fail when the idle median is above US microseconds.
  --max-pressure-median-us  Fail when the pressure median is above US microseconds.

Without limits the KPIs are reported and the suite passes when every
allocation succeeded with intact data. Needs root and Python 3.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples|--warmup|--buffer-kb|--pressure-pct|--max-mb|--max-idle-median-us|--max-pressure-median-us)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
            is_unsigned_number "$2" || test_result_finish FAIL "$1 must be a non-negative integer, got '$2'"
            case "$1" in
                --samples) SAMPLES=$2 ;;
                --warmup) WARMUP=$2 ;;
                --buffer-kb) BUFFER_KB=$2 ;;
                --pressure-pct) PRESSURE_PCT=$2 ;;
                --max-mb) MAX_MB=$2 ;;
                --max-idle-median-us) MAX_IDLE_MEDIAN_US=$2 ;;
                --max-pressure-median-us) MAX_PRESSURE_MEDIAN_US=$2 ;;
            esac
            shift 2
            ;;
        --heap)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                test_result_finish FAIL "--heap needs a device path or /dev/dma_heap name, see --help"
            fi
            HEAP=$2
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
if [ "$SAMPLES" -lt 5 ] || [ "$SAMPLES" -gt 10000 ]; then
    test_result_finish FAIL "--samples must be 5 to 10000, got $SAMPLES"
fi
[ "$WARMUP" -le 100 ] || test_result_finish FAIL "--warmup must be 0 to 100, got $WARMUP"
if [ "$PRESSURE_PCT" -lt 10 ] || [ "$PRESSURE_PCT" -gt 85 ]; then
    test_result_finish FAIL "--pressure-pct must be 10 to 85, got $PRESSURE_PCT"
fi
if [ "$BUFFER_KB" -lt 4 ] || [ "$BUFFER_KB" -gt 16384 ]; then
    test_result_finish FAIL "--buffer-kb must be 4 to 16384, got $BUFFER_KB"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sort grep uname; then
    test_result_finish SKIP "Image-provided utilities for the KPI are unavailable (awk sort grep uname)"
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
    test_result_finish SKIP "CMA heap allocation needs root to open /dev/dma_heap"
fi
if ! PYTHON=$(dmabuf_heap_find_python); then
    test_result_finish SKIP "Python 3 is not installed, the DMA-BUF heap client needs it"
fi
if ! cma_total=$(meminfo_kb CmaTotal) || [ "$cma_total" -eq 0 ]; then
    test_result_finish SKIP "The kernel has no CMA area (CmaTotal absent or 0 in /proc/meminfo, CONFIG_CMA or cma= not set)"
fi
if [ -z "$HEAP" ]; then
    HEAP=$(dmabuf_cma_heap_paths | head -n 1)
    [ -n "$HEAP" ] || test_result_finish SKIP "No CMA DMA-BUF heap is exposed (/dev/dma_heap: $(dmabuf_heap_names)), CONFIG_DMABUF_HEAPS_CMA is needed"
else
    case "$HEAP" in
        */*) ;;
        *) HEAP="/dev/dma_heap/$HEAP" ;;
    esac
    [ -c "$HEAP" ] || test_result_finish FAIL "--heap $HEAP is not a character device, available: $(dmabuf_heap_names)"
fi

PAGE_KB=$(($(getconf PAGESIZE 2>/dev/null || echo 4096) / 1024))
cap_kb=$((cma_total / 8 / PAGE_KB * PAGE_KB))
if [ "$cap_kb" -lt "$PAGE_KB" ]; then
    test_result_finish SKIP "CmaTotal is $cma_total kB, too small for a measured allocation of one page within an eighth of the area"
fi
if [ "$BUFFER_KB" -gt "$cap_kb" ]; then
    log_info "Allocation lowered from $BUFFER_KB kB to $cap_kb kB, an eighth of CmaTotal ($cma_total kB)"
    BUFFER_KB=$cap_kb
fi
BUFFER_KB=$((BUFFER_KB / PAGE_KB * PAGE_KB))
BYTES=$((BUFFER_KB * 1024))
CYCLES=$((WARMUP + SAMPLES))

cleanup() {
    if [ -n "${MEM_PRESSURE_PIDS:-}" ]; then
        mem_pressure_stop 30 >/dev/null 2>&1
        MEM_PRESSURE_PIDS=""
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "CMA heap allocation KPI interrupted"' HUP INT TERM

KMARK=$(kernel_log_mark 2>/dev/null || printf '0\n')
KPI="$OUT_DIR/cma_heap_allocation_kpi.tsv"
printf 'phase\tsamples\tmin_us\tmedian_us\tmax_us\tcma_free_kb\tpgmigrate_success\tcma_alloc_success\tcma_alloc_fail\n' >"$KPI"
PHASE_MEDIAN=""
PHASE_MIGRATED=na
PHASE_CMA_FREE=na

# measure_phase <phase>
# Run WARMUP+SAMPLES verified allocations, keep the measured samples in
# microseconds and append the phase row to the KPI table.
measure_phase() {
    mp_dir="$OUT_DIR/$1"
    mkdir -p "$mp_dir"
    mp_free=$(meminfo_kb CmaFree 2>/dev/null || printf 'na\n')
    mp_pg=$(proc_vmstat_value pgmigrate_success 2>/dev/null || printf 'na\n')
    mp_ok=$(proc_vmstat_value cma_alloc_success 2>/dev/null || printf 'na\n')
    mp_bad=$(proc_vmstat_value cma_alloc_fail 2>/dev/null || printf 'na\n')
    mp_stall=$(proc_vmstat_stall_counters)
    log_info "[COUNTERS] $1 before: CmaFree=$mp_free kB pgmigrate_success=$mp_pg cma_alloc_success=$mp_ok cma_alloc_fail=$mp_bad $mp_stall"
    log_info "[RUN] $1: $PYTHON $TOOLS/dmabuf_heap_cycle.py --heap $HEAP --size $BYTES --id 7 --cycles $CYCLES --latency-out $mp_dir/latency-ns.txt --result $mp_dir/result.txt >$mp_dir/client.log 2>&1"
    "$PYTHON" "$TOOLS/dmabuf_heap_cycle.py" --heap "$HEAP" --size "$BYTES" --id 7 --cycles "$CYCLES" \
        --latency-out "$mp_dir/latency-ns.txt" --result "$mp_dir/result.txt" >"$mp_dir/client.log" 2>&1
    mp_rc=$?
    mp_res=$(cat "$mp_dir/result.txt" 2>/dev/null)
    log_info "[CLIENT] $1: exit $mp_rc, ${mp_res:-no result}"
    if [ "$mp_rc" -ne 0 ]; then
        log_file_with_label "client-$1" "$mp_dir/client.log" 60
        test_result_record FAIL "$1: CMA allocations from $HEAP failed (exit $mp_rc): ${mp_res:-no result, see $mp_dir/client.log}"
        return 1
    fi
    awk -v w="$WARMUP" 'NR > w { printf "%.3f\n", $1 / 1000 }' "$mp_dir/latency-ns.txt" >"$mp_dir/latency-us.txt"
    mp_d_pg=na
    mp_d_ok=na
    mp_d_bad=na
    [ "$mp_pg" = na ] || mp_d_pg=$(($(proc_vmstat_value pgmigrate_success) - mp_pg))
    [ "$mp_ok" = na ] || mp_d_ok=$(($(proc_vmstat_value cma_alloc_success) - mp_ok))
    [ "$mp_bad" = na ] || mp_d_bad=$(($(proc_vmstat_value cma_alloc_fail) - mp_bad))
    log_info "[COUNTERS] $1 after: CmaFree=$(meminfo_kb CmaFree 2>/dev/null || printf 'na') kB pgmigrate_success=+$mp_d_pg cma_alloc_success=+$mp_d_ok cma_alloc_fail=+$mp_d_bad $(proc_vmstat_stall_counters "$mp_stall")"
    log_file_with_label "latency-$1-us" "$mp_dir/latency-us.txt" 120
    if ! mp_stats=$(numeric_min_median_max "$mp_dir/latency-us.txt"); then
        test_result_record FAIL "$1: no latency sample was recorded although $mp_res"
        return 1
    fi
    # shellcheck disable=SC2086 # Split "count min median max".
    set -- "$1" $mp_stats
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$mp_free" "$mp_d_pg" "$mp_d_ok" "$mp_d_bad" >>"$KPI"
    log_info "[KPI] cma_heap_alloc_${1}_median_us=$4 min_us=$3 max_us=$5 samples=$2 size_kb=$BUFFER_KB cma_free_kb=$mp_free pgmigrate_success=+$mp_d_pg cma_alloc_success=+$mp_d_ok cma_alloc_fail=+$mp_d_bad"
    PHASE_MEDIAN=$4
    PHASE_MIGRATED=$mp_d_pg
    PHASE_CMA_FREE=$mp_free
    if [ "$2" -ne "$SAMPLES" ]; then
        test_result_record FAIL "$1: $2 latency samples recorded, $SAMPLES expected"
        return 1
    fi
    if [ "$mp_d_bad" != na ] && [ "$mp_d_bad" -ne 0 ]; then
        test_result_record FAIL "$1: cma_alloc_fail grew by $mp_d_bad although every heap allocation returned a buffer"
        return 1
    fi
    if [ "$mp_d_ok" != na ] && [ "$mp_d_ok" -lt "$CYCLES" ]; then
        test_result_record FAIL "$1: cma_alloc_success grew by $mp_d_ok for $CYCLES heap allocations, $HEAP is not served by cma_alloc"
        return 1
    fi
    test_result_record PASS "$1: $CYCLES allocations of $BUFFER_KB kB from $HEAP succeeded, read back zero and kept their pattern (median $4 us)"
    return 0
}

# goal_check <phase> <median-us> <limit-us>
goal_check() {
    [ -n "$3" ] || return 0
    if awk -v m="$2" -v l="$3" 'BEGIN { exit !(m <= l) }'; then
        test_result_record PASS "$1 median $2 us is within the goal of $3 us"
    else
        test_result_record FAIL "$1 median $2 us is above the goal of $3 us"
    fi
}

log_info "Heap $HEAP, $BUFFER_KB kB per allocation, $WARMUP warm-up and $SAMPLES measured allocations per phase, CmaTotal $cma_total kB, kernel $(uname -r)"
if measure_phase idle; then
    goal_check idle "$PHASE_MEDIAN" "$MAX_IDLE_MEDIAN_US"
fi
IDLE_MEDIAN=$PHASE_MEDIAN
IDLE_CMA_FREE=$PHASE_CMA_FREE

WORKERS=$(nproc 2>/dev/null || printf '2\n')
[ "$WORKERS" -le 4 ] 2>/dev/null || WORKERS=4
[ "$WORKERS" -ge 2 ] || WORKERS=2
avail_kb=$(meminfo_kb MemAvailable) || test_result_finish FAIL "Cannot read MemAvailable from /proc/meminfo"
total_mb=$((avail_kb * PRESSURE_PCT / 100 / 1024))
[ "$total_mb" -le "$MAX_MB" ] || total_mb=$MAX_MB
MB_EACH=$((total_mb / WORKERS))
if [ "$MB_EACH" -lt 1 ]; then
    test_result_record SKIP "MemAvailable is $avail_kb kB, too little for the pressure phase"
else
    log_info "Pressure phase: $WORKERS verifying memory clients x $MB_EACH MiB ($PRESSURE_PCT percent of MemAvailable $avail_kb kB, cap $MAX_MB MiB)"
    mem_pressure_start "$OUT_DIR/pressure-clients" "$WORKERS" "$MB_EACH" 3600 0 "$PYTHON"
    case $? in
        0) ;;
        2) test_result_finish FAIL "The memory clients cannot start although $PYTHON was found: $MEM_PRESSURE_START_ERROR" ;;
        *) test_result_finish FAIL "Cannot start the memory clients: ${MEM_PRESSURE_START_ERROR:-see $OUT_DIR/pressure-clients}" ;;
    esac
    if ! mem_pressure_ready 180; then
        mem_pressure_stop 30 >"$OUT_DIR/pressure-client-failures.txt"
        MEM_PRESSURE_PIDS=""
        mem_pressure_report
        log_file_with_label pressure-client "$OUT_DIR/pressure-client-failures.txt" 20
        test_result_record FAIL "The memory clients did not fill $MB_EACH MiB each within 180 s ($MEM_PRESSURE_READY_STATE): $(head -n 1 "$OUT_DIR/pressure-client-failures.txt")"
    else
        log_info "Memory held: MemAvailable $(meminfo_kb MemAvailable) kB, CmaFree $(meminfo_kb CmaFree) kB"
        if measure_phase pressure; then
            goal_check pressure "$PHASE_MEDIAN" "$MAX_PRESSURE_MEDIAN_US"
            if [ -n "$IDLE_MEDIAN" ]; then
                log_info "[KPI] cma_heap_alloc_pressure_to_idle_median_ratio=$(awk -v p="$PHASE_MEDIAN" -v i="$IDLE_MEDIAN" 'BEGIN { if (i > 0) printf "%.2f", p / i; else print "na" }')"
            fi
            # Movable pages enter a CMA area only while its free pages exceed
            # half of the zone's free pages (mm/page_alloc.c __rmqueue), so a
            # pressure phase that leaves enough memory free allocates without
            # migrating anything. CMA evidence decides the label: the area's
            # free pages before the phase against the idle phase (the heap
            # holds nothing between phases). A drop below one buffer is noise
            # (another driver's cma_alloc, page-level churn), so it is
            # inconclusive. pgmigrate_success is system-wide and also counts
            # compaction, so it only supports the label. The idle phase can
            # itself be migration-bound (page cache in the area after a long
            # uptime), so the idle use of the area is printed beside it.
            borrowed_kb=na
            idle_used=na
            case "$IDLE_CMA_FREE:$PHASE_CMA_FREE" in
                *na*) ;;
                *) borrowed_kb=$((IDLE_CMA_FREE - PHASE_CMA_FREE))
                   idle_used=$((cma_total - IDLE_CMA_FREE)) ;;
            esac
            idle_note="idle phase: $idle_used of $cma_total kB of the CMA area in use"
            mig_note="pgmigrate_success +${PHASE_MIGRATED} system-wide"
            [ "$PHASE_MIGRATED" != na ] || mig_note="pgmigrate_success not exported"
            if [ "$borrowed_kb" = na ]; then
                migration="unknown (CmaFree not readable)"
            elif [ "$borrowed_kb" -le 0 ]; then
                migration="not exercised beyond the idle phase (CmaFree ${PHASE_CMA_FREE} kB before the phase, ${IDLE_CMA_FREE} kB idle: no more of the CMA area in use than idle; $idle_note; raise --pressure-pct or --max-mb to measure migration-bound allocation)"
            elif [ "$borrowed_kb" -lt "$BUFFER_KB" ]; then
                migration="inconclusive (${borrowed_kb} kB more of the CMA area in use than idle, less than one ${BUFFER_KB} kB buffer; $mig_note; $idle_note)"
            elif [ "$PHASE_MIGRATED" = na ]; then
                migration="unknown (${borrowed_kb} kB more of the CMA area in use than idle, pgmigrate_success not exported; $idle_note)"
            elif [ "$PHASE_MIGRATED" -eq 0 ]; then
                migration="not exercised (${borrowed_kb} kB more of the CMA area in use than idle, but pgmigrate_success +0: the allocations did not need those pages; $idle_note)"
            else
                migration="exercised (${borrowed_kb} kB more of the CMA area held by other pages than idle, pgmigrate_success +${PHASE_MIGRATED} system-wide, compaction included; $idle_note)"
            fi
            log_info "[KPI] cma_heap_alloc_pressure_migration=$migration"
        fi
        mem_pressure_stop 60 >"$OUT_DIR/pressure-client-failures.txt"
        mps_rc=$?
        mem_pressure_report
        if [ "$mps_rc" -eq 0 ]; then
            test_result_record PASS "$WORKERS memory clients kept all $MB_EACH MiB intact while the CMA heap allocated under pressure"
        else
            log_file_with_label pressure-client "$OUT_DIR/pressure-client-failures.txt" 20
            test_result_record FAIL "Memory client failed under CMA allocation: $(head -n 1 "$OUT_DIR/pressure-client-failures.txt")"
        fi
        MEM_PRESSURE_PIDS=""
    fi
fi

if kernel_log_since "$KMARK" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    kernel_fault_report "$OUT_DIR/kernel-during-test.log" "$MEMMAP_FAULT_MODULES" "$OUT_DIR" "the memory suite" || :
    memmap_kernel_log_scan "$OUT_DIR/kernel-during-test.log" kernel-memory-scan "$KMARK" . \
        'Out of memory|oom-kill|page allocation failure|alloc failed, req-size|alloc_contig_range'
    scan_rc=$?
    if [ -s "$OUT_DIR/kernel-faults.log" ]; then
        test_result_record FAIL "Kernel faults in the memory paths were logged during the KPI, first: $(head -n 1 "$OUT_DIR/kernel-faults.log" | cut -c1-200), see $OUT_DIR/kernel-faults.log"
    elif [ "$scan_rc" -eq 0 ]; then
        test_result_record FAIL "The kernel logged OOM, allocation failure or CMA messages during the KPI, first counted line: $MEMMAP_SCAN_FIRST"
    else
        test_result_record PASS "No OOM kill, allocation failure, CMA failure or kernel fault was logged during the KPI"
    fi
else
    test_result_record SKIP "The kernel log is unavailable, OOM kills and kernel faults during the KPI cannot be checked"
fi
log_file_with_label kpi "$KPI" 20
test_result_finish
