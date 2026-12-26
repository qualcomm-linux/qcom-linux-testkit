#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# OpenCV FastCV HAL KPI: median milliseconds per perf case of the HAL-dispatched
# functions from opencv_perf_core and opencv_perf_imgproc, with an optional goal.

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
. "$TOOLS/lib_opencv_hal.sh"

TESTNAME="OpenCV_FastCV_HAL_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

BUILD_DIR="${BUILD_DIR:-.}"
TESTDATA_PATH="${TESTDATA_PATH:-}"
TIMEOUT_SECS="${TIMEOUT_SECS:-600}"
SAMPLES="${SAMPLES:-10}"
FUNCTIONS="${FUNCTIONS:-arithm convertTo resize warpAffine GaussianBlur Sobel threshold remap}"
HAL_INFO_FILE="${HAL_INFO_FILE:-}"
DEADLINE_SECS="${DEADLINE_SECS:-600}"
START_EPOCH=$(date +%s)
MAX_MEDIAN_MS="${MAX_MEDIAN_MS:-}"

print_usage() {
    cat <<EOF
Usage: $0 [options]
  --build-dir <path>    Directory with OpenCV binaries (default: . then PATH)
  --testdata <path>     OPENCV_TEST_DATA_PATH (default: auto-detect)
  --timeout <sec>       Bound per perf run (default: 600)
  --samples <N>         Perf samples per case (default: 10)
  --functions "<list>"  HAL functions (default: all eight)
  --max-median-ms <ms>  Optional goal: FAIL when a function's median exceeds it
  --hal-info-file <f>   Use this build-information text
  --deadline <sec>      Total time budget of this run (default: 600)
  -h|--help             Show this help
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --build-dir|--testdata|--timeout|--samples|--functions|--hal-info-file|--deadline|--max-median-ms)
            [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
            case "$1" in
                --build-dir) BUILD_DIR="$2" ;;
                --testdata) TESTDATA_PATH="$2" ;;
                --timeout) TIMEOUT_SECS="$2" ;;
                --samples) SAMPLES="$2" ;;
                --functions) FUNCTIONS="$2" ;;
                --hal-info-file) HAL_INFO_FILE="$2" ;;
                --deadline) DEADLINE_SECS="$2" ;;
                --max-median-ms) MAX_MEDIAN_MS="$2" ;;
            esac
            shift 2
            ;;
        -h|--help)
            print_usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unknown option: $1"
            ;;
    esac
done

for fh_num in "$TIMEOUT_SECS" "$SAMPLES"; do
    if ! is_unsigned_number "$fh_num" || [ "$fh_num" -eq 0 ]; then
        test_result_finish FAIL "TIMEOUT_SECS and SAMPLES must be positive integers, received '$fh_num'"
    fi
done
if [ -n "$MAX_MEDIAN_MS" ]; then
    case "$MAX_MEDIAN_MS" in
        *[!0-9.]*|"") test_result_finish FAIL "--max-median-ms must be a number, received '$MAX_MEDIAN_MS'" ;;
    esac
fi
if [ -n "$HAL_INFO_FILE" ] && [ ! -r "$HAL_INFO_FILE" ]; then
    test_result_finish FAIL "--hal-info-file $HAL_INFO_FILE is not readable"
fi
if ! is_unsigned_number "$DEADLINE_SECS" || [ "$DEADLINE_SECS" -eq 0 ]; then
    test_result_finish FAIL "DEADLINE_SECS must be a positive integer, received '$DEADLINE_SECS'"
fi
for fh_fn in $FUNCTIONS; do
    if ! ocvhal_function_spec "$fh_fn" >/dev/null; then
        test_result_finish FAIL "Unknown HAL function '$fh_fn' in --functions"
    fi
done

LOG_DIR="${LOG_DIR:-$PWD/logs}"
mkdir -p "$LOG_DIR" || test_result_finish FAIL "Cannot create log directory $LOG_DIR"
RESULTS_DIR="$PWD/results/$TESTNAME"
mkdir -p "$RESULTS_DIR" || test_result_finish FAIL "Cannot create results directory $RESULTS_DIR"

if [ -z "$TESTDATA_PATH" ] && [ -z "${OPENCV_TEST_DATA_PATH:-}" ]; then
    for fh_cand in /var/testdata /usr/share/opencv4/testdata /usr/share/opencv/testdata /opt/opencv_extra/testdata; do
        if [ -d "$fh_cand" ]; then
            TESTDATA_PATH="$fh_cand"
            break
        fi
    done
fi
if [ -n "$TESTDATA_PATH" ]; then
    OPENCV_TEST_DATA_PATH="$TESTDATA_PATH"
    export OPENCV_TEST_DATA_PATH
fi

log_info "Config: build_dir=$BUILD_DIR functions='$FUNCTIONS' timeout=${TIMEOUT_SECS}s testdata=${OPENCV_TEST_DATA_PATH:-<none>}"

CORE_BIN=$(ocvhal_find_bin opencv_perf_core "$BUILD_DIR") || CORE_BIN=""
IMG_BIN=$(ocvhal_find_bin opencv_perf_imgproc "$BUILD_DIR") || IMG_BIN=""
if [ -z "$CORE_BIN" ] && [ -z "$IMG_BIN" ]; then
    test_result_finish SKIP "opencv_perf_core and opencv_perf_imgproc are not installed (searched $BUILD_DIR and PATH)"
fi
log_info "Binaries: core=${CORE_BIN:-<missing>} imgproc=${IMG_BIN:-<missing>}"

