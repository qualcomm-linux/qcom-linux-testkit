#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeat CMA alloc/free cycles over every area, asserting the accounting on
# each iteration and that nothing leaks across the run.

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
. "$TOOLS/lib_cma.sh"

TESTNAME="CMA_Alloc_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ITERATIONS="${ITERATIONS:-50}"
DURATION="${DURATION:-0}"
SLAB_GROWTH_KB="${SLAB_GROWTH_KB:-8192}"
TIME_BUDGET=600

usage() {
    cat <<EOF2
Usage: $0 [--iterations N] [--duration SEC] [--slab-growth-kb KB] [--time-budget SEC] [--help]
  --iterations N  alloc/free cycles per area (default 50, env ITERATIONS)
  --duration SEC  keep cycling each area for SEC seconds (default 0 = use iterations)
  --slab-growth-kb KB  allowed SUnreclaim growth over the run (default 8192, env SLAB_GROWTH_KB)
  --time-budget SEC  do not start a cycle that could end past SEC seconds of
                  run time (default $TIME_BUDGET, 0 = no limit); stopping early is a FAIL
Sizes rotate over 1, order_per_bit granule, 7, 64 and 256 pages.
FAIL: first iteration whose accounting is wrong, used not back at the
baseline at the end, open file descriptors growing, new BUG/WARNING, the
time budget ending the cycles early, or an area that is a reusable pool its
DT consumer hands to other VMs (qcom,vmids), which is never allocated
because that resets the SoC.
SKIP: no CMA debugfs alloc interface or not root.
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--iterations needs a value"
            ITERATIONS="$2"
            shift 2
            ;;
        --duration)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--duration needs a value"
            DURATION="$2"
            shift 2
            ;;
        --slab-growth-kb)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--slab-growth-kb needs a value"
            SLAB_GROWTH_KB="$2"
            shift 2
            ;;
        --time-budget)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--time-budget needs a value"
            TIME_BUDGET="$2"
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

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

if ! cma_ispos "$ITERATIONS"; then
    test_result_finish FAIL "--iterations '$ITERATIONS' is not a positive number"
fi
cma_isnum "$SLAB_GROWTH_KB" || test_result_finish FAIL "--slab-growth-kb '$SLAB_GROWTH_KB' is not a number"
cma_isnum "$DURATION" || test_result_finish FAIL "--duration '$DURATION' is not a number"
cma_isnum "$TIME_BUDGET" || test_result_finish FAIL "--time-budget '$TIME_BUDGET' is not a number"
START_S=$(get_monotonic_seconds)

trap 'cma_release_pending; test_result_finish FAIL "interrupted"' HUP INT TERM

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep cat diff; then
    test_result_finish SKIP "Image-provided utilities (awk, grep, cat, diff) are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "debugfs=$CMA_DEBUGFS_DIR iterations=$ITERATIONS duration=$DURATION time-budget=${TIME_BUDGET}s"

areas=$(cma_list_areas)
[ -n "$areas" ] || test_result_finish SKIP "No $CMA_DEBUGFS_DIR/<area>/alloc: kernel built without CONFIG_CMA_DEBUGFS or debugfs not mounted (debug build required)"
if [ "$(id -u 2>/dev/null)" != "0" ] && [ -z "${CMA_ALLOW_NONROOT:-}" ]; then
    test_result_finish SKIP "debugfs alloc/free need root, running as uid $(id -u 2>/dev/null)"
fi

count_fds() {
    find /proc/$$/fd -type l 2>/dev/null | wc -l
}

mem_kb() {
    awk -v k="$1:" '$1 == k {print $2}' /proc/meminfo 2>/dev/null
}

kmemleak_cma() {
    [ -w /sys/kernel/debug/kmemleak ] || { echo na; return; }
    echo scan >/sys/kernel/debug/kmemleak 2>/dev/null
    grep -ci 'cma' /sys/kernel/debug/kmemleak 2>/dev/null || true
}

