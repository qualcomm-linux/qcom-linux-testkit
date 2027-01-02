#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastcv.sh"
TESTNAME="FastCV_Simple_Deinterleave_Runtime_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"

BINARY=""
WARMUP=1
SAMPLES=10
TIMEOUT=60
MAX_MEDIAN_MS=""
RESULT_DIR="$SCRIPT_DIR/results/$TESTNAME/run-$(date '+%Y%m%d-%H%M%S')-$$"

# usage
# Print the CLI options. Output: help text on stdout. Returns: 0.
usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --binary PATH          fastcv_simple_test64 to run, default: PATH lookup" \
        "  --warmup N             unmeasured runs first, default: 1" \
        "  --samples N            measured runs, default: 10" \
        "  --timeout SECONDS      bound of each run, default: 60" \
        "  --max-median-ms MS     fail when the median run time is higher, default: report only" \
        "  -h, --help"
}

# parse_args ARG...
# Parse the CLI into the suite globals. Returns: 0, or 2 for invalid input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --binary|--warmup|--samples|--timeout|--max-median-ms)
                [ "$#" -ge 2 ] || { log_error "Missing value for $1"; return 2; }
                case "$1" in
                    --binary) BINARY="$2" ;;
                    --warmup) WARMUP="$2" ;;
                    --samples) SAMPLES="$2" ;;
                    --timeout) TIMEOUT="$2" ;;
                    --max-median-ms) MAX_MEDIAN_MS="$2" ;;
                esac
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                log_error "Unknown argument: $1"
                return 2
                ;;
        esac
    done
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
if ! parse_args "$@"; then
    usage >&2
    test_result_finish FAIL "$TESTNAME FAIL: invalid command line, see the usage above"
fi
if ! is_unsigned_number "$WARMUP" || ! is_unsigned_number "$SAMPLES" || [ "$SAMPLES" -eq 0 ] ||
   ! is_unsigned_number "$TIMEOUT" || [ "$TIMEOUT" -eq 0 ]; then
    test_result_finish FAIL "$TESTNAME FAIL: --warmup must be an unsigned integer, --samples and --timeout positive integers, warmup=$WARMUP samples=$SAMPLES timeout=$TIMEOUT"
fi
if [ -n "$MAX_MEDIAN_MS" ] && { ! is_unsigned_number "$MAX_MEDIAN_MS" || [ "$MAX_MEDIAN_MS" -eq 0 ]; }; then
    test_result_finish FAIL "$TESTNAME FAIL: --max-median-ms must be a positive integer, got $MAX_MEDIAN_MS"
fi
if ! mkdir -p "$RESULT_DIR"; then
    test_result_finish FAIL "$TESTNAME FAIL: cannot create evidence directory $RESULT_DIR"
fi

# Seed the clock before the first log line, so every result line carries a
# sane timestamp; durations stay monotonic because NTP can still step it.
ensure_reasonable_clock || log_warn "System clock is still unreasonable, durations stay monotonic"
wait_for_time_sync || log_info "Time sync not confirmed, durations stay monotonic"

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
log_info "[FASTCV-KPI] metric=fastcv_simple_test64 process run time (start to exit, monotonic ms) warmup=$WARMUP samples=$SAMPLES timeout=${TIMEOUT}s max_median_ms=${MAX_MEDIAN_MS:-report-only} evidence=$RESULT_DIR"

fastcv_prepare_runtime_packages fastcv-runtime fastcv-utils
case $? in
    0|2)
        ;;
    *)
        test_result_finish FAIL "FastCV runtime package preparation failed, os=$(pkg_detect_os_id) sets=fastcv-runtime fastcv-utils"
        ;;
esac

fastcv_simple_select_binary "$BINARY" ""
case $? in
    0)
        ;;
    1)
        test_result_finish SKIP "$FASTCV_SIMPLE_REASON"
        ;;
    *)
        test_result_finish FAIL "$FASTCV_SIMPLE_REASON"
        ;;
esac

trap 'bounded_timeout_cancel >/dev/null 2>&1; test_result_finalize FAIL "$TESTNAME FAIL: interrupted"; exit 1' INT TERM

failures=0
first_failure=""
run=1
total=$((WARMUP + SAMPLES))
: >"$RESULT_DIR/samples_ms.txt"
while [ "$run" -le "$total" ]; do
    if [ "$run" -le "$WARMUP" ]; then
        phase=warmup
    else
        phase=sample
    fi
    run_log="$RESULT_DIR/run-$run.log"
    if fastcv_simple_run_timed "$TIMEOUT" "$run_log" "$FASTCV_SIMPLE_BIN"; then
        verdict=pass
        [ "$phase" = sample ] && printf '%s\n' "$FASTCV_SIMPLE_WALL_MS" >>"$RESULT_DIR/samples_ms.txt"
    else
        verdict=fail
        failures=$((failures + 1))
        if [ -z "$first_failure" ]; then
            first_failure="run $run ($phase): $FASTCV_SIMPLE_REASON"
            log_file_with_label "FASTCV-OUTPUT-$run" "$run_log" 40
        fi
    fi
    log_info "[FASTCV-KPI] run=$run phase=$phase verdict=$verdict rc=$FASTCV_SIMPLE_RC wall_ms=$FASTCV_SIMPLE_WALL_MS"
    run=$((run + 1))
done

if [ "$failures" -gt 0 ]; then
    test_result_finish FAIL "$failures of $total fastcv_simple_test64 runs failed, no run time is reported for a failing utility, first at $first_failure"
fi

if ! stats=$(values_summary_stats 90 <"$RESULT_DIR/samples_ms.txt"); then
    test_result_finish FAIL "No run time sample was recorded although $SAMPLES runs passed, artifact=$RESULT_DIR/samples_ms.txt"
fi
read -r stat_n stat_min stat_median stat_max stat_p90 <<STATS
$stats
STATS
log_info "[FASTCV-KPI] run_time_ms samples=$stat_n min=$stat_min median=$stat_median max=$stat_max p90=$stat_p90 resolution_ms=10"

if [ -n "$MAX_MEDIAN_MS" ]; then
    if awk -v m="$stat_median" -v g="$MAX_MEDIAN_MS" 'BEGIN { exit !(m > g) }'; then
        test_result_finish FAIL "Median fastcv_simple_test64 run time ${stat_median} ms is above the ${MAX_MEDIAN_MS} ms goal (min=$stat_min max=$stat_max p90=$stat_p90)"
    fi
    test_result_finish PASS "Median fastcv_simple_test64 run time ${stat_median} ms meets the ${MAX_MEDIAN_MS} ms goal over $stat_n samples (min=$stat_min max=$stat_max p90=$stat_p90)"
fi
test_result_finish PASS "fastcv_simple_test64 run time over $stat_n passing samples: median=${stat_median} ms min=$stat_min max=$stat_max p90=$stat_p90 (no goal set)"
