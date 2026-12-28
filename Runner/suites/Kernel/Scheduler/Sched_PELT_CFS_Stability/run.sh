#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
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
# shellcheck disable=SC1091
. "$TOOLS/lib_sched_pelt.sh"

ITERATIONS=10
DURATION=0
FAIR_SECONDS=3
MIN_RATIO=0.80
RUN_MS=2
SLEEP_MS=14
SLEEP_TOL_PCT=20
SLEEP_PERIODS=60
STABLE_PERIODS=60
MAX_MIGRATIONS=5
MEM_GROWTH_KB=20480

usage() {
    echo "Usage: $0 [--iterations N] [--duration SECONDS] [--fairness-seconds N] [--min-ratio R] [--sleep-tol-pct N] [--max-migrations N] [--mem-growth-kb N]"
}

# parse_args <arguments...>
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --iterations|--duration|--fairness-seconds|--min-ratio|--sleep-tol-pct|--max-migrations|--mem-growth-kb)
                [ "$#" -ge 2 ] || test_result_finish FAIL "option $1 needs a value"
                case "$1" in
                    --iterations) ITERATIONS="$2" ;;
                    --duration) DURATION="$2" ;;
                    --fairness-seconds) FAIR_SECONDS="$2" ;;
                    --min-ratio) MIN_RATIO="$2" ;;
                    --sleep-tol-pct) SLEEP_TOL_PCT="$2" ;;
                    --max-migrations) MAX_MIGRATIONS="$2" ;;
                    *) MEM_GROWTH_KB="$2" ;;
                esac
                shift 2
                ;;
            *)
                usage
                test_result_finish FAIL "Unsupported option: $1"
                ;;
        esac
    done
}

pelt_init Sched_PELT_CFS_Stability
parse_args "$@"
pelt_need_uint --iterations "$ITERATIONS"
pelt_need_uint --duration "$DURATION" 0
pelt_need_uint --fairness-seconds "$FAIR_SECONDS" 2
pelt_need_num --min-ratio "$MIN_RATIO"
pelt_need_uint --sleep-tol-pct "$SLEEP_TOL_PCT"
pelt_need_uint --max-migrations "$MAX_MIGRATIONS" 0
pelt_need_uint --mem-growth-kb "$MEM_GROWTH_KB"
pelt_outdir
pelt_prepare
ncpu=$(printf '%s\n' "$PELT_CPUS" | tr ',' '\n' | wc -l | tr -d ' ')
log_info "Selection: iterations=$ITERATIONS duration=${DURATION}s (0 = iteration count) fairness=${FAIR_SECONDS}s rotating over $ncpu CPUs min_ratio=$MIN_RATIO sleep tol=${SLEEP_TOL_PCT}% max_migrations=$MAX_MIGRATIONS kernel_memory_growth_limit=${MEM_GROWTH_KB}kB"
pelt_dmesg_baseline "$OUT_DIR/dmesg-before"
snap0=$(system_resource_snapshot)
log_info "baseline $snap0"
log_info "iter cpu fair_ratio steady_ratio sleep_mean_ms sleep_err_pct migrations_steady duty_pct tasks"
start=$(date +%s)
sleep_skipped=0
i=0
failed=0
while :; do
    if [ "$DURATION" -gt 0 ]; then
        [ $(($(date +%s) - start)) -lt "$DURATION" ] || break
    else
        [ "$i" -lt "$ITERATIONS" ] || break
    fi
    i=$((i + 1))
    cpu=$(printf '%s\n' "$PELT_CPUS" | tr ',' '\n' | sed -n "$(((i - 1) % ncpu + 1))p")
    pelt_fairness_run "fair-$i" "$cpu" 2 0,0 "$FAIR_SECONDS"
    rc=$?
    if ! pelt_client_status "fair-$i" "$rc" "iteration $i fairness"; then
        failed=1
        break
    fi
    if ! pelt_fairness_judge "fair-$i" "$cpu" "$MIN_RATIO"; then
        test_result_record FAIL "iteration $i: CPU$cpu runtime ratio $(pelt_kv "$OUT_DIR/fair-$i.kv" "cpu.$cpu.ratio") < $MIN_RATIO"
        failed=1
        break
    fi
    smean="-"
    serr="-"
    if [ "$sleep_skipped" -eq 0 ]; then
        pelt_sleep_check "sleep-$i" "$SLEEP_MS" "$SLEEP_TOL_PCT" "$SLEEP_PERIODS" "$RUN_MS"
        src=$?
        if [ "$src" -eq 1 ]; then
            failed=1
            break
        elif [ "$src" -eq 2 ]; then
            sleep_skipped=1
        else
            smean=$(pelt_kv "$OUT_DIR/sleep-$i.kv" kernel_sleep_mean_ms)
            serr=$(pelt_sleep_err_pct "$smean" "$SLEEP_MS")
        fi
    fi
    if ! pelt_stable_check "stable-$i" 20 "$STABLE_PERIODS" "$MAX_MIGRATIONS"; then
        failed=1
        break
    fi
    row="$i $cpu $(pelt_kv "$OUT_DIR/fair-$i.kv" "cpu.$cpu.ratio") $(pelt_kv "$OUT_DIR/fair-$i.kv" "cpu.$cpu.steady_ratio") $smean $serr $(pelt_kv "$OUT_DIR/stable-$i.kv" migrations_second_half) $(pelt_kv "$OUT_DIR/stable-$i.kv" duty_pct) $(awk '{ n = $4; sub(/.*\//, "", n); print n; exit }' /proc/loadavg 2>/dev/null)"
    printf '%s\n' "$row" >>"$OUT_DIR/iterations.txt"
    log_info "$row"
done
if [ "$failed" -eq 0 ] && [ "$i" -gt 0 ]; then
    if [ "$sleep_skipped" -eq 1 ]; then
        test_result_record PASS "$i iterations: fairness and stable load held on every iteration (sleep tracking skipped: no kernel sleep accounting)"
    else
        test_result_record PASS "$i iterations: fairness, sleep tracking and stable load held on every iteration"
    fi
elif [ "$i" -eq 0 ]; then
    test_result_record FAIL "no iteration ran (duration $DURATION)"
else
    log_info "stopped at iteration $i, the first failing one"
fi

snap1=$(system_resource_snapshot)
log_info "final $snap1"
if growth=$(system_resource_growth "$snap0" "$snap1" 256 64 - "$MEM_GROWTH_KB"); then
    test_result_record PASS "resources stable across $i iterations: $(system_resource_summary "$snap0" "$snap1")"
else
    test_result_record FAIL "resource growth across $i iterations: $(printf '%s' "$growth" | tr '\n' ';')"
fi
pelt_dmesg_check "after $i iterations" "$OUT_DIR/dmesg-after"
test_result_finish