cma_dmesg_mark "$OUT_DIR/dmesg_before.log"
ma0=$(mem_kb MemAvailable)
su0=$(mem_kb SUnreclaim)
km0=$(kmemleak_cma)
fd0=$(count_fds)
tested=0
cycle_max_s=1
budget_out=0
for area in $areas; do
    d="$CMA_DEBUGFS_DIR/$area"
    if vm_ev=$(cma_area_vm_assigned "$area"); then
        echo "area $area: $vm_ev"
        test_result_record FAIL "$(cma_vm_assigned_reason "$area" "$vm_ev")"
        continue
    fi
    if [ "$budget_out" -eq 1 ]; then
        echo "area $area: not cycled, the --time-budget $TIME_BUDGET s is used up"
        continue
    fi
    opb=$(cma_rd "$d/order_per_bit")
    cma_isnum "$opb" || opb=0
    gran=$((1 << opb))
    if ! u0=$(cma_stable_used "$area"); then
        log_info "area $area: used keeps changing, skipped"
        continue
    fi
    start=$(date +%s)
    i=0
    done_n=0
    skipped=0
    failed=0
    while :; do
        i=$((i + 1))
        if [ "$DURATION" -gt 0 ]; then
            [ $(($(date +%s) - start)) -lt "$DURATION" ] || break
        else
            [ "$i" -le "$ITERATIONS" ] || break
        fi
        if [ "$TIME_BUDGET" -gt 0 ] && ! used_s=$(time_budget_fits "$START_S" "$TIME_BUDGET" "$cycle_max_s"); then
            test_result_record FAIL "CMA area $area: stopped before iteration $i after $done_n cycles: $used_s s of the --time-budget $TIME_BUDGET s are used and the longest cycle took $cycle_max_s s; raise --time-budget or lower --iterations or --duration"
            budget_out=1
            break
        fi
        case $((i % 5)) in
            0) n=1 ;;
            1) n=$gran ;;
            2) n=7 ;;
            3) n=64 ;;
            *) n=256 ;;
        esac
        cycle_t0=$(get_monotonic_seconds)
        cma_cycle "$area" "$n"
        rc=$?
        cycle_s=$(($(get_monotonic_seconds) - cycle_t0))
        [ "$cycle_s" -le "$cycle_max_s" ] || cycle_max_s=$cycle_s
        case "$rc" in
            0) done_n=$((done_n + 1)) ;;
            2) skipped=$((skipped + 1)) ;;
            *)
                echo "$CMA_CYCLE_MSG"
                test_result_record FAIL "CMA area $area: first failing iteration $i: $CMA_CYCLE_MSG"
                failed=1
                break
                ;;
        esac
    done
    echo "area $area: iterations passed=$done_n not-testable=$skipped failed=$failed baseline used=$u0 final used=$(cma_rd "$d/used") longest cycle=${cycle_max_s}s run time=$(($(get_monotonic_seconds) - START_S))s"
    if [ "$failed" -ne 0 ]; then
        tested=$((tested + 1))
        continue
    fi
    if [ "$done_n" -eq 0 ]; then
        log_info "area $area: no iteration could run, last reason: $CMA_CYCLE_MSG"
        continue
    fi
    tested=$((tested + 1))
    if cma_wait_used "$area" "$u0" 5; then
        test_result_record PASS "CMA area $area: $done_n cycles accounted, used back at $u0"
    else
        test_result_record FAIL "CMA area $area: used is $(cma_rd "$d/used") after $done_n cycles, baseline $u0 (leak)"
    fi
done
[ "$tested" -gt 0 ] || test_result_finish_skip_unless_failed "No CMA area could be exercised (areas busy or too small)"
fd1=$(count_fds)
echo "open fds: $fd0 -> $fd1"
if [ "$fd1" -gt $((fd0 + 2)) ]; then
    test_result_record FAIL "Open file descriptors grew from $fd0 to $fd1 during the run"
fi
ma1=$(mem_kb MemAvailable)
su1=$(mem_kb SUnreclaim)
km1=$(kmemleak_cma)
echo "MemAvailable kB: ${ma0:-na} -> ${ma1:-na}; SUnreclaim kB: ${su0:-na} -> ${su1:-na}; kmemleak cma reports: $km0 -> $km1"
if cma_isnum "$su0" && cma_isnum "$su1" && [ "$su1" -gt $((su0 + SLAB_GROWTH_KB)) ]; then
    test_result_record FAIL "SUnreclaim grew from $su0 kB to $su1 kB (allowed $SLAB_GROWTH_KB kB) over the run"
fi
if cma_isnum "$km0" && cma_isnum "$km1" && [ "$km1" -gt "$km0" ]; then
    test_result_record FAIL "kmemleak reports mentioning cma grew from $km0 to $km1"
fi
faults=$(cma_dmesg_faults "$OUT_DIR/dmesg_before.log" "$OUT_DIR/dmesg_after.log")
if [ -n "$faults" ]; then
    echo "$faults"
    test_result_record FAIL "New kernel fault lines during CMA stability run, first: $(echo "$faults" | head -n 1)"
else
    test_result_record PASS "No new BUG/WARNING in the kernel log"
fi
test_result_finish
