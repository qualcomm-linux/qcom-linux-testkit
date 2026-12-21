#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the reserved-memory map under concurrent clients that share the
# memory it protects: anonymous memory clients fill and re-verify a large
# share of MemAvailable, CMA DMA-BUF allocators cycle verified buffers (whose
# pages the kernel must migrate out of CMA when movable memory borrowed them)
# and /proc/iomem readers compare every read, all at the same time. The
# carveout and CMA placement, System RAM and reserved ranges must not move,
# every client's data must stay intact and the kernel must log no OOM kill,
# CMA failure or fault.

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

TESTNAME="Reserved_Memory_Concurrent_Pressure_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

WORKERS=""
PRESSURE_PCT=60
MAX_MB=3072
CMA_CLIENTS=""
CMA_BUFFER_KB=1024
READERS=2
HOLD_SECONDS=40
SAMPLES=4
RECOVER_PCT=10

usage() {
    cat <<EOF
Usage: $0 [options]

  --workers N        Anonymous memory clients, 2 to 16 (default min(nproc, 4))
  --pressure-pct P   Share of MemAvailable they fill together, 1 to 85 (default $PRESSURE_PCT)
  --max-mb MB        Upper bound of that memory in MiB (default $MAX_MB)
  --cma-clients N    Concurrent CMA heap allocators, 0 to 8 (default: half of the
                     online CPUs, reduced to fit a quarter of CmaFree)
  --cma-buffer-kb KB Their buffer size in KiB, capped to fit CmaTotal (default $CMA_BUFFER_KB)
  --readers N        Concurrent /proc/iomem readers, 0 to 8 (default $READERS)
  --hold-seconds S   How long the load is held, 20 to 3600 (default $HOLD_SECONDS)
  --samples N        Map checks while the load is held, 1 to 100 (default $SAMPLES)
  --recover-pct P    MemAvailable loss allowed after release (default $RECOVER_PCT)

Needs root and Python 3.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --workers|--pressure-pct|--max-mb|--cma-clients|--cma-buffer-kb|--readers|--hold-seconds|--samples|--recover-pct)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
            is_unsigned_number "$2" || test_result_finish FAIL "$1 must be a non-negative integer, got '$2'"
            case "$1" in
                --workers) WORKERS=$2 ;;
                --pressure-pct) PRESSURE_PCT=$2 ;;
                --max-mb) MAX_MB=$2 ;;
                --cma-clients) CMA_CLIENTS=$2 ;;
                --cma-buffer-kb) CMA_BUFFER_KB=$2 ;;
                --readers) READERS=$2 ;;
                --hold-seconds) HOLD_SECONDS=$2 ;;
                --samples) SAMPLES=$2 ;;
                --recover-pct) RECOVER_PCT=$2 ;;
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

if [ -z "$WORKERS" ]; then
    WORKERS=$(nproc 2>/dev/null || printf '2\n')
    [ "$WORKERS" -le 4 ] 2>/dev/null || WORKERS=4
    [ "$WORKERS" -ge 2 ] || WORKERS=2
fi
if ! { [ "$WORKERS" -ge 2 ] && [ "$WORKERS" -le 16 ]; }; then
    test_result_finish FAIL "--workers must be 2 to 16, got $WORKERS"
fi
if ! { [ "$PRESSURE_PCT" -ge 1 ] && [ "$PRESSURE_PCT" -le 85 ]; }; then
    test_result_finish FAIL "--pressure-pct must be 1 to 85, got $PRESSURE_PCT"
fi
[ "$MAX_MB" -ge "$WORKERS" ] || test_result_finish FAIL "--max-mb must be at least one MiB per worker, got $MAX_MB"
[ -z "$CMA_CLIENTS" ] || [ "$CMA_CLIENTS" -le 8 ] || test_result_finish FAIL "--cma-clients must be 0 to 8, got $CMA_CLIENTS"
[ "$READERS" -le 8 ] || test_result_finish FAIL "--readers must be 0 to 8, got $READERS"
if ! { [ "$HOLD_SECONDS" -ge 20 ] && [ "$HOLD_SECONDS" -le 3600 ]; }; then
    test_result_finish FAIL "--hold-seconds must be 20 to 3600, got $HOLD_SECONDS"