INFO_FILE="$RESULTS_DIR/build_info.txt"
if [ -n "$HAL_INFO_FILE" ]; then
    cp "$HAL_INFO_FILE" "$INFO_FILE" || test_result_finish FAIL "Cannot copy $HAL_INFO_FILE"
else
    ocvhal_collect_build_info "$INFO_FILE" "$BUILD_DIR" ||
        test_result_finish SKIP "No OpenCV build information available (opencv_version is not installed or printed nothing, cannot read build information)"
fi
log_file_with_label OPENCV-BUILD-INFO "$INFO_FILE" 120
if ! ocvhal_info_lists_fastcv_hal "$INFO_FILE"; then
    test_result_finish SKIP "OpenCV build information does not list the FastCV HAL (base image or HAL not built)"
fi
test_result_record PASS "Build information lists the FastCV HAL"


CSV="$RESULTS_DIR/kpi.csv"
printf 'function,binary,case,median_ms\n' >"$CSV"
printf '%-12s %-18s %12s  %s\n' function binary median_ms case
fh_done=0
for fh_fn in $FUNCTIONS; do
    fh_spec=$(ocvhal_function_spec "$fh_fn")
    fh_name=$(printf '%s' "${fh_spec%% *}" | sed 's/_test_/_perf_/')
    fh_filter=${fh_spec#* }
    case "$fh_name" in
        opencv_perf_core) fh_bin="$CORE_BIN" ;;
        *) fh_bin="$IMG_BIN" ;;
    esac
    if [ -z "$fh_bin" ]; then
        test_result_record SKIP "$fh_fn: $fh_name is not installed"
        continue
    fi
    fh_log="$RESULTS_DIR/$fh_fn.log"
    fh_to=$(ocvhal_budget_timeout "$START_EPOCH" "$DEADLINE_SECS" "$TIMEOUT_SECS")
    if [ "$fh_to" -eq 0 ]; then
        test_result_record SKIP "$fh_fn: run time budget of ${DEADLINE_SECS}s used up before this function ran (slow board; raise --deadline)"
        continue
    fi
    # OpenCV perf runs a warm-up iteration per case before sampling.
    run_with_managed_timeout "$fh_to" "$LOG_DIR" "$TESTNAME" \
        "$fh_bin" --gtest_color=no "--gtest_filter=$fh_filter" --perf_impl=plain \
        "--perf_min_samples=$SAMPLES" "--perf_force_samples=$SAMPLES" >"$fh_log" 2>&1
    fh_rc=$?
    ocvhal_gtest_verdict "$fh_log" 1
    if ! ocvhal_rc_ok "$fh_rc" || [ "$OCVHAL_VERDICT" = FAIL ]; then
        ocvhal_log_failures "$fh_fn" "$fh_log"
        log_file_with_label "OPENCV-$fh_fn" "$fh_log" 60
        test_result_record FAIL "$fh_fn ($fh_name, rc=$fh_rc): perf run invalid: ${OCVHAL_REASON:-nonzero exit}"
        continue
    fi
    if [ "$OCVHAL_VERDICT" = SKIP ]; then
        test_result_record SKIP "$fh_fn: $OCVHAL_REASON"
        continue
    fi
    if [ "$OCVHAL_NODATA" -gt 0 ]; then
        log_info "$fh_fn: $OCVHAL_NODATA perf case(s) excluded, OpenCV test data not installed"
    fi
    fh_cases="$RESULTS_DIR/$fh_fn.cases"
    ocvhal_perf_cases "$fh_log" >"$fh_cases"
    if [ ! -s "$fh_cases" ]; then
        log_file_with_label "OPENCV-$fh_fn" "$fh_log" 40
        test_result_record FAIL "$fh_fn: perf run passed but printed no PERFSTAT median, measurement invalid"
        continue
    fi
    fh_over=0
    fh_n=0
    while IFS="$(printf '\t')" read -r fh_case fh_med; do
        fh_n=$((fh_n + 1))
        printf '%-12s %-18s %12s  %s\n' "$fh_fn" "$fh_name" "$fh_med" "$fh_case"
        printf '%s,%s,"%s",%s\n' "$fh_fn" "$fh_name" "$fh_case" "$fh_med" >>"$CSV"
        if [ -n "$MAX_MEDIAN_MS" ] && awk -v m="$fh_med" -v g="$MAX_MEDIAN_MS" 'BEGIN{exit !(m > g)}'; then
            fh_over=$((fh_over + 1))
            log_info "GOAL MISS $fh_fn: case '$fh_case' median ${fh_med} ms > ${MAX_MEDIAN_MS} ms"
        fi
    done <"$fh_cases"
    fh_done=$((fh_done + 1))
    fh_stats=$(cut -f2 "$fh_cases" | ocvhal_stats)
    # shellcheck disable=SC2086
    set -- $fh_stats
    if [ "$fh_over" -gt 0 ]; then
        test_result_record FAIL "$fh_fn: $fh_over of $fh_n cases exceed goal ${MAX_MEDIAN_MS} ms per case (median of cases $2 ms, min $3, max $4)"
    else
        test_result_record PASS "$fh_fn: $fh_n cases measured, median of case medians $2 ms min $3 max $4 (goal ${MAX_MEDIAN_MS:-none} ms per case)"
    fi
done
log_info "KPI table: $CSV (one row per perf case, workload: OpenCV perf_core/perf_imgproc, samples=$SAMPLES, goal=${MAX_MEDIAN_MS:-none} per case)"
if [ "$fh_done" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "No KPI measured: perf filters matched no tests or binaries missing"
fi
test_result_finish
