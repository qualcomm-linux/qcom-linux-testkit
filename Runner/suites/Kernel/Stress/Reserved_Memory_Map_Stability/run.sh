#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Stability validation of the reserved-memory map: repeat a round of
# concurrent memory pressure, CMA heap allocations and /proc/iomem reads,
# then release it, for --iterations rounds or --duration seconds. Every round
# must leave the map, the CMA areas and the clients' data intact, and the
# run after the warm-up must not grow file handles, tasks, unreclaimable slab
# or kernel memory, leak
# kernel objects (kmemleak, debug builds) or log kernel errors.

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

TESTNAME="Reserved_Memory_Map_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ITERATIONS=1000
DURATION=300
PRESSURE_PCT=40
MAX_MB=2048
CMA_CLIENTS=""
HOLD_SECONDS=6
WARMUP_SECONDS=60
# Growth allowed from the warm-up baseline to the end of the run for
# unrelated system activity. Reclaimable slab (dentry, inode and other
# caches) is reported but not judged: it is cache that grows with file
# activity, while a kernel object leak stays in SUnreclaim and kernel_kb.
MAX_FILE_HANDLE_GROWTH=128
MAX_TASK_GROWTH=32
MAX_SUNRECLAIM_GROWTH_KB=8192
MAX_KERNEL_MEM_GROWTH_KB=65536

usage() {
    cat <<EOF
Usage: $0 [--iterations N] [--duration S] [--pressure-pct P] [--max-mb MB]
          [--cma-clients N] [--hold-seconds S] [--warmup-seconds S] [--help]

  --iterations    Load rounds, 1 to 100000 (default $ITERATIONS).
  --duration      Stop after S seconds even if rounds remain, 0 for no limit
                  (default $DURATION).
  --pressure-pct  Share of MemAvailable the memory clients fill, 1 to 80
                  (default $PRESSURE_PCT).
  --max-mb        Upper bound of that memory in MiB (default $MAX_MB).
  --cma-clients   CMA heap allocators per round, 0 to 8 (default: half of the
                  online CPUs, reduced to fit a quarter of CmaFree).
  --hold-seconds  Load hold time per round, 2 to 600 (default $HOLD_SECONDS).
  --warmup-seconds
                  Rounds that end within the first S seconds warm the kernel
                  caches and are not counted in the resource growth check,
                  0 to 3600 (default $WARMUP_SECONDS). The baseline is the
                  snapshot after the first round that ends at or after S.

Needs root and Python 3.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--duration|--pressure-pct|--max-mb|--cma-clients|--hold-seconds|--warmup-seconds)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
            is_unsigned_number "$2" || test_result_finish FAIL "$1 must be a non-negative integer, got '$2'"
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --duration) DURATION=$2 ;;
                --pressure-pct) PRESSURE_PCT=$2 ;;
                --max-mb) MAX_MB=$2 ;;
                --cma-clients) CMA_CLIENTS=$2 ;;
                --hold-seconds) HOLD_SECONDS=$2 ;;
                --warmup-seconds) WARMUP_SECONDS=$2 ;;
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
if [ "$ITERATIONS" -lt 1 ] || [ "$ITERATIONS" -gt 100000 ]; then
    test_result_finish FAIL "--iterations must be 1 to 100000, got $ITERATIONS"
fi
if [ "$PRESSURE_PCT" -lt 1 ] || [ "$PRESSURE_PCT" -gt 80 ]; then
    test_result_finish FAIL "--pressure-pct must be 1 to 80, got $PRESSURE_PCT"
fi
if [ -n "$CMA_CLIENTS" ] && [ "$CMA_CLIENTS" -gt 8 ]; then
    test_result_finish FAIL "--cma-clients must be 0 to 8, got $CMA_CLIENTS"
fi
if [ "$HOLD_SECONDS" -lt 2 ] || [ "$HOLD_SECONDS" -gt 600 ]; then
    test_result_finish FAIL "--hold-seconds must be 2 to 600, got $HOLD_SECONDS"
fi
if [ "$WARMUP_SECONDS" -gt 3600 ]; then
    test_result_finish FAIL "--warmup-seconds must be 0 to 3600, got $WARMUP_SECONDS"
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

