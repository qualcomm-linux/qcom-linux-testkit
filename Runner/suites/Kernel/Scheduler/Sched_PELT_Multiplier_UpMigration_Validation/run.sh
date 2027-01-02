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

LOW=1
HIGH=4
SAMPLES=5
TIMEOUT_MS=3000
MIN_SPEEDUP=1.0
CPU=auto

usage() {
    echo "Usage: $0 [--low M] [--high M] [--samples N] [--timeout-ms N] [--min-speedup R] [--cpu N|auto]"
}

# parse_args <arguments...>
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --low|--high|--samples|--timeout-ms|--min-speedup|--cpu)
                [ "$#" -ge 2 ] || test_result_finish FAIL "option $1 needs a value"
                case "$1" in
                    --low) LOW="$2" ;;
                    --high) HIGH="$2" ;;
                    --samples) SAMPLES="$2" ;;
                    --timeout-ms) TIMEOUT_MS="$2" ;;
                    --min-speedup) MIN_SPEEDUP="$2" ;;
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

pmult_init Sched_PELT_Multiplier_UpMigration_Validation
parse_args "$@"
pelt_need_uint --low "$LOW" 1
pelt_need_uint --high "$HIGH" 2
[ "$HIGH" -gt "$LOW" ] || test_result_finish FAIL "--high $HIGH must exceed --low $LOW"
pelt_need_uint --samples "$SAMPLES" 3
pelt_need_uint --timeout-ms "$TIMEOUT_MS" 100
pelt_need_num --min-speedup "$MIN_SPEEDUP"
pelt_outdir
pelt_prepare
pmult_detect
pmult_require_runtime "up-migration latency comparison of multipliers $LOW and $HIGH"
ensure_reasonable_clock
wait_for_time_sync || log_info "time sync not available; durations use the monotonic clock"
if [ "$CPU" = auto ]; then
    CPU=$(pmult_cpu)
fi
case ",$PELT_CPUS," in
    *",$CPU,"*) ;;
    *) test_result_finish FAIL "invalid --cpu $CPU: not usable by this process (usable: $PELT_CPUS)" ;;
esac
log_info "Selection: migrate low=$LOW high=$HIGH samples=$SAMPLES (+1 warm-up) cpu=$CPU timeout=${TIMEOUT_MS}ms min_speedup=$MIN_SPEEDUP"
pelt_dmesg_baseline "$OUT_DIR/dmesg-before"

pmult_series migrate "$LOW" "$SAMPLES" "$CPU" "$TIMEOUT_MS"
if pmult_series_status "up-migration latency multiplier $LOW"; then
    low_vals="$PMULT_VALS"
    pmult_series migrate "$HIGH" "$SAMPLES" "$CPU" "$TIMEOUT_MS"
    if pmult_series_status "up-migration latency multiplier $HIGH"; then
        high_vals="$PMULT_VALS"
        IFS=' ' read -r low_med low_min low_max _ <<EOS
$(pmult_stats "$low_vals")
EOS
        IFS=' ' read -r high_med high_min high_max _ <<EOS
$(pmult_stats "$high_vals")
EOS
        log_info "up-migration latency ms multiplier=$LOW median=$low_med min=$low_min max=$low_max samples:$low_vals"
        log_info "up-migration latency ms multiplier=$HIGH median=$high_med min=$high_min max=$high_max samples:$high_vals"
        speedup=$(awk -v l="$low_med" -v h="$high_med" 'BEGIN { if (h + 0 <= 0) h = 0.001; printf "%.2f", l / h }')
        log_info "speedup median($LOW)/median($HIGH) = $speedup (need > $MIN_SPEEDUP)"
        if pelt_cmp "$speedup" gt "$MIN_SPEEDUP"; then
            test_result_record PASS "up-migration latency shorter at multiplier $HIGH (${high_med}ms) than at $LOW (${low_med}ms), speedup x$speedup"
        else
            test_result_record FAIL "up-migration latency not shortened by multiplier $HIGH: median ${high_med}ms vs ${low_med}ms at $LOW (speedup x$speedup, need > $MIN_SPEEDUP)"
        fi
    fi
fi

pelt_dmesg_check "after up-migration latency comparison" "$OUT_DIR/dmesg-after"
test_result_finish
