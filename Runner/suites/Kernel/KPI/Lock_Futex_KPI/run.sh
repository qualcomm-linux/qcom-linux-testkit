#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Futex lock KPIs over --repeats measurements: uncontended lock/unlock pairs
# per second (one process: test-and-set, FUTEX_WAKE after each unlock),
# contended handoff throughput (--contenders processes on one lock word,
# sleeping in FUTEX_WAIT), and the wake latency from a FUTEX_WAKE call to the
# sleeping waiter's return, p50 and p99. Median, min and max are reported.
# Goals are optional; without them the values are reported only.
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
# shellcheck disable=SC1091
. "$TOOLS/lib_lock.sh"

TESTNAME="Lock_Futex_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

REPEATS=5
MEASURE_SECONDS=5
CONTENDERS=auto
WAKE_ROUNDS=2000
MIN_UNCONTENDED_OPS=""
MIN_CONTENDED_OPS=""
MAX_WAKE_P50_US=""
MAX_WAKE_P99_US=""

usage() {
    cat <<USAGE
Usage: $0 [options]

  --repeats N                Measurements of each KPI (default $REPEATS)
  --seconds S                Length of each throughput measurement (default $MEASURE_SECONDS)
  --contenders N|auto        Processes in the contended measurement (default auto: online CPUs)
  --wake-rounds N            Wake latency samples per measurement (default $WAKE_ROUNDS)
  --min-uncontended-ops N    Optional goal: median uncontended lock/unlock pairs per second
  --min-contended-ops N      Optional goal: median contended handoffs per second
  --max-wake-p50-us U        Optional goal: median of the wake latency p50, microseconds
  --max-wake-p99-us U        Optional goal: median of the wake latency p99, microseconds
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --repeats|--seconds|--contenders|--wake-rounds|--min-uncontended-ops|--min-contended-ops|--max-wake-p50-us|--max-wake-p99-us)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
            case "$1" in
                --repeats) REPEATS=$2 ;;
                --seconds) MEASURE_SECONDS=$2 ;;
                --contenders) CONTENDERS=$2 ;;
                --wake-rounds) WAKE_ROUNDS=$2 ;;
                --min-uncontended-ops) MIN_UNCONTENDED_OPS=$2 ;;
                --min-contended-ops) MIN_CONTENDED_OPS=$2 ;;
                --max-wake-p50-us) MAX_WAKE_P50_US=$2 ;;
                --max-wake-p99-us) MAX_WAKE_P99_US=$2 ;;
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

lock_count_default "$CONTENDERS" 1 --contenders
CONTENDERS=$LOCK_COUNT
CONTENDERS_SOURCE=$LOCK_COUNT_SOURCE
for spec in "--repeats:$REPEATS:1" "--seconds:$MEASURE_SECONDS:1" "--contenders:$CONTENDERS:2" \
            "--wake-rounds:$WAKE_ROUNDS:10"; do
    name=${spec%%:*}
    val=${spec#*:}
    lock_need_uint "$name" "${val%:*}" "${val#*:}" || test_result_finish FAIL "$LOCK_REASON"
done
# A goal is a positive number; 0 would pass any measurement.
for spec in "--min-uncontended-ops:$MIN_UNCONTENDED_OPS" "--min-contended-ops:$MIN_CONTENDED_OPS" \
            "--max-wake-p50-us:$MAX_WAKE_P50_US" "--max-wake-p99-us:$MAX_WAKE_P99_US"; do
    val=${spec#*:}
    [ -n "$val" ] || continue
    lock_need_uint "${spec%%:*}" "$val" 1 || test_result_finish FAIL "$LOCK_REASON"
done

ensure_reasonable_clock || log_warn "Wall clock still unset; durations use the monotonic clock"
wait_for_time_sync || log_warn "Time is not synchronized; durations use the monotonic clock"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Kernel $(uname -r), repeats=$REPEATS, ${MEASURE_SECONDS} s per throughput measurement, contenders=$CONTENDERS ($CONTENDERS_SOURCE), wake rounds=$WAKE_ROUNDS"
log_info "Goals: uncontended>=${MIN_UNCONTENDED_OPS:-none} contended>=${MIN_CONTENDED_OPS:-none} wake_p50<=${MAX_WAKE_P50_US:-none} us wake_p99<=${MAX_WAKE_P99_US:-none} us"

lock_client_prepare "$OUT_DIR"
case $? in
    0) ;;
    1|3) test_result_finish SKIP "$LOCK_REASON" ;;
    *) test_result_finish FAIL "$LOCK_REASON" ;;
esac

lock_client_run kpi "$OUT_DIR" "$((REPEATS * (MEASURE_SECONDS * 2 + 90) + 60))" kpi --dir "$OUT_DIR/kpi" \
    --seconds "$MEASURE_SECONDS" --repeats "$REPEATS" --contenders "$CONTENDERS" --wake-rounds "$WAKE_ROUNDS"
case "$LOCK_CLIENT_STATUS" in
    OK|FAIL) ;;
    UNAVAILABLE) test_result_finish SKIP "Futex KPI client: $LOCK_CLIENT_REASON" ;;
    *) test_result_finish FAIL "Futex KPI client ended $LOCK_CLIENT_STATUS: $LOCK_CLIENT_REASON" ;;
esac
lock_record_checks "$LOCK_CLIENT_LOG"

KPI_TSV="$OUT_DIR/kpi.tsv"
printf 'kpi\tunit\tmedian\tmin\tmax\trepeats\n' >"$KPI_TSV"
for spec in "uncontended:ops/s" "contended:ops/s" "p50:us" "p99:us"; do
    key=${spec%%:*}
    med=$(lock_kv "$LOCK_CLIENT_LOG" "kpi_${key}_median")
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$key" "${spec#*:}" "$med" \
        "$(lock_kv "$LOCK_CLIENT_LOG" "kpi_${key}_min")" "$(lock_kv "$LOCK_CLIENT_LOG" "kpi_${key}_max")" \
        "$REPEATS" >>"$KPI_TSV"
done
log_file_with_label KPI "$KPI_TSV"

UNC=$(lock_kv "$LOCK_CLIENT_LOG" kpi_uncontended_median)
CON=$(lock_kv "$LOCK_CLIENT_LOG" kpi_contended_median)
P50=$(lock_kv "$LOCK_CLIENT_LOG" kpi_p50_median)
P99=$(lock_kv "$LOCK_CLIENT_LOG" kpi_p99_median)
if awk -v a="$UNC" -v b="$CON" -v c="$P50" -v d="$P99" 'BEGIN { exit !(a > 0 && b > 0 && c > 0 && d > 0) }'; then
    test_result_record PASS "Measured over $REPEATS repeats: uncontended $UNC ops/s, contended ($CONTENDERS processes) $CON ops/s, wake latency p50 $P50 us, p99 $P99 us (medians)"
else
    test_result_record FAIL "A futex KPI was not measured: uncontended=${UNC:-none} contended=${CON:-none} wake_p50=${P50:-none} wake_p99=${P99:-none}, see $LOCK_CLIENT_LOG"
fi
lock_kpi_goal "Uncontended lock/unlock" "$UNC" "$MIN_UNCONTENDED_OPS" ops/s min
lock_kpi_goal "Contended handoff" "$CON" "$MIN_CONTENDED_OPS" ops/s min
lock_kpi_goal "Wake latency p50" "$P50" "$MAX_WAKE_P50_US" us max
lock_kpi_goal "Wake latency p99" "$P99" "$MAX_WAKE_P99_US" us max
test_result_finish