PAGE_KB=$(($(getconf PAGESIZE 2>/dev/null || echo 4096) / 1024))
CMA_HEAP=""
CMA_BYTES=0
if [ -z "$CMA_CLIENTS" ]; then
    cma_total=$(meminfo_kb CmaTotal 2>/dev/null) || cma_total=0
    # Size from the free part of the area: other drivers may already hold
    # CMA buffers before the load starts.
    cma_free=$(meminfo_kb CmaFree 2>/dev/null) || cma_free=$cma_total
    CMA_CLIENTS=$(dmabuf_cma_client_count "$cma_free" 1024)
    if [ "$CMA_CLIENTS" -gt 0 ]; then
        log_info "CMA allocators: $CMA_CLIENTS (detected: half of $(nproc 2>/dev/null) online CPUs, at most 8, fitting a quarter of CmaFree $cma_free kB (CmaTotal $cma_total kB) at 1024 kB each; --cma-clients overrides)"
    else
        # Fewer than one buffer fits: keep one allocator and let the cap below shrink its buffer.
        CMA_CLIENTS=1
        log_info "CMA allocators: 1 (detected: CmaFree $cma_free kB holds less than four 1024 kB buffers; --cma-clients overrides)"
    fi
else
    log_info "CMA allocators: $CMA_CLIENTS (--cma-clients)"
fi
if [ "$CMA_CLIENTS" -gt 0 ]; then
    if cma_total=$(meminfo_kb CmaTotal) && [ "$cma_total" -gt 0 ] && CMA_HEAP=$(dmabuf_cma_heap_paths | head -n 1) && [ -n "$CMA_HEAP" ]; then
        cma_free=$(meminfo_kb CmaFree 2>/dev/null) || cma_free=$cma_total
        cma_kb=$((cma_free / 4 / CMA_CLIENTS / PAGE_KB * PAGE_KB))
        [ "$cma_kb" -le 1024 ] || cma_kb=1024
        if [ "$cma_kb" -lt "$PAGE_KB" ]; then
            test_result_record SKIP "CmaFree ($cma_free of $cma_total kB) is too small for $CMA_CLIENTS CMA allocators, the rounds run without them"
            CMA_HEAP=""
        fi
        CMA_BYTES=$((cma_kb * 1024))
    else
        test_result_record SKIP "No CMA area or no CMA DMA-BUF heap (/dev/dma_heap: $(dmabuf_heap_names)), the rounds run without CMA allocators"
        CMA_HEAP=""
    fi
fi

WORKERS=$(nproc 2>/dev/null || printf '2\n')
[ "$WORKERS" -le 4 ] 2>/dev/null || WORKERS=4
[ "$WORKERS" -ge 2 ] || WORKERS=2
avail_kb=$(meminfo_kb MemAvailable) || test_result_finish FAIL "Cannot read MemAvailable from /proc/meminfo"
total_mb=$((avail_kb * PRESSURE_PCT / 100 / 1024))
[ "$total_mb" -le "$MAX_MB" ] || total_mb=$MAX_MB
MB_EACH=$((total_mb / WORKERS))
[ "$MB_EACH" -ge 1 ] || test_result_finish SKIP "MemAvailable is $avail_kb kB, too little for $WORKERS memory clients at $PRESSURE_PCT percent"
log_info "Round: $WORKERS memory clients x $MB_EACH MiB, $( [ -n "$CMA_HEAP" ] && printf '%s CMA allocators x %s kB' "$CMA_CLIENTS" $((CMA_BYTES / 1024)) || printf 'no CMA allocators'), 1 /proc/iomem reader, ${HOLD_SECONDS}s hold; $ITERATIONS rounds or ${DURATION}s"

KMARK=$(kernel_log_mark 2>/dev/null || printf '0\n')
KMEMLEAK=0
kmemleak_clear && KMEMLEAK=1
cf0=$(proc_vmstat_value cma_alloc_fail 2>/dev/null || printf 'na\n')
RES_BEFORE=$(system_resource_snapshot)
STALL0=$(proc_vmstat_stall_counters)
log_info "[COUNTERS] before: cma_alloc_fail=$cf0 cma_alloc_success=$(proc_vmstat_value cma_alloc_success 2>/dev/null || printf 'na') $STALL0 CmaFree=$(meminfo_kb CmaFree 2>/dev/null || printf 'na') kB, resources $RES_BEFORE"
printf '0 %s\n' "$RES_BEFORE" >"$OUT_DIR/resources.log"
# The growth baseline. A freshly booted system keeps filling kernel caches
# for minutes, so the snapshot after the first round that ends past the
# warm-up replaces the start snapshot.
RES_BASE=$RES_BEFORE
base_round=0

