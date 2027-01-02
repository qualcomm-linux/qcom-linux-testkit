#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# OpenCV FastCV HAL KPI: median milliseconds per perf case of the FastCV HAL
# functions from opencv_perf_core and opencv_perf_imgproc, measured over the
# cases the FastCV hook accepts, with an optional goal.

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
FUNCTIONS="${FUNCTIONS:-$OCVHAL_DEFAULT_PERF_FUNCTIONS}"
HAL_INFO_FILE="${HAL_INFO_FILE:-}"
DEADLINE_SECS="${DEADLINE_SECS:-600}"
MAX_MEDIAN_MS="${MAX_MEDIAN_MS:-}"

print_usage() {
    cat <<EOF
Usage: $0 [options]
  --build-dir <path>    Directory with OpenCV binaries (default: . then PATH)
  --testdata <path>     OPENCV_TEST_DATA_PATH (default: auto-detect)
  --timeout <sec>       Bound per perf run (default: 600)
  --samples <N>         Perf samples per case (default: 10)
  --functions "<list>"  FastCV HAL functions: meanStdDev GaussianBlur Sobel
                        medianBlur blur pyrDown warpPerspective (default: all)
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
    if ! ocvhal_perf_function_spec "$fh_fn" >/dev/null; then
        test_result_finish FAIL "'$fh_fn' in --functions is not a function of this suite (choose from: $OCVHAL_DEFAULT_PERF_FUNCTIONS)"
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

ensure_reasonable_clock || log_warn "System clock is before 2020 and could not be seeded"
wait_for_time_sync 20 || log_info "System clock not synchronized; log times may differ from the lab, durations use the monotonic clock"
# The FastCV evidence probe runs at INFO; the timed runs use WARNING (the
# release default) so no INFO logging lands inside the timed loops.
ocvhal_force_info_log
START_EPOCH=$(get_monotonic_seconds)
log_info "Config: build_dir=$BUILD_DIR functions='$FUNCTIONS' samples=$SAMPLES timeout=${TIMEOUT_SECS}s deadline=${DEADLINE_SECS}s testdata=${OPENCV_TEST_DATA_PATH:-<none>} OPENCV_LOG_LEVEL=INFO for the evidence probe, WARNING for the timed runs"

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
    test_result_finish SKIP "OpenCV build information does not list the FastCV HAL (OpenCV built without WITH_FASTCV)"
fi
FCV_RUNTIME=$(ocvhal_find_fastcv_runtime) ||
    test_result_finish SKIP "Qualcomm FastCV runtime libfastcvopt.so.1 is not installed (ldconfig cache, LD_LIBRARY_PATH and library directories searched). The FastCV HAL built into OpenCV dlopens it; only the Config 2/overlay image installs it (qcom-fastcv-binaries), the base image drops it (BAD_RECOMMENDATIONS libfastcvopt1)"
log_info "FastCV runtime library: $FCV_RUNTIME"
test_result_record PASS "Build information lists the FastCV HAL"


CSV="$RESULTS_DIR/kpi.csv"
printf 'function,binary,case,params,median_ms\n' >"$CSV"
fh_done=0
fh_unrun=""
fh_reached=""
for fh_fn in $FUNCTIONS; do
    fh_spec=$(ocvhal_perf_function_spec "$fh_fn")
    fh_name=${fh_spec%% *}
    fh_filter=${fh_spec#* }
    case "$fh_name" in
        opencv_perf_core) fh_bin="$CORE_BIN" ;;
        *) fh_bin="$IMG_BIN" ;;
    esac
    if [ -z "$fh_bin" ]; then
        test_result_record SKIP "$fh_fn: $fh_name is not installed"
        continue
    fi
    # 1. Keep the perf cases whose parameters pass the FastCV hook's checks.
    fh_raw="$RESULTS_DIR/$fh_fn.list"
    fh_cands="$RESULTS_DIR/$fh_fn.cands"
    run_with_managed_timeout 60 "$LOG_DIR" "$TESTNAME" \
        "$fh_bin" --gtest_color=no --gtest_list_tests "--gtest_filter=$fh_filter" >"$fh_raw" 2>&1
    fh_rc=$?
    ocvhal_perf_list_cases "$fh_raw" >"$fh_cands"
    fh_total=0
    fh_elig=""
    fh_eligible=0
    while IFS="$(printf '\t')" read -r fh_case fh_par; do
        fh_total=$((fh_total + 1))
        if ocvhal_perf_case_eligible "$fh_fn" "$fh_case" "$fh_par"; then
            fh_eligible=$((fh_eligible + 1))
            fh_elig="${fh_elig:+$fh_elig:}$fh_case"
        fi
    done <"$fh_cands"
    if [ "$fh_rc" -ne 0 ] || [ "$fh_total" -eq 0 ]; then
        log_file_with_label "OPENCV-$fh_fn-LIST" "$fh_raw" 20
        test_result_record FAIL "$fh_fn: $fh_name --gtest_list_tests with filter $fh_filter listed no perf case (rc=$fh_rc), the filter does not fit this OpenCV build"
        continue
    fi
    log_info "[$fh_fn] $fh_eligible of $fh_total perf cases pass the FastCV hook's checks (filter $fh_filter)"
    if [ "$fh_eligible" -eq 0 ]; then
        sed -n '1,10p' "$fh_cands"
        test_result_record FAIL "$fh_fn: none of the $fh_total perf cases pass the FastCV hook's checks, no FastCV timing possible"
        continue
    fi
    # 2. Short probe at OPENCV_LOG_LEVEL=INFO for the FastCV evidence.
    fh_probe="$RESULTS_DIR/$fh_fn.probe.log"
    fh_to=$(ocvhal_budget_timeout "$START_EPOCH" "$DEADLINE_SECS" "$TIMEOUT_SECS")
    if [ "$fh_to" -eq 0 ]; then
        fh_unrun="$fh_unrun $fh_fn"
        log_info "[$fh_fn] not measured: the ${DEADLINE_SECS}s run budget is used up"
        continue
    fi
    log_info "[$fh_fn] evidence probe: $fh_bin --gtest_filter=<$fh_eligible eligible cases> --perf_impl=plain samples=1 timeout=${fh_to}s"
    run_with_managed_timeout "$fh_to" "$LOG_DIR" "$TESTNAME" \
        "$fh_bin" --gtest_color=no "--gtest_filter=$fh_elig" --perf_impl=plain \
        --perf_min_samples=1 --perf_force_samples=1 >"$fh_probe" 2>&1
    fh_rc=$?
    if ocvhal_budget_cut "$fh_rc" "$fh_to" "$TIMEOUT_SECS"; then
        fh_unrun="$fh_unrun $fh_fn"
        log_info "[$fh_fn] probe stopped by the remaining run budget (${fh_to}s of ${DEADLINE_SECS}s, rc=$fh_rc), not a hang"
        continue
    fi
    ocvhal_fastcv_evidence "$fh_probe"
    case $? in
        0)
            fh_reached="$fh_reached $fh_fn"
            log_info "[$fh_fn] FastCV runtime started in the probe: $OCVHAL_FCV_LINE"
            ;;
        2)
            log_file_with_label "OPENCV-$fh_fn" "$fh_probe" 60
            test_result_record FAIL "$fh_fn: the FastCV runtime failed to start ($OCVHAL_FCV_LINE), the timings would not be FastCV timings"
            continue
            ;;
        *)
            ocvhal_log_failures "$fh_fn" "$fh_probe"
            log_file_with_label "OPENCV-$fh_fn" "$fh_probe" 40
            test_result_record FAIL "$fh_fn (rc=$fh_rc): no eligible perf case started the FastCV runtime (no 'FastCV Operation Mode Switched' line at OPENCV_LOG_LEVEL=INFO), the timings would be OpenCV-path timings"
            continue
            ;;
    esac
    # 3. Timed run over the eligible cases at the release log level.
    fh_log="$RESULTS_DIR/$fh_fn.log"
    fh_to=$(ocvhal_budget_timeout "$START_EPOCH" "$DEADLINE_SECS" "$TIMEOUT_SECS")
    if [ "$fh_to" -eq 0 ]; then
        fh_unrun="$fh_unrun $fh_fn"
        log_info "[$fh_fn] not measured: the ${DEADLINE_SECS}s run budget is used up"
        continue
    fi
    log_info "[$fh_fn] OPENCV_LOG_LEVEL=WARNING $fh_bin --gtest_filter=<$fh_eligible eligible cases> --perf_impl=plain samples=$SAMPLES timeout=${fh_to}s"
    # OpenCV perf runs a warm-up iteration per case before sampling.
    run_with_managed_timeout "$fh_to" "$LOG_DIR" "$TESTNAME" \
        env OPENCV_LOG_LEVEL=WARNING "$fh_bin" --gtest_color=no "--gtest_filter=$fh_elig" --perf_impl=plain \
        "--perf_min_samples=$SAMPLES" "--perf_force_samples=$SAMPLES" >"$fh_log" 2>&1
    fh_rc=$?
    if ocvhal_budget_cut "$fh_rc" "$fh_to" "$TIMEOUT_SECS"; then
        fh_unrun="$fh_unrun $fh_fn"
        log_info "[$fh_fn] stopped by the remaining run budget (${fh_to}s of ${DEADLINE_SECS}s, rc=$fh_rc), not a hang"
        continue
    fi
    ocvhal_gtest_verdict "$fh_log" 1
    if ! ocvhal_rc_ok "$fh_rc" || [ "$OCVHAL_VERDICT" = FAIL ]; then
        ocvhal_log_failures "$fh_fn" "$fh_log"
        ocvhal_log_hung "$fh_fn" "$fh_log" "$fh_rc"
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
    printf '%-16s %12s  %s\n' function median_ms case
    fh_over=0
    fh_n=0
    while IFS="$(printf '\t')" read -r fh_case fh_med; do
        fh_n=$((fh_n + 1))
        printf '%-16s %12s  %s\n' "$fh_fn" "$fh_med" "$fh_case"
        fh_cname=${fh_case%%, where *}
        fh_cpar=""
        case "$fh_case" in
            *"GetParam() = "*) fh_cpar=${fh_case#*GetParam() = } ;;
        esac
        printf '%s,%s,"%s","%s",%s\n' "$fh_fn" "$fh_name" "$fh_cname" "$fh_cpar" "$fh_med" >>"$CSV"
        if [ -n "$MAX_MEDIAN_MS" ] && awk -v m="$fh_med" -v g="$MAX_MEDIAN_MS" 'BEGIN{exit !(m > g)}'; then
            fh_over=$((fh_over + 1))
            log_info "GOAL MISS $fh_fn: case '$fh_case' median ${fh_med} ms > ${MAX_MEDIAN_MS} ms"
        fi
    done <"$fh_cases"
    fh_done=$((fh_done + 1))
    fh_stats=$(cut -f2 "$fh_cases" | ocvhal_stats)
    # shellcheck disable=SC2086
    set -- $fh_stats
    if [ "$fh_n" -ne "$fh_eligible" ]; then
        test_result_record FAIL "$fh_fn: $fh_n PERFSTAT medians for $fh_eligible selected FastCV-eligible cases, measurement incomplete"
    elif [ "$fh_over" -gt 0 ]; then
        test_result_record FAIL "$fh_fn: $fh_over of $fh_n FastCV-eligible cases exceed goal ${MAX_MEDIAN_MS} ms per case (median of cases $2 ms, min $3, max $4)"
    else
        test_result_record PASS "$fh_fn: $fh_n FastCV-eligible cases (of $fh_total listed) measured, median of case medians $2 ms min $3 max $4 (goal ${MAX_MEDIAN_MS:-none} ms per case); FastCV runtime started in the probe"
    fi
done
log_info "KPI table: $CSV (one row per FastCV-eligible perf case, workload: OpenCV perf_core/perf_imgproc, samples=$SAMPLES, goal=${MAX_MEDIAN_MS:-none} per case)"
fh_elapsed=$(( $(get_monotonic_seconds) - START_EPOCH ))
log_info "FastCV runtime started in the probe of:${fh_reached:- none}; elapsed ${fh_elapsed}s"
if [ -n "$fh_unrun" ]; then
    test_result_record FAIL "Incomplete KPI: the ${DEADLINE_SECS}s run budget was used up (${fh_elapsed}s elapsed; a run stops with 5s or less left), functions not measured or cut:$fh_unrun (raise --deadline, lower --samples or select fewer --functions)"
fi
if [ "$fh_done" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish FAIL "No KPI measured: no selected function produced perf samples"
fi
test_result_finish
