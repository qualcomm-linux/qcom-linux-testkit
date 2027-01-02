#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# diag_mdlog start-to-first-data latency, stop latency and bytes logged per
# cycle (memory mode and QDSS mode), median/min/max over several samples.

# shellcheck disable=SC2034 # Globals are consumed by lib_diag.sh, lib_diag_cycle.sh and functestlib.sh.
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
    echo "DIAG_Mdlog_Cycle_KPI FAIL" >"$SCRIPT_DIR/DIAG_Mdlog_Cycle_KPI.res" 2>/dev/null || true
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
. "$TOOLS/lib_diag.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_diag_cycle.sh"

TESTNAME="DIAG_Mdlog_Cycle_KPI"
cd "$SCRIPT_DIR" || exit 1
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

# Globals read by lib_diag.sh.
DIAG_STARTUP_TIMEOUT_SECS="${DIAG_STARTUP_TIMEOUT_SECS:-15}"
DIAG_STOP_TIMEOUT_SECS="${DIAG_STOP_TIMEOUT_SECS:-10}"
DIAG_FILE_SIZE="${DIAG_FILE_SIZE:-20}"
DIAG_FILE_COUNT="${DIAG_FILE_COUNT:-2}"
DIAG_MASK_FILE="${DIAG_MASK_FILE:-}"
DIAG_MASK_LIST=""
DIAG_PERIPHERAL_MASK="${DIAG_PERIPHERAL_MASK:-}"
DIAG_PROCESSOR_MASK=""
DIAG_USERPD_MASK=""
DIAG_QDSS_MASK=""
DIAG_TX_MODE=""
DIAG_BUFFER_PERIPHERAL_MASK=""
DIAG_ETR_BUFFER_SIZE=""
DIAG_QMDL2_V2="0"
DIAG_PROBE_OPTIONAL_HELP="0"
DIAG_ARTIFACT_DIR="${DIAG_ARTIFACT_DIR:-./diag_artifacts}"
DIAG_KEEP_ARTIFACTS="${DIAG_KEEP_ARTIFACTS:-1}"
DIAG_KPI_WARMUP="${DIAG_KPI_WARMUP:-2}"
DIAG_KPI_SAMPLES="${DIAG_KPI_SAMPLES:-10}"
DIAG_KPI_MAX_START_MS="${DIAG_KPI_MAX_START_MS:-}"
DIAG_KPI_MIN_BYTES="${DIAG_KPI_MIN_BYTES:-}"
DC_QDSS_MASK="${DIAG_CYCLE_QDSS_MASK:-}"
DC_ETR_SIZE="${DIAG_CYCLE_ETR_SIZE:-}"
DC_DWELL_SECS="${DIAG_CYCLE_DWELL_SECS:-3}"
DC_START_TIMEOUT_SECS="${DIAG_CYCLE_START_TIMEOUT_SECS:-15}"
DIAG_CYCLE_MODES="${DIAG_CYCLE_MODES:-auto}"

usage() {
    cat <<EOF_USAGE
Usage: $0 [options]
  --warmup N                unsampled cycles per mode (default $DIAG_KPI_WARMUP)
  --samples N               sampled cycles per mode (default $DIAG_KPI_SAMPLES)
  --max-start-ms MS         optional goal for the median start latency (default none)
  --min-bytes N             optional goal for the median bytes per cycle (default none)
  --modes auto|memory|qdss  modes to run, auto = memory plus QDSS when available (default $DIAG_CYCLE_MODES)
  --dwell SECONDS           logging time per cycle (default $DC_DWELL_SECS)
  --start-timeout SECONDS   wait for the first non-empty log file (default $DC_START_TIMEOUT_SECS)
  --stop-timeout SECONDS    bound for a clean stop after SIGINT (default $DIAG_STOP_TIMEOUT_SECS)
  --qdss-mask VALUE         value for diag_mdlog -q (default 1 when unset)
  --etr-size VALUE          value for diag_mdlog -y (default none)
  --mask-file PATH          diag mask file for diag_mdlog -f (default device masks)
  --file-size N --file-count N  diag_mdlog -s / -n (defaults $DIAG_FILE_SIZE / $DIAG_FILE_COUNT)
  --help
EOF_USAGE
}

bad_option() {
    log_error "$1"
    usage
    echo "$TESTNAME FAIL" >"$RES_FILE"
    exit 1
}