fi
if ! { [ "$SAMPLES" -ge 1 ] && [ "$SAMPLES" -le 100 ]; }; then
    test_result_finish FAIL "--samples must be 1 to 100, got $SAMPLES"
fi
[ "$RECOVER_PCT" -le 50 ] || test_result_finish FAIL "--recover-pct must be 0 to 50, got $RECOVER_PCT"
PAGE_KB=$(($(getconf PAGESIZE 2>/dev/null || echo 4096) / 1024))
if ! { [ "$CMA_BUFFER_KB" -ge "$PAGE_KB" ] && [ $((CMA_BUFFER_KB % PAGE_KB)) -eq 0 ]; }; then
    test_result_finish FAIL "--cma-buffer-kb must be a multiple of the $PAGE_KB KiB page, got $CMA_BUFFER_KB"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed sort grep cmp cat od tr readlink; then
    test_result_finish SKIP "Image-provided utilities for the reserved-memory checks are unavailable (awk sed sort grep cmp cat od tr readlink)"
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
    test_result_finish SKIP "The reserved-memory checks need root: /proc/iomem shows zero addresses to other users"
fi
if ! PYTHON=$(dmabuf_heap_find_python); then
    test_result_finish SKIP "Python 3 is not installed, the verifying memory and CMA clients need it"
fi
if ! DT_ROOT=$(dt_runtime_root); then
    test_result_finish SKIP "No runtime device tree is exposed (/sys/firmware/devicetree/base or /proc/device-tree)"
fi
[ -d "$DT_ROOT/reserved-memory" ] || test_result_finish SKIP "The runtime device tree has no /reserved-memory node, so no reserved region is described"

BASE="$OUT_DIR/baseline"
memmap_load_regions "$BASE" "$DT_ROOT" ||
    test_result_finish SKIP "No enabled reserved-memory node has a reg entry or a kernel boot record, so no region can be checked"
memmap_baseline "$BASE" >"$OUT_DIR/baseline-violations.txt"
bl_rc=$?
[ "$bl_rc" -eq 1 ] || memmap_baseline_log "$BASE"
log_file_with_label baseline-violation "$OUT_DIR/baseline-violations.txt" 40
case $bl_rc in
    0) ;;
    1) test_result_finish SKIP "/proc/iomem is unreadable or hides addresses (kernel.kptr_restrict), region placement cannot be checked" ;;
    *) test_result_finish FAIL "The reserved-memory map is already wrong before any load: $(head -n 1 "$OUT_DIR/baseline-violations.txt"), run Reserved_Memory_Map_Validation" ;;
esac
memmap_iomem_reference "$OUT_DIR/iomem-reference.txt" || test_result_finish FAIL "/proc/iomem has no System RAM line"

CMA_HEAP=""
CMA_BYTES=0
if [ -z "$CMA_CLIENTS" ]; then
    cma_total=$(meminfo_kb CmaTotal 2>/dev/null) || cma_total=0
    # Size from the free part of the area: other drivers may already hold
    # CMA buffers before the load starts.
    cma_free0=$(meminfo_kb CmaFree 2>/dev/null) || cma_free0=$cma_total
    CMA_CLIENTS=$(dmabuf_cma_client_count "$cma_free0" "$CMA_BUFFER_KB")
    if [ "$CMA_CLIENTS" -gt 0 ]; then
        log_info "CMA allocators: $CMA_CLIENTS (detected: half of $(nproc 2>/dev/null) online CPUs, at most 8, fitting a quarter of CmaFree $cma_free0 kB (CmaTotal $cma_total kB) at $CMA_BUFFER_KB kB each; --cma-clients overrides)"
    else
        # Fewer than one buffer fits: keep one allocator and let the cap below shrink its buffer.
        CMA_CLIENTS=1
        log_info "CMA allocators: 1 (detected: CmaFree $cma_free0 kB holds less than four $CMA_BUFFER_KB kB buffers; --cma-clients overrides)"
    fi
