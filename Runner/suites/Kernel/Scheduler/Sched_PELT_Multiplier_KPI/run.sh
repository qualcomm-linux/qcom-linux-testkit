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

VALUES="1 2 4"
SAMPLES=5
TIMEOUT_MS=3000
MAX_RAMP_MS=""
MIN_SPEEDUP=""
CPU=auto

usage() {
    echo "Usage: $0 [--values \"1 2 4\"] [--samples N] [--timeout-ms N] [--cpu N|auto] [--max-ramp-ms MS] [--min-speedup R]"
}

# parse_args <arguments...>
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --values|--samples|--timeout-ms|--cpu|--max-ramp-ms|--min-speedup)
                [ "$#" -ge 2 ] || test_result_finish FAIL "option $1 needs a value"
                case "$1" in
                    --values) VALUES="$2" ;;
                    --samples) SAMPLES="$2" ;;
                    --timeout-ms) TIMEOUT_MS="$2" ;;
                    --cpu) CPU="$2" ;;
                    --max-ramp-ms) MAX_RAMP_MS="$2" ;;
                    *) MIN_SPEEDUP="$2" ;;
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

pmult_init Sched_PELT_Multiplier_KPI
parse_args "$@"
pelt_need_uint --samples "$SAMPLES" 3
pelt_need_uint --timeout-ms "$TIMEOUT_MS" 100
[ -n "$VALUES" ] || test_result_finish FAIL "--values is empty"
[ -z "$MAX_RAMP_MS" ] || pelt_need_num --max-ramp-ms "$MAX_RAMP_MS"
[ -z "$MIN_SPEEDUP" ] || pelt_need_num --min-speedup "$MIN_SPEEDUP"
pelt_outdir
pelt_prepare
pmult_detect
if [ "$PMULT_RUNTIME" -ne 1 ]; then
    log_info "read-only interface: measuring the booted multiplier $PMULT_ORIG only (requested '$VALUES'); other values need a boot with $PMULT_CMDLINE_NAME=<value>"
    VALUES="$PMULT_ORIG"
    if [ -n "$MIN_SPEEDUP" ]; then
        test_result_record SKIP "speedup goal x$MIN_SPEEDUP not judged: $PMULT_PATH is read-only (mode ${PMULT_MODE:-unknown}), one boot runs a single multiplier"
        MIN_SPEEDUP=""
    fi
fi
ensure_reasonable_clock
wait_for_time_sync || log_info "time sync not available; durations use the monotonic clock"
if [ "$CPU" = auto ]; then
    CPU=$(pmult_cpu)
fi
case ",$PELT_CPUS," in
    *",$CPU,"*) ;;
    *) test_result_finish FAIL "invalid --cpu $CPU: not usable by this process (usable: $PELT_CPUS)" ;;
esac
log_info "Selection: workload=100% CPU-bound task multipliers='$VALUES' samples=$SAMPLES (+1 warm-up) cpu=$CPU goals: max_ramp_ms=${MAX_RAMP_MS:-none} min_speedup=${MIN_SPEEDUP:-none}"
pelt_dmesg_baseline "$OUT_DIR/dmesg-before"
tsv="$OUT_DIR/kpi.tsv"
printf 'metric\tmultiplier\tunit\tmedian\tmin\tmax\tsamples\n' >"$tsv"
first=""
last=""
for kind in ramp migrate; do
    for m in $VALUES; do
        pmult_series "$kind" "$m" "$SAMPLES" "$CPU" "$TIMEOUT_MS"
        if ! pmult_series_status "$kind KPI at multiplier $m"; then
            [ "$PMULT_RC" -eq 3 ] && break
            continue
        fi
        IFS=' ' read -r k_med k_min k_max k_n <<EOS
$(pmult_stats "$PMULT_VALS")
EOS
        log_info "KPI $kind multiplier=$m median=${k_med}ms min=${k_min}ms max=${k_max}ms n=$k_n samples:$PMULT_VALS"
        printf '%s\t%s\tms\t%s\t%s\t%s\t%s\n' "$kind" "$m" "$k_med" "$k_min" "$k_max" "$k_n" >>"$tsv"
        if [ "$kind" = ramp ]; then
            [ -n "$first" ] || first="$k_med"
            last="$k_med"
            if [ -n "$MAX_RAMP_MS" ]; then
                if pelt_cmp "$k_med" le "$MAX_RAMP_MS"; then
                    test_result_record PASS "ramp-up median ${k_med}ms at multiplier $m within goal ${MAX_RAMP_MS}ms"
                else
                    test_result_record FAIL "ramp-up median ${k_med}ms at multiplier $m exceeds goal ${MAX_RAMP_MS}ms"
                fi
            fi
        fi
        test_result_record PASS "$kind at multiplier $m: median ${k_med}ms min ${k_min}ms max ${k_max}ms ($k_n samples)"
    done
done
if [ -n "$MIN_SPEEDUP" ]; then
    if [ -n "$first" ] && [ "$first" != "$last" ]; then
        sp=$(awk -v a="$first" -v b="$last" 'BEGIN { if (b + 0 <= 0) b = 0.001; printf "%.2f", a / b }')
        if pelt_cmp "$sp" ge "$MIN_SPEEDUP"; then
            test_result_record PASS "ramp-up speedup first/last multiplier x$sp >= goal x$MIN_SPEEDUP"
        else
            test_result_record FAIL "ramp-up speedup first/last multiplier x$sp below goal x$MIN_SPEEDUP"
        fi
    else
        test_result_record FAIL "speedup goal x$MIN_SPEEDUP supplied but fewer than two ramp-up medians were measured"
    fi
fi
log_info "KPI table ($tsv):"
sed 's/^/    /' "$tsv"
pelt_dmesg_check "after KPI run" "$OUT_DIR/dmesg-after"
test_result_finish
