#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# KPI: idle-board compaction activity per second under the current
# vm.compaction_proactiveness: compact_migrate_scanned, compact_daemon_wake and
# kcompactd scheduling per interval, with warm-up and median/min/max.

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
. "$TOOLS/lib_vm_compaction.sh"

TESTNAME="VM_Compaction_Proactiveness_Idle_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

SAMPLES=5
INTERVAL=10
WARMUP=5
MAX_SCAN_MEDIAN=""

usage() {
    cat <<USAGE
Usage: $0 [--samples N] [--interval SEC] [--warmup SEC] [--max-scan-median N] [--help]

  --samples          Number of intervals, 3..100 (default $SAMPLES).
  --interval         Interval length in seconds, 1..600 (default $INTERVAL).
  --warmup           Seconds to wait before sampling, 0..600 (default $WARMUP).
  --max-scan-median  Optional goal: median compact_migrate_scanned delta per
                     interval. Missing it FAILs. No default goal exists.
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples|--interval|--warmup|--max-scan-median)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --samples) SAMPLES=$2 ;;
                --interval) INTERVAL=$2 ;;
                --warmup) WARMUP=$2 ;;
                --max-scan-median) MAX_SCAN_MEDIAN=$2 ;;
            esac
            shift 2
            ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

if ! is_unsigned_number "$SAMPLES" || [ "$SAMPLES" -lt 3 ] || [ "$SAMPLES" -gt 100 ]; then
    test_result_finish FAIL "--samples must be an integer 3..100, got '$SAMPLES'"
fi
if ! is_unsigned_number "$INTERVAL" || [ "$INTERVAL" -lt 1 ] || [ "$INTERVAL" -gt 600 ]; then
    test_result_finish FAIL "--interval must be an integer 1..600, got '$INTERVAL'"
fi
if ! is_unsigned_number "$WARMUP" || [ "$WARMUP" -gt 600 ]; then
    test_result_finish FAIL "--warmup must be an integer 0..600, got '$WARMUP'"
fi
if [ -n "$MAX_SCAN_MEDIAN" ] && ! is_unsigned_number "$MAX_SCAN_MEDIAN"; then
    test_result_finish FAIL "--max-scan-median must be an unsigned integer, got '$MAX_SCAN_MEDIAN'"
fi
trap 'test_result_finish FAIL "Compaction idle KPI interrupted"' HUP INT TERM

vmc_common_checks
case $? in
    0) ;;
    2) test_result_finish SKIP "$VMC_REASON" ;;
    *) test_result_finish FAIL "$VMC_REASON" ;;
esac
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
TABLE="$OUT_DIR/kpi.tsv"
log_info "Kernel $(uname -r 2>/dev/null) value=$(vmc_read_value) samples=$SAMPLES interval=${INTERVAL}s warmup=${WARMUP}s workload=idle board, base image"
log_info "Evidence: $OUT_DIR"

sleep "$WARMUP"
printf 'sample\tscan_delta\twake_delta\tkcompactd_switches\tcpu_idle_pct\n' >"$TABLE"
i=1
while [ "$i" -le "$SAMPLES" ]; do
    S0=$(vmc_vmstat compact_migrate_scanned) || S0=""
    W0=$(vmc_vmstat compact_daemon_wake) || W0=""
    C0=$(vmc_cpu_times) || C0=""
    K0=$(vmc_kcompactd_switches | awk '{ t += $2 } END { print t + 0 }')
    sleep "$INTERVAL"
    S1=$(vmc_vmstat compact_migrate_scanned) || S1=""
    W1=$(vmc_vmstat compact_daemon_wake) || W1=""
    C1=$(vmc_cpu_times) || C1=""
    K1=$(vmc_kcompactd_switches | awk '{ t += $2 } END { print t + 0 }')
    if ! is_unsigned_number "$S0" || ! is_unsigned_number "$S1" ||
       ! is_unsigned_number "$W0" || ! is_unsigned_number "$W1" ||
       [ "$S1" -lt "$S0" ] || [ "$W1" -lt "$W0" ]; then
        test_result_finish FAIL "Sample $i invalid: vmstat compact_migrate_scanned '$S0' -> '$S1', compact_daemon_wake '$W0' -> '$W1'"
    fi
    IDLE=$(printf '%s %s\n' "$C0" "$C1" | awk '{ t = $4 - $2; if (t > 0) printf "%d", 100 * ($3 - $1) / t }')
    printf '%s\t%s\t%s\t%s\t%s\n' "$i" "$((S1 - S0))" "$((W1 - W0))" "$((K1 - K0))" "${IDLE:-na}" >>"$TABLE"
    log_info "sample $i: scan_delta=$((S1 - S0)) wake_delta=$((W1 - W0)) kcompactd_switches=$((K1 - K0)) cpu_idle=${IDLE:-na}%"
    i=$((i + 1))
done

# column <n>: print median, min, max of the column in the table.
stats() {
    awk -F'\t' -v c="$1" 'NR > 1 { print $c }' "$TABLE" | sort -n | awk '
        { v[NR] = $1 }
        END { m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
              printf "median=%s min=%s max=%s\n", m, v[1], v[NR] }'
}
log_info "KPI results (per ${INTERVAL}s interval, n=$SAMPLES):"
log_info "  compact_migrate_scanned pages: $(stats 2)"
log_info "  compact_daemon_wake events: $(stats 3)"
log_info "  kcompactd scheduler switches: $(stats 4)"
cat "$TABLE"
test_result_record PASS "Measured $SAMPLES intervals of ${INTERVAL}s with verified counters, table $TABLE"
if [ -n "$MAX_SCAN_MEDIAN" ]; then
    MED=$(stats 2 | sed 's/^median=\([0-9.]*\).*/\1/')
    if awk -v m="$MED" -v g="$MAX_SCAN_MEDIAN" 'BEGIN { exit !(m <= g) }'; then
        test_result_record PASS "Median compact_migrate_scanned $MED <= goal $MAX_SCAN_MEDIAN per ${INTERVAL}s"
    else
        test_result_record FAIL "Median compact_migrate_scanned $MED exceeds goal $MAX_SCAN_MEDIAN per ${INTERVAL}s"
    fi
else
    log_info "No --max-scan-median goal supplied, values are reported only"
fi
test_result_finish