else
    log_info "CMA allocators: $CMA_CLIENTS (--cma-clients)"
fi
if [ "$CMA_CLIENTS" -gt 0 ]; then
    if cma_total=$(meminfo_kb CmaTotal) && [ "$cma_total" -gt 0 ] && CMA_HEAP=$(dmabuf_cma_heap_paths | head -n 1) && [ -n "$CMA_HEAP" ]; then
        # Together the allocators use at most a quarter of the area free now,
        # so an allocation failure is not a capacity limit: the kernel could
        # not migrate movable pages out of the area or failed the request.
        cma_free0=$(meminfo_kb CmaFree 2>/dev/null) || cma_free0=$cma_total
        cap_kb=$((cma_free0 / 4 / CMA_CLIENTS / PAGE_KB * PAGE_KB))
        [ "$CMA_BUFFER_KB" -le "$cap_kb" ] || CMA_BUFFER_KB=$cap_kb
        if [ "$CMA_BUFFER_KB" -lt "$PAGE_KB" ]; then
            test_result_record SKIP "CmaFree ($cma_free0 of $cma_total kB) is too small for $CMA_CLIENTS concurrent CMA allocators, the CMA part was not run"
            CMA_HEAP=""
        fi
        CMA_BYTES=$((CMA_BUFFER_KB * 1024))
    else
        test_result_record SKIP "No CMA area or no CMA DMA-BUF heap (CmaTotal ${cma_total:-absent}, /dev/dma_heap: $(dmabuf_heap_names)), the concurrent CMA allocators were not run"
        CMA_HEAP=""
    fi
fi

avail_kb=$(meminfo_kb MemAvailable) || test_result_finish FAIL "Cannot read MemAvailable from /proc/meminfo"
total_mb=$((avail_kb * PRESSURE_PCT / 100 / 1024))
[ "$total_mb" -le "$MAX_MB" ] || total_mb=$MAX_MB
MB_EACH=$((total_mb / WORKERS))
[ "$MB_EACH" -ge 1 ] || test_result_finish SKIP "MemAvailable is $avail_kb kB, too little for $WORKERS memory clients at $PRESSURE_PCT percent"
log_info "Load: $WORKERS memory clients x $MB_EACH MiB, $( [ -n "$CMA_HEAP" ] && printf '%s CMA allocators x %s kB on %s' "$CMA_CLIENTS" "$CMA_BUFFER_KB" "${CMA_HEAP##*/}" || printf 'no CMA allocators'), $READERS /proc/iomem readers, held ${HOLD_SECONDS}s; MemAvailable $avail_kb kB, CmaFree $(meminfo_kb CmaFree 2>/dev/null || printf 'n/a') kB"

KMARK=$(kernel_log_mark 2>/dev/null || printf '0\n')
cs0=$(proc_vmstat_value cma_alloc_success 2>/dev/null || printf 'na\n')
cf0=$(proc_vmstat_value cma_alloc_fail 2>/dev/null || printf 'na\n')
mig0=$(proc_vmstat_value pgmigrate_success 2>/dev/null || printf '0\n')
stall0=$(proc_vmstat_stall_counters)
log_info "[COUNTERS] before: cma_alloc_success=$cs0 cma_alloc_fail=$cf0 pgmigrate_success=$mig0 $stall0 CmaFree=$(meminfo_kb CmaFree 2>/dev/null || printf 'na') kB MemAvailable=$avail_kb kB"

cleanup() {
    memmap_load_stop 30 >/dev/null 2>&1
    return 0
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "Reserved-memory concurrent pressure test interrupted"' HUP INT TERM

memmap_load_start "$OUT_DIR/load" "$WORKERS" "$MB_EACH" "$HOLD_SECONDS" "$PYTHON" "$CMA_HEAP" "$CMA_BYTES" "$CMA_CLIENTS" "$READERS" "$OUT_DIR/iomem-reference.txt"
case $? in
    0) ;;
    2) test_result_finish FAIL "The memory clients cannot start although $PYTHON was found: $MEM_PRESSURE_START_ERROR" ;;
    *) test_result_finish FAIL "Cannot start the concurrent clients under $OUT_DIR/load" ;;
