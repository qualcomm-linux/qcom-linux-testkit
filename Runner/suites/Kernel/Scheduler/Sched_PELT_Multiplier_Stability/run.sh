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
# shellcheck disable=SC1091
. "$TOOLS/lib_sched_pelt_mult.sh"

ITERATIONS=6
DURATION=0
LOW=1
HIGH=4
TIMEOUT_MS=3000
MEM_GROWTH_KB=20480
CPU=auto

usage() {
    echo "Usage: $0 [--iterations N] [--duration SECONDS] [--low M] [--high M] [--timeout-ms N] [--mem-growth-kb N] [--cpu N|auto]"
}

# parse_args <arguments...>
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --iterations|--duration|--low|--high|--timeout-ms|--mem-growth-kb|--cpu)
                [ "$#" -ge 2 ] || test_result_finish FAIL "option $1 needs a value"
                case "$1" in
                    --iterations) ITERATIONS="$2" ;;
                    --duration) DURATION="$2" ;;
                    --low) LOW="$2" ;;
                    --high) HIGH="$2" ;;
                    --timeout-ms) TIMEOUT_MS="$2" ;;
                    --mem-growth-kb) MEM_GROWTH_KB="$2" ;;
                    *) CPU="$2" ;;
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

pmult_init Sched_PELT_Multiplier_Stability
parse_args "$@"
pelt_need_uint --iterations "$ITERATIONS" 1
pelt_need_uint --duration "$DURATION" 0
pelt_need_uint --low "$LOW" 1
pelt_need_uint --high "$HIGH" 2
[ "$HIGH" -gt "$LOW" ] || test_result_finish FAIL "--high $HIGH must exceed --low $LOW"
pelt_need_uint --timeout-ms "$TIMEOUT_MS" 100
pelt_need_uint --mem-growth-kb "$MEM_GROWTH_KB" 1
pelt_outdir
pelt_prepare
pmult_detect
pmult_require_runtime "repeated switching between multipliers $LOW and $HIGH"
ensure_reasonable_clock
wait_for_time_sync || log_info "time sync not available; durations use the monotonic clock"
if [ "$CPU" = auto ]; then
    CPU=$(pmult_cpu)
fi
case ",$PELT_CPUS," in
    *",$CPU,"*) ;;
    *) test_result_finish FAIL "invalid --cpu $CPU: not usable by this process (usable: $PELT_CPUS)" ;;
esac
log_info "Selection: iterations=$ITERATIONS duration=${DURATION}s (0 = iteration count) low=$LOW high=$HIGH cpu=$CPU timeout=${TIMEOUT_MS}ms memory_growth_limit=${MEM_GROWTH_KB}kB"
pelt_dmesg_baseline "$OUT_DIR/dmesg-before"
snap0=$(system_resource_snapshot)
log_info "baseline $snap0"
log_info "iter ramp_low_ms ramp_high_ms migrate_low_ms migrate_high_ms"
start=$(get_monotonic_seconds)
i=0
failed=0
ramp_low=""
ramp_high=""
mig_ok=1
while :; do
    if [ "$DURATION" -gt 0 ]; then
        [ $(($(get_monotonic_seconds) - start)) -lt "$DURATION" ] || break
    else
        [ "$i" -lt "$ITERATIONS" ] || break
    fi
    i=$((i + 1))
    row="$i"
    for m in "$LOW" "$HIGH"; do
        if ! pmult_set "$m"; then
            test_result_record FAIL "iteration $i: multiplier $m not accepted (readback '$PMULT_READ')"
            failed=1
            break
        fi
        pmult_measure ramp "ramp-$i-m$m" "$CPU" "$TIMEOUT_MS"
        rc=$?
        if [ "$rc" -ne 0 ]; then
            pmult_fail_status "ramp-$i-m$m" "$rc" "iteration $i ramp at multiplier $m"
            failed=1
            break
        fi
        ms=$(pelt_kv "$OUT_DIR/ramp-$i-m$m.kv" ramp_ms)
        if [ "$m" = "$LOW" ]; then
            ramp_low="$ramp_low $ms"
        else
            ramp_high="$ramp_high $ms"
        fi
        row="$row $ms"
    done
    [ "$failed" -eq 0 ] || break
    for m in "$LOW" "$HIGH"; do
        if [ "$mig_ok" -eq 1 ]; then
            pmult_set "$m" >/dev/null 2>&1
            pmult_measure migrate "mig-$i-m$m" "$CPU" "$TIMEOUT_MS"
            rc=$?
            if [ "$rc" -eq 3 ]; then
                log_info "up-migration not measurable: $(pelt_kv "$OUT_DIR/mig-$i-m$m.kv" reason)"
                mig_ok=0
                row="$row -"
            elif [ "$rc" -ne 0 ]; then
                test_result_record FAIL "iteration $i up-migration at multiplier $m: $(pelt_kv "$OUT_DIR/mig-$i-m$m.kv" reason)"
                failed=1
                break
            else
                row="$row $(pelt_kv "$OUT_DIR/mig-$i-m$m.kv" migrate_ms)"
            fi
        else
            row="$row -"
        fi
    done
    [ "$failed" -eq 0 ] || break
    printf '%s\n' "$row" >>"$OUT_DIR/iterations.txt"
    log_info "$row"
done
if [ "$failed" -eq 0 ] && [ "$i" -gt 0 ]; then
    lmed=$(pmult_stats "$ramp_low" | cut -d' ' -f1)
    hmed=$(pmult_stats "$ramp_high" | cut -d' ' -f1)
    log_info "ramp-up median over $i iterations: multiplier $LOW ${lmed}ms, multiplier $HIGH ${hmed}ms"
    if pelt_cmp "$lmed" gt "$hmed"; then
        test_result_record PASS "$i iterations: every switch accepted, ramp-up median ${hmed}ms at $HIGH < ${lmed}ms at $LOW"
    else
        test_result_record FAIL "ramp-up median at multiplier $HIGH (${hmed}ms) not below multiplier $LOW (${lmed}ms) over $i iterations"
    fi
elif [ "$i" -eq 0 ]; then
    test_result_record FAIL "no iteration ran (duration $DURATION)"
else
    log_info "stopped at iteration $i, the first failing one"
fi

snap1=$(system_resource_snapshot)
log_info "final $snap1"
if growth=$(system_resource_growth "$snap0" "$snap1" 256 64 - "$MEM_GROWTH_KB"); then
    if [ "$failed" -eq 0 ]; then
        test_result_record PASS "resources stable across $i iterations: $(system_resource_summary "$snap0" "$snap1")"
    else
        log_info "resources stable across $i iterations but the multiplier check did not complete, no PASS recorded: $(system_resource_summary "$snap0" "$snap1")"
    fi
else
    test_result_record FAIL "resource growth across $i iterations: $(printf '%s' "$growth" | tr '\n' ';')"
fi
pelt_dmesg_check "after $i iterations" "$OUT_DIR/dmesg-after"
if [ "$failed" -ne 0 ] && [ "${TEST_RESULT_SKIP_COUNT:-0}" -gt 0 ]; then
    test_result_finish_skip_unless_failed "${TEST_RESULT_FIRST_SKIP:-ramp check skipped}"
fi
test_result_finish