cleanup() {
    memmap_load_stop 30 >/dev/null 2>&1
    return 0
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "Reserved-memory stability test interrupted"' HUP INT TERM

start_s=$(get_monotonic_seconds)
i=1
done_iter=0
fail_iter=0
first_fail=""
cma_cycles=0
while [ "$i" -le "$ITERATIONS" ]; do
    if [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - start_s)) -ge "$DURATION" ]; then
        log_info "Duration limit of ${DURATION}s reached after $done_iter rounds"
        break
    fi
    rdir="$OUT_DIR/round-$i"
    reason=""
    memmap_load_start "$rdir/load" "$WORKERS" "$MB_EACH" $((HOLD_SECONDS + 120)) "$PYTHON" "$CMA_HEAP" "$CMA_BYTES" "$CMA_CLIENTS" 1 "$OUT_DIR/iomem-reference.txt"
    case $? in
        0) ;;
        2) test_result_finish FAIL "The memory clients cannot start although $PYTHON was found: $MEM_PRESSURE_START_ERROR" ;;
        *) reason="the concurrent clients could not be started" ;;
    esac
    if [ -z "$reason" ] && ! mem_pressure_ready 120; then
        reason="the memory clients did not fill their $MB_EACH MiB within 120 s ($MEM_PRESSURE_READY_STATE)"
    fi
    if [ -z "$reason" ]; then
        log_info "[ROUND] $i held: MemAvailable=$(meminfo_kb MemAvailable) kB CmaFree=$(meminfo_kb CmaFree 2>/dev/null || printf 'na') kB, holding ${HOLD_SECONDS}s"
        sleep "$HOLD_SECONDS"
        if ! memmap_load_alive >"$rdir/alive.txt"; then
            reason=$(cat "$rdir/alive.txt")
        elif ! memmap_check_cycle "$BASE" "$rdir/held" "held" >"$rdir/held.txt"; then
            reason="map changed under load: $(head -n 1 "$rdir/held.txt")"
        fi
    fi
    if ! memmap_load_stop 60 >"$rdir/client-failures.txt" && [ -z "$reason" ]; then
        reason="client failure: $(head -n 1 "$rdir/client-failures.txt")"
    fi
    cma_cycles=$((cma_cycles + ${MEMMAP_LOAD_CMA_CYCLES:-0}))
    if [ -z "$reason" ] && ! memmap_check_cycle "$BASE" "$rdir/released" "released" >"$rdir/released.txt"; then
        reason="map changed after release: $(head -n 1 "$rdir/released.txt")"
    fi
    done_iter=$i
    if [ -n "$reason" ]; then
        log_info "[ROUND] $i FAIL: $reason"
        memmap_load_report
        for rf in alive held released client-failures; do
            log_file_with_label "round-$i-$rf" "$rdir/$rf.txt" 40
        done
        fail_iter=$((fail_iter + 1))
        [ -n "$first_fail" ] || first_fail="round $i: $reason"
        printf '%s FAIL %s\n' "$i" "$reason" >>"$OUT_DIR/rounds.log"
    else
        printf '%s PASS cma_cycles=%s\n' "$i" "${MEMMAP_LOAD_CMA_CYCLES:-0}" >>"$OUT_DIR/rounds.log"
        log_info "[ROUND] $i PASS: cma_cycles=${MEMMAP_LOAD_CMA_CYCLES:-0} iomem_reads=${MEMMAP_LOAD_IOMEM_READS:-0} map unchanged held and released, MemAvailable=$(meminfo_kb MemAvailable) kB"
        rm -rf "$rdir"
    fi
    snap=$(system_resource_snapshot)
    printf '%s %s\n' "$i" "$snap" >>"$OUT_DIR/resources.log"
    if [ "$base_round" -eq 0 ] && [ "$WARMUP_SECONDS" -gt 0 ] &&
        [ $(($(get_monotonic_seconds) - start_s)) -ge "$WARMUP_SECONDS" ]; then
        RES_BASE=$snap
        base_round=$i
        log_info "[RESOURCES] warm-up of ${WARMUP_SECONDS}s ended after round $i, growth baseline: $RES_BASE"
    fi
    i=$((i + 1))
done
elapsed=$(($(get_monotonic_seconds) - start_s))

if [ "$done_iter" -eq 0 ]; then
    test_result_record FAIL "No round completed"
elif [ "$fail_iter" -eq 0 ]; then
    test_result_record PASS "$done_iter rounds in ${elapsed}s kept the reserved-memory map, the CMA areas and every client's data intact ($cma_cycles verified CMA allocations)"
else
    test_result_record FAIL "$fail_iter of $done_iter rounds failed, first $first_fail (evidence $OUT_DIR/rounds.log)"
fi

log_info "[COUNTERS] stalls over all rounds: $(proc_vmstat_stall_counters "$STALL0")"
if [ "$cf0" != na ] && [ -n "$CMA_HEAP" ]; then
    cf=$(($(proc_vmstat_value cma_alloc_fail) - cf0))
    log_info "[COUNTERS] after: cma_alloc_fail=+$cf CmaFree=$(meminfo_kb CmaFree 2>/dev/null || printf 'na') kB, $cma_cycles allocator cycles"
    if [ "$cf" -eq 0 ]; then
        test_result_record PASS "cma_alloc_fail did not grow over $done_iter rounds"
    else
        test_result_record FAIL "cma_alloc_fail grew by $cf over $done_iter rounds although the allocators used at most a quarter of the CMA area free at the start ($cma_free kB)"
    fi