esac
start_s=$(get_monotonic_seconds)
if ! mem_pressure_ready 120; then
    memmap_load_stop 30 >"$OUT_DIR/start-failures.txt"
    memmap_load_report
    log_file_with_label start-failure "$OUT_DIR/start-failures.txt" 20
    test_result_finish FAIL "Not all $WORKERS memory clients filled their $MB_EACH MiB within 120 s ($MEM_PRESSURE_READY_STATE): $(head -n 1 "$OUT_DIR/start-failures.txt")"
fi
fill_s=$(($(get_monotonic_seconds) - start_s))
under_kb=$(meminfo_kb MemAvailable)
cma_borrowed="n/a"
if cma_free=$(meminfo_kb CmaFree 2>/dev/null) && [ -n "${cma_total:-}" ]; then
    cma_borrowed=$((cma_total - cma_free))
fi
log_info "Memory clients ready after ${fill_s}s, MemAvailable $under_kb kB, CMA in use $cma_borrowed kB (CmaTotal - CmaFree)"

remaining=$((HOLD_SECONDS - fill_s - 10))
[ "$remaining" -ge "$SAMPLES" ] || remaining=$SAMPLES
interval=$((remaining / SAMPLES))
s=1
sample_fail=0
while [ "$s" -le "$SAMPLES" ]; do
    if ! memmap_load_alive >"$OUT_DIR/alive.txt"; then
        test_result_record FAIL "Sample $s: $(cat "$OUT_DIR/alive.txt"), see $OUT_DIR/load"
        sample_fail=1
        break
    fi
    if memmap_check_cycle "$BASE" "$OUT_DIR/sample-$s" "sample $s" >"$OUT_DIR/sample-$s.txt"; then
        log_info "Sample $s/$SAMPLES: map unchanged, MemAvailable $(meminfo_kb MemAvailable) kB, CmaFree $(meminfo_kb CmaFree 2>/dev/null || printf 'n/a') kB"
    else
        log_file_with_label "sample-$s" "$OUT_DIR/sample-$s.txt" 40
        test_result_record FAIL "The reserved-memory map changed under concurrent load: $(head -n 1 "$OUT_DIR/sample-$s.txt"), see $OUT_DIR/sample-$s"
        sample_fail=1
    fi
    s=$((s + 1))
    [ "$s" -le "$SAMPLES" ] && sleep "$interval"
done
[ "$sample_fail" -eq 0 ] && test_result_record PASS "Reserved-memory map unchanged in $SAMPLES samples while $WORKERS clients held $((WORKERS * MB_EACH)) MiB alongside the CMA allocators and /proc/iomem readers"

memmap_load_stop 90 >"$OUT_DIR/client-failures.txt"
mls_rc=$?
memmap_load_report
log_info "[COUNTERS] stalls since the load started: $(proc_vmstat_stall_counters "$stall0")"
if [ "$mls_rc" -eq 0 ]; then
    test_result_record PASS "Every memory client read back its pages intact, re-verified every 5 s while held"
    if [ -n "$CMA_HEAP" ]; then
        test_result_record PASS "$CMA_CLIENTS CMA allocators completed $MEMMAP_LOAD_CMA_CYCLES zeroed, verified $CMA_BUFFER_KB kB allocations on ${CMA_HEAP##*/} under the pressure"
    fi
    [ "$READERS" -gt 0 ] && test_result_record PASS "$READERS concurrent readers read /proc/iomem $MEMMAP_LOAD_IOMEM_READS times with an unchanged System RAM and reserved map"
else
    while IFS= read -r line; do
        test_result_record FAIL "Concurrent client failure: $line"
    done <"$OUT_DIR/client-failures.txt"
fi

