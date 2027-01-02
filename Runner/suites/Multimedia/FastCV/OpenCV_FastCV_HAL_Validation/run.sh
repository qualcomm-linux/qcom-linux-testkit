#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# OpenCV FastCV HAL functional validation: build information must list the
# FastCV HAL and the FastCV runtime must be installed, then the accuracy
# gtests of the FastCV-routed functions run, each in its own process, and each
# passing process must show that the FastCV runtime started.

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

TESTNAME="OpenCV_FastCV_HAL_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

BUILD_DIR="${BUILD_DIR:-.}"
TESTDATA_PATH="${TESTDATA_PATH:-}"
TIMEOUT_SECS="${TIMEOUT_SECS:-600}"
REPEAT="${REPEAT:-1}"
FUNCTIONS="${FUNCTIONS:-$OCVHAL_DEFAULT_FUNCTIONS}"
HAL_INFO_FILE="${HAL_INFO_FILE:-}"
DEADLINE_SECS="${DEADLINE_SECS:-720}"

print_usage() {
    cat <<EOF
Usage: $0 [options]
  --build-dir <path>   Directory with OpenCV binaries (default: . then PATH)
  --testdata <path>    OPENCV_TEST_DATA_PATH (default: auto-detect)
  --timeout <sec>      Bound per gtest run (default: 600)
  --repeat <N>         gtest repeat count, all iterations must match (default: 1)
  --functions "<list>" Functions whose accuracy gtests reach the FastCV HAL:
                       meanStdDev GaussianBlur Sobel pyrDown (default: all)
  --hal-info-file <f>  Use this build-information text instead of opencv_version -v
  --deadline <sec>      Total time budget of this run (default: 720)
  -h|--help            Show this help
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --build-dir|--testdata|--timeout|--repeat|--functions|--hal-info-file|--deadline)
            [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
            case "$1" in
                --build-dir) BUILD_DIR="$2" ;;
                --testdata) TESTDATA_PATH="$2" ;;
                --timeout) TIMEOUT_SECS="$2" ;;
                --repeat) REPEAT="$2" ;;
                --functions) FUNCTIONS="$2" ;;
                --hal-info-file) HAL_INFO_FILE="$2" ;;
                --deadline) DEADLINE_SECS="$2" ;;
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

for fh_num in "$TIMEOUT_SECS" "$REPEAT"; do
    if ! is_unsigned_number "$fh_num" || [ "$fh_num" -eq 0 ]; then
        test_result_finish FAIL "TIMEOUT_SECS and REPEAT must be positive integers, received '$fh_num'"
    fi
done
if [ -n "$HAL_INFO_FILE" ] && [ ! -r "$HAL_INFO_FILE" ]; then
    test_result_finish FAIL "--hal-info-file $HAL_INFO_FILE is not readable"
fi
if ! is_unsigned_number "$DEADLINE_SECS" || [ "$DEADLINE_SECS" -eq 0 ]; then
    test_result_finish FAIL "DEADLINE_SECS must be a positive integer, received '$DEADLINE_SECS'"
fi
for fh_fn in $FUNCTIONS; do
    if ! ocvhal_function_spec "$fh_fn" >/dev/null; then
        test_result_finish FAIL "'$fh_fn' in --functions is not an accuracy function of this suite (choose from: $OCVHAL_DEFAULT_FUNCTIONS)"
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
ocvhal_force_info_log
START_EPOCH=$(get_monotonic_seconds)
log_info "Config: build_dir=$BUILD_DIR functions='$FUNCTIONS' repeat=$REPEAT timeout=${TIMEOUT_SECS}s deadline=${DEADLINE_SECS}s testdata=${OPENCV_TEST_DATA_PATH:-<none>} OPENCV_LOG_LEVEL=$OPENCV_LOG_LEVEL"

CORE_BIN=$(ocvhal_find_bin opencv_test_core "$BUILD_DIR") || CORE_BIN=""
IMG_BIN=$(ocvhal_find_bin opencv_test_imgproc "$BUILD_DIR") || IMG_BIN=""
if [ -z "$CORE_BIN" ] && [ -z "$IMG_BIN" ]; then
    test_result_finish SKIP "opencv_test_core and opencv_test_imgproc are not installed (searched $BUILD_DIR and PATH)"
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