need_value() {
    if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
        bad_option "Missing value for ${1:-option}"
    fi
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --warmup) need_value "$@"; shift; DIAG_KPI_WARMUP="$1" ;;
        --samples) need_value "$@"; shift; DIAG_KPI_SAMPLES="$1" ;;
        --max-start-ms) need_value "$@"; shift; DIAG_KPI_MAX_START_MS="$1" ;;
        --min-bytes) need_value "$@"; shift; DIAG_KPI_MIN_BYTES="$1" ;;
        --modes) need_value "$@"; shift; DIAG_CYCLE_MODES="$1" ;;
        --dwell) need_value "$@"; shift; DC_DWELL_SECS="$1" ;;
        --start-timeout) need_value "$@"; shift; DC_START_TIMEOUT_SECS="$1" ;;
        --stop-timeout) need_value "$@"; shift; DIAG_STOP_TIMEOUT_SECS="$1" ;;
        --qdss-mask) need_value "$@"; shift; DC_QDSS_MASK="$1" ;;
        --etr-size) need_value "$@"; shift; DC_ETR_SIZE="$1" ;;
        --mask-file) need_value "$@"; shift; DIAG_MASK_FILE="$1" ;;
        --file-size) need_value "$@"; shift; DIAG_FILE_SIZE="$1" ;;
        --file-count) need_value "$@"; shift; DIAG_FILE_COUNT="$1" ;;
        --help) usage; exit 0 ;;
        *) bad_option "Unknown argument: $1" ;;
    esac
    shift
done

for dv_pair in \
    "dwell|$DC_DWELL_SECS" \
    "start-timeout|$DC_START_TIMEOUT_SECS" \
    "stop-timeout|$DIAG_STOP_TIMEOUT_SECS" \
    "file-size|$DIAG_FILE_SIZE" \
    "file-count|$DIAG_FILE_COUNT" \
    "warmup|$DIAG_KPI_WARMUP" \
    "samples|$DIAG_KPI_SAMPLES"; do
    dv_name="${dv_pair%%|*}"
    dv_val="${dv_pair#*|}"
    if ! diag_is_positive_integer "$dv_val"; then
        bad_option "--$dv_name must be a positive integer, got '$dv_val'"
    fi
done

if [ -n "$DC_QDSS_MASK" ]; then
    DC_QDSS_MASK_SRC="operator"
else
    DC_QDSS_MASK="1"
    DC_QDSS_MASK_SRC="built-in default"
fi

cleanup() {
    diag_cleanup_owned_processes
    return 0
}
TEST_RESULT_CLEANUP=cleanup
trap 'cleanup; test_result_finish FAIL "interrupted by a signal"' HUP INT TERM

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME: modes=$DIAG_CYCLE_MODES dwell=${DC_DWELL_SECS}s start_timeout=${DC_START_TIMEOUT_SECS}s stop_timeout=${DIAG_STOP_TIMEOUT_SECS}s warmup=$DIAG_KPI_WARMUP samples=$DIAG_KPI_SAMPLES goals: start<=${DIAG_KPI_MAX_START_MS:-none}ms bytes>=${DIAG_KPI_MIN_BYTES:-none}"
log_info "Target: kernel=$(uname -r) arch=$(uname -m) date=$(date 2>/dev/null)"
if command -v detect_platform >/dev/null 2>&1; then
    detect_platform
    log_info "Platform: machine='${PLATFORM_MACHINE:-unknown}' target='${PLATFORM_TARGET:-unknown}'"
fi

if ! diag_cycle_setup "$TESTNAME"; then
    test_result_finish SKIP "$DC_SKIP_REASON"
fi
if ! diag_cycle_probe_modes "$DIAG_CYCLE_MODES"; then
    test_result_finish SKIP "$DC_SKIP_REASON"
fi
if [ "$(diag_result_count FAIL)" -gt 0 ]; then
    diag_print_summary
    test_result_finish FAIL "DIAG prerequisite check failed, see the table above"
fi


DC_ALL_MODES=""
if [ "$DC_MEMORY_OK" -eq 1 ]; then
    DC_ALL_MODES="memory"
fi
if [ "$DC_QDSS_OK" -eq 1 ] && [ "$DIAG_CYCLE_MODES" != "memory" ]; then
    DC_ALL_MODES="$DC_ALL_MODES qdss"
fi
if [ -z "$DC_ALL_MODES" ]; then
    test_result_finish SKIP "no mode can run: ${DC_QDSS_REASON:-none selected}"
fi

KPI_DIR="$PWD/results/$TESTNAME"
mkdir -p "$KPI_DIR" || test_result_finish FAIL "cannot create $KPI_DIR"
KPI_TABLE="$KPI_DIR/kpi.tsv"
printf 'mode\tmetric\tunit\tsamples\tmin\tmedian\tmax\n' >"$KPI_TABLE"