if [ -n "$CMA_HEAP" ] && [ "$cs0" != na ]; then
    cs=$(($(proc_vmstat_value cma_alloc_success) - cs0))
    cf=$(($(proc_vmstat_value cma_alloc_fail) - cf0))
    mig=$(($(proc_vmstat_value pgmigrate_success 2>/dev/null || printf '0\n') - mig0))
    log_info "[COUNTERS] after: cma_alloc_success=+$cs cma_alloc_fail=+$cf pgmigrate_success=+$mig CmaFree=$(meminfo_kb CmaFree 2>/dev/null || printf 'na') kB, allocator cycles $MEMMAP_LOAD_CMA_CYCLES"
    if [ "$cf" -gt 0 ]; then
        test_result_record FAIL "cma_alloc_fail grew by $cf under the pressure although the allocators used at most a quarter of the CMA area free at the start ($cma_free0 kB); pgmigrate_success +$mig, see the cma_alloc failure lines of the kernel scan"
    elif [ "$cs" -lt "$MEMMAP_LOAD_CMA_CYCLES" ]; then
        test_result_record FAIL "The allocators completed $MEMMAP_LOAD_CMA_CYCLES cycles but cma_alloc_success grew only by $cs, the heap did not allocate from CMA"
    else
        if [ "$mig" -gt 0 ]; then
            # pgmigrate_success is system-wide and also counts compaction,
            # so it shows that migration ran, not that CMA caused it.
            migration="possibly exercised: pgmigrate_success +$mig system-wide (compaction included)"
        else
            migration="not exercised: pgmigrate_success +0 system-wide, no movable page had to leave the CMA area at this pressure"
        fi
        test_result_record PASS "No CMA allocation failed: cma_alloc_success +$cs, cma_alloc_fail +0, $cma_borrowed kB of CMA in use at full pressure, migration $migration"
    fi
fi

if memmap_check_cycle "$BASE" "$OUT_DIR/after" "after release" >"$OUT_DIR/after.txt"; then
    test_result_record PASS "Reserved-memory map identical to the baseline after the load was released"
else
    log_file_with_label after-release "$OUT_DIR/after.txt" 40
    test_result_record FAIL "Reserved-memory map differs from the baseline after the load: $(head -n 1 "$OUT_DIR/after.txt")"
fi

sleep 2
after_kb=$(meminfo_kb MemAvailable)
floor_kb=$((avail_kb - avail_kb * RECOVER_PCT / 100))
if [ "$after_kb" -ge "$floor_kb" ]; then
    test_result_record PASS "MemAvailable recovered: $avail_kb kB before, $under_kb kB under load, $after_kb kB after"
else
    test_result_record FAIL "MemAvailable did not recover: $avail_kb kB before, $after_kb kB after release, at most $RECOVER_PCT percent may stay in use"
fi

if kernel_log_since "$KMARK" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    kernel_fault_report "$OUT_DIR/kernel-during-test.log" "$MEMMAP_FAULT_MODULES" "$OUT_DIR" "the memory suite" || :
    memmap_kernel_log_scan "$OUT_DIR/kernel-during-test.log" kernel-memory-scan "$KMARK" . \
        'Out of memory|oom-kill|oom_reaper|page allocation failure|alloc failed, req-size|alloc_contig_range|OVERLAP DETECTED'
    scan_rc=$?
    if [ -s "$OUT_DIR/kernel-faults.log" ]; then
        test_result_record FAIL "Kernel faults in the memory paths were logged under the concurrent load, first: $(head -n 1 "$OUT_DIR/kernel-faults.log" | cut -c1-200), see $OUT_DIR/kernel-faults.log"
    elif [ "$scan_rc" -eq 0 ]; then
        test_result_record FAIL "The kernel logged OOM, allocation failure or CMA messages under the load, first counted line: $MEMMAP_SCAN_FIRST"
    else
        test_result_record PASS "No OOM kill, page allocation failure, CMA failure or kernel fault was logged under the load"
    fi
else
    test_result_record SKIP "The kernel log is unavailable, OOM kills and kernel faults under the load cannot be checked"
fi

test_result_finish