fh_fns=0
fh_unrun=""
fh_reached=""
fh_missed=""
for fh_fn in $FUNCTIONS; do
    fh_fns=$((fh_fns + 1))
    fh_spec=$(ocvhal_function_spec "$fh_fn")
    fh_name=${fh_spec%% *}
    fh_filter=${fh_spec#* }
    case "$fh_name" in
        opencv_test_core) fh_bin="$CORE_BIN" ;;
        *) fh_bin="$IMG_BIN" ;;
    esac
    if [ -z "$fh_bin" ]; then
        test_result_record SKIP "$fh_fn: $fh_name is not installed"
        continue
    fi
    fh_log="$RESULTS_DIR/$fh_fn.log"
    fh_to=$(ocvhal_budget_timeout "$START_EPOCH" "$DEADLINE_SECS" "$TIMEOUT_SECS")
    if [ "$fh_to" -eq 0 ]; then
        fh_unrun="$fh_unrun $fh_fn"
        log_info "[$fh_fn] not run: the ${DEADLINE_SECS}s run budget is used up"
        continue
    fi
    log_info "[$fh_fn] $fh_bin --gtest_filter=$fh_filter --gtest_repeat=$REPEAT timeout=${fh_to}s"
    run_with_managed_timeout "$fh_to" "$LOG_DIR" "$TESTNAME" \
        "$fh_bin" --gtest_color=no "--gtest_filter=$fh_filter" "--gtest_repeat=$REPEAT" >"$fh_log" 2>&1
    fh_rc=$?
    if ocvhal_budget_cut "$fh_rc" "$fh_to" "$TIMEOUT_SECS"; then
        fh_unrun="$fh_unrun $fh_fn"
        log_info "[$fh_fn] stopped by the remaining run budget (${fh_to}s of ${DEADLINE_SECS}s, rc=$fh_rc), not a hang"
        continue
    fi
    fh_fcv="FastCV runtime started"
    ocvhal_fastcv_evidence "$fh_log"
    fh_ev=$?
    case $fh_ev in
        0)
            fh_reached="$fh_reached $fh_fn"
            log_info "[$fh_fn] FastCV runtime started in this process: $OCVHAL_FCV_LINE"
            ;;
        2)
            log_file_with_label "OPENCV-$fh_fn" "$fh_log" 60
            test_result_record FAIL "$fh_fn: the FastCV runtime failed to start ($OCVHAL_FCV_LINE), so HAL calls cannot use it"
            continue
            ;;
        *)
            fh_fcv="FastCV runtime not started"
            fh_missed="$fh_missed $fh_fn"
            log_warn "[$fh_fn] no call started the FastCV runtime in this process (no 'FastCV Operation Mode Switched' line at OPENCV_LOG_LEVEL=INFO)"
            ;;
    esac
    ocvhal_gtest_verdict "$fh_log" "$REPEAT"
    if ! ocvhal_rc_ok "$fh_rc" && [ "$OCVHAL_VERDICT" != FAIL ]; then
        OCVHAL_VERDICT=FAIL
        OCVHAL_REASON="$fh_name exited with status $fh_rc (124/137/143 mean timeout) despite summary"
    fi
    # Each selected filter holds a test whose calls pass the hook's checks,
    # so a passing run without the FastCV line never exercised FastCV.
    if [ "$OCVHAL_VERDICT" = PASS ] && [ "$fh_ev" -ne 0 ]; then
        OCVHAL_VERDICT=FAIL
        OCVHAL_REASON="$OCVHAL_REASON, but no call started the FastCV runtime although the filter holds tests the FastCV hook accepts"
    fi
    if [ "$OCVHAL_VERDICT" = FAIL ]; then
        ocvhal_log_hung "$fh_fn" "$fh_log" "$fh_rc"
        log_info "[$fh_fn] last lines of $fh_log:"
        log_file_with_label "OPENCV-$fh_fn" "$fh_log" 60
    fi
    test_result_record "$OCVHAL_VERDICT" "$fh_fn ($fh_name, filter $fh_filter, rc=$fh_rc): $OCVHAL_REASON; $fh_fcv"
done

if [ "$fh_fns" -eq 0 ]; then
    test_result_finish FAIL "No HAL functions selected (--functions is empty)"
fi
fh_elapsed=$(( $(get_monotonic_seconds) - START_EPOCH ))
printf 'Summary: functions=%s pass=%s fail=%s skip=%s elapsed=%ss\n' "$fh_fns" \
    "$TEST_RESULT_PASS_COUNT" "$TEST_RESULT_FAIL_COUNT" "$TEST_RESULT_SKIP_COUNT" "$fh_elapsed"
log_info "FastCV runtime started by:${fh_reached:- none}; not started by:${fh_missed:- none}"
if [ -n "$fh_unrun" ]; then
    test_result_record FAIL "Incomplete run: the ${DEADLINE_SECS}s run budget was used up (${fh_elapsed}s elapsed; a run stops with 5s or less left), functions not run or cut:$fh_unrun (raise --deadline or select fewer --functions)"
fi
# The HAL record above is a PASS; a run needs at least one function that passed.
if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ] && [ "$TEST_RESULT_PASS_COUNT" -le 1 ]; then
    test_result_finish FAIL "FastCV HAL listed but no selected gtest passed (filters matched no tests or every function was skipped)"
fi
test_result_finish