fi

sleep 2
RES_AFTER=$(system_resource_snapshot)
log_info "[RESOURCES] before: $RES_BEFORE"
log_info "[RESOURCES] after: $RES_AFTER"
log_file_with_label "resources" "$OUT_DIR/resources.log" 80
if [ "$base_round" -eq 0 ]; then
    if [ "$WARMUP_SECONDS" -gt 0 ]; then
        log_warn "No round ended after the ${WARMUP_SECONDS}s warm-up, the growth check uses the start snapshot"
    fi
    judged="$done_iter rounds"
else
    judged="rounds $((base_round + 1))-$done_iter after the ${WARMUP_SECONDS}s warm-up"
fi
sunreclaim_delta=$(awk -v b="$(system_resource_field "$RES_BASE" sunreclaim_kb)" -v a="$(system_resource_field "$RES_AFTER" sunreclaim_kb)" \
    'BEGIN { if (b ~ /^[0-9]+$/ && a ~ /^[0-9]+$/) printf "%+d", a - b; else print "unreadable" }')
if growth=$(system_resource_growth "$RES_BASE" "$RES_AFTER" "$MAX_FILE_HANDLE_GROWTH" "$MAX_TASK_GROWTH" - "$MAX_KERNEL_MEM_GROWTH_KB" "$MAX_SUNRECLAIM_GROWTH_KB"); then
    test_result_record PASS "No resource growth over $judged: $(system_resource_summary "$RES_BASE" "$RES_AFTER"), sunreclaim_kb $sunreclaim_delta"
else
    test_result_record FAIL "Resources grew over $judged: $(printf '%s' "$growth" | tr '\n' ',') (per-round snapshots logged as [resources])"
fi
after_kb=$(system_resource_field "$RES_AFTER" mem_available_kb)
if [ "$after_kb" -ge $((avail_kb - avail_kb / 10)) ]; then
    test_result_record PASS "MemAvailable recovered: $avail_kb kB before, $after_kb kB after $done_iter rounds"
else
    test_result_record FAIL "MemAvailable did not recover: $avail_kb kB before, $after_kb kB after $done_iter rounds, more than 10 percent stayed in use"
fi

if [ "$KMEMLEAK" -eq 1 ]; then
    kmemleak_report "$OUT_DIR/kmemleak.txt" 'cma_|dma_heap|dma_buf|alloc_contig|iomem|reserved_mem'
    case $? in
        0)
            leaks=$(grep -c '^unreferenced object' "$OUT_DIR/kmemleak.txt" 2>/dev/null) || leaks=0
            log_file_with_label kmemleak "$OUT_DIR/kmemleak.txt" 60
            test_result_record FAIL "kmemleak reports $leaks objects leaked by CMA, DMA-BUF or memory management code during the run, see $OUT_DIR/kmemleak.txt"
            ;;
        1) test_result_record PASS "kmemleak reports no object leaked by CMA, DMA-BUF or memory management code during the run" ;;
        *) test_result_record SKIP "kmemleak is present but the scan could not be triggered" ;;
    esac
else
    log_info "kmemleak is unavailable (CONFIG_DEBUG_KMEMLEAK, debug builds only), kernel object leaks were not scanned"
fi

if kernel_log_since "$KMARK" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    kernel_fault_report "$OUT_DIR/kernel-during-test.log" "$MEMMAP_FAULT_MODULES" "$OUT_DIR" "the memory suite" || :
    memmap_kernel_log_scan "$OUT_DIR/kernel-during-test.log" kernel-memory-scan "$KMARK" . \
        'Out of memory|oom-kill|oom_reaper|page allocation failure|alloc failed, req-size|alloc_contig_range|OVERLAP DETECTED'
    scan_rc=$?
    if [ -s "$OUT_DIR/kernel-faults.log" ]; then
        test_result_record FAIL "Kernel faults in the memory paths were logged during the rounds, first: $(head -n 1 "$OUT_DIR/kernel-faults.log" | cut -c1-200), see $OUT_DIR/kernel-faults.log"
    elif [ "$scan_rc" -eq 0 ]; then
        test_result_record FAIL "The kernel logged OOM, allocation failure or CMA messages during the rounds, first counted line: $MEMMAP_SCAN_FIRST"
    else
        test_result_record PASS "No OOM kill, page allocation failure, CMA failure or kernel fault was logged during the rounds"
    fi
else
    test_result_record SKIP "The kernel log is unavailable, OOM kills and kernel faults during the rounds cannot be checked"
fi

test_result_finish