for MODE in $DC_ALL_MODES; do
    log_info "=== KPI $MODE: warmup=$DIAG_KPI_WARMUP samples=$DIAG_KPI_SAMPLES dwell=${DC_DWELL_SECS}s build=$(uname -r) workload=diag_mdlog -s $DIAG_FILE_SIZE -n $DIAG_FILE_COUNT ==="
    : >"$KPI_DIR/$MODE.start"
    : >"$KPI_DIR/$MODE.stop"
    : >"$KPI_DIR/$MODE.bytes"
    : >"$KPI_DIR/$MODE.rate"
    printf '%s\n' "sample mode first_data_ms stop_ms files bytes"
    i=1
    bad=0
    total=$((DIAG_KPI_WARMUP + DIAG_KPI_SAMPLES))
    while [ "$i" -le "$total" ]; do
        if ! diag_cycle_once "$MODE" "$i"; then
            test_result_record FAIL "$MODE KPI cycle $i is invalid: $DC_WHY"
            bad=1
            break
        fi
        if [ "$i" -le "$DIAG_KPI_WARMUP" ]; then
            log_info "[$MODE #$i] warm-up, not sampled"
        else
            printf '%s\n' "$i $MODE ${DC_START_MS:-n/a} $DC_STOP_MS $DC_FILES $DC_BYTES"
            if [ -n "$DC_START_MS" ]; then
                printf '%s\n' "$DC_START_MS" >>"$KPI_DIR/$MODE.start"
            fi
            printf '%s\n' "$DC_STOP_MS" >>"$KPI_DIR/$MODE.stop"
            printf '%s\n' "$DC_BYTES" >>"$KPI_DIR/$MODE.bytes"
            awk -v b="$DC_BYTES" -v d="$DC_DWELL_SECS" 'BEGIN { printf "%.0f\n", b / d }' >>"$KPI_DIR/$MODE.rate"
        fi
        i=$((i + 1))
    done
    [ "$bad" -eq 0 ] || continue

    for metric in start:ms stop:ms bytes:bytes rate:bytes/s; do
        m="${metric%%:*}"
        unit="${metric#*:}"
        stats="$(diag_cycle_stats "$KPI_DIR/$MODE.$m")"
        read -r n smin smed smax <<EOF_STATS
$stats
EOF_STATS
        log_info "KPI $MODE $m: n=$n min=$smin median=$smed max=$smax $unit"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$MODE" "$m" "$unit" "$n" "$smin" "$smed" "$smax" >>"$KPI_TABLE"
        if [ "$n" -eq 0 ]; then
            test_result_record FAIL "$MODE $m: no valid sample (first data not observed while running), measurement invalid"
        elif [ "$m" = "start" ] && [ "$n" -lt "$DIAG_KPI_SAMPLES" ]; then
            test_result_record FAIL "$MODE start latency: only n=$n of $DIAG_KPI_SAMPLES samples saw first data while running, measurement invalid"
        fi
        case "$m" in
            start)
                if [ "$n" -gt 0 ] && [ -n "$DIAG_KPI_MAX_START_MS" ] && [ "$(awk -v a="$smed" -v b="$DIAG_KPI_MAX_START_MS" 'BEGIN { print (a > b) }')" -eq 1 ]; then
                    test_result_record FAIL "$MODE start latency median $smed ms exceeds goal $DIAG_KPI_MAX_START_MS ms"
                fi
                ;;
            bytes)
                if [ "$n" -gt 0 ] && [ -n "$DIAG_KPI_MIN_BYTES" ] && [ "$(awk -v a="$smed" -v b="$DIAG_KPI_MIN_BYTES" 'BEGIN { print (a < b) }')" -eq 1 ]; then
                    test_result_record FAIL "$MODE bytes per cycle median $smed is below goal $DIAG_KPI_MIN_BYTES"
                fi
                ;;
        esac
    done
    if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
        test_result_record PASS "$MODE KPI: $DIAG_KPI_SAMPLES samples measured with verified non-empty output per cycle"
    fi
done

log_info "KPI table ($KPI_TABLE):"
while IFS= read -r row; do
    log_info "KPI-ROW $row"
done <"$KPI_TABLE"
diag_print_summary
if [ "$DIAG_KEEP_ARTIFACTS" = "0" ]; then
    rm -rf "$DIAG_RUN_DIR"
fi
test_result_finish
