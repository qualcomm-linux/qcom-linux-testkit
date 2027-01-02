#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# OpenCV FastCV HAL stability: repeat the HAL gtests for ITERATIONS passes with
# identical PASS sets and check leftover processes, kernel-held memory and SUnreclaim.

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

TESTNAME="OpenCV_FastCV_HAL_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

BUILD_DIR="${BUILD_DIR:-.}"
TESTDATA_PATH="${TESTDATA_PATH:-}"
TIMEOUT_SECS="${TIMEOUT_SECS:-600}"
ITERATIONS="${ITERATIONS:-5}"
FUNCTIONS="${FUNCTIONS:-$OCVHAL_DEFAULT_FUNCTIONS}"
HAL_INFO_FILE="${HAL_INFO_FILE:-}"
DEADLINE_SECS="${DEADLINE_SECS:-1000}"
MEM_DROP_KB="${MEM_DROP_KB:-65536}"

print_usage() {
    cat <<EOF
Usage: $0 [options]
  --build-dir <path>   Directory with OpenCV binaries (default: . then PATH)
  --testdata <path>    OPENCV_TEST_DATA_PATH (default: auto-detect)
  --timeout <sec>      Bound per gtest run (default: 600)
  --iterations <N>     Full passes over the functions (default: 5)
  --functions "<list>" Functions whose accuracy gtests reach the FastCV HAL:
                       meanStdDev GaussianBlur Sobel pyrDown (default: all)
  --mem-drop-kb <kB>   Allowed growth of kernel-held memory and SUnreclaim
                       after the processes exited (default: 65536)
  --hal-info-file <f>  Use this build-information text
  --deadline <sec>      Total time budget of this run (default: 1000)
  -h|--help            Show this help
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --build-dir|--testdata|--timeout|--iterations|--functions|--hal-info-file|--deadline|--mem-drop-kb)
            [ "$#" -ge 2 ] || test_result_finish FAIL "Missing value for $1"
            case "$1" in
                --build-dir) BUILD_DIR="$2" ;;
                --testdata) TESTDATA_PATH="$2" ;;
                --timeout) TIMEOUT_SECS="$2" ;;
                --iterations) ITERATIONS="$2" ;;
                --functions) FUNCTIONS="$2" ;;
                --hal-info-file) HAL_INFO_FILE="$2" ;;
                --deadline) DEADLINE_SECS="$2" ;;
                --mem-drop-kb) MEM_DROP_KB="$2" ;;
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

for fh_num in "$TIMEOUT_SECS" "$ITERATIONS" "$MEM_DROP_KB"; do
    if ! is_unsigned_number "$fh_num"; then
        test_result_finish FAIL "TIMEOUT_SECS, ITERATIONS and MEM_DROP_KB must be unsigned integers, received '$fh_num'"
    fi
done
if [ "$TIMEOUT_SECS" -eq 0 ] || [ "$ITERATIONS" -eq 0 ]; then
    test_result_finish FAIL "TIMEOUT_SECS and ITERATIONS must be positive"
fi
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
log_info "Config: build_dir=$BUILD_DIR functions='$FUNCTIONS' iterations=$ITERATIONS timeout=${TIMEOUT_SECS}s deadline=${DEADLINE_SECS}s testdata=${OPENCV_TEST_DATA_PATH:-<none>} OPENCV_LOG_LEVEL=$OPENCV_LOG_LEVEL"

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


fh_active=0
for fh_fn in $FUNCTIONS; do
    fh_spec=$(ocvhal_function_spec "$fh_fn")
    case "${fh_spec%% *}" in
        opencv_test_core) [ -z "$CORE_BIN" ] || fh_active=$((fh_active + 1)) ;;
        *) [ -z "$IMG_BIN" ] || fh_active=$((fh_active + 1)) ;;
    esac
done
if [ "$fh_active" -eq 0 ]; then
    test_result_finish SKIP "No selected function has its test binary installed"
fi

fh_snap0=$(system_resource_snapshot)
fh_mem0=$(system_resource_field "$fh_snap0" mem_available_kb)
fh_proc0=$(count_processes_by_comm_prefix opencv_test_)
log_info "Baseline: $fh_snap0 opencv_test processes=$fh_proc0"
fh_it=1
fh_done_it=0
fh_cut=0
fh_ran=0
fh_first_pass=""
fh_reached=""
fh_it_secs=""
printf 'iter function tests verdict\n'
while [ "$fh_it" -le "$ITERATIONS" ]; do
    fh_set=""
    fh_it_start=$(get_monotonic_seconds)
    for fh_fn in $FUNCTIONS; do
        fh_spec=$(ocvhal_function_spec "$fh_fn")
        fh_name=${fh_spec%% *}
        fh_filter=${fh_spec#* }
        case "$fh_name" in
            opencv_test_core) fh_bin="$CORE_BIN" ;;
            *) fh_bin="$IMG_BIN" ;;
        esac
        [ -n "$fh_bin" ] || continue
        fh_log="$RESULTS_DIR/iter${fh_it}_$fh_fn.log"
        fh_to=$(ocvhal_budget_timeout "$START_EPOCH" "$DEADLINE_SECS" "$TIMEOUT_SECS")
        if [ "$fh_to" -eq 0 ]; then
            fh_cut=1
            break
        fi
        log_info "[iter $fh_it $fh_fn] $fh_bin --gtest_color=no --gtest_filter=$fh_filter timeout=${fh_to}s"
        run_with_managed_timeout "$fh_to" "$LOG_DIR" "$TESTNAME" \
            "$fh_bin" --gtest_color=no "--gtest_filter=$fh_filter" >"$fh_log" 2>&1
        fh_rc=$?
        if ocvhal_budget_cut "$fh_rc" "$fh_to" "$TIMEOUT_SECS"; then
            log_info "[$fh_fn] stopped by the remaining run budget (${fh_to}s of ${DEADLINE_SECS}s, rc=$fh_rc), not a hang; partial iteration discarded"
            fh_cut=1
            break
        fi
        ocvhal_fastcv_evidence "$fh_log"
        fh_ev=$?
        case $fh_ev in
            0)
                if [ "$fh_it" -eq 1 ]; then
                    fh_reached="$fh_reached $fh_fn"
                    log_info "[$fh_fn] FastCV runtime started in this process: $OCVHAL_FCV_LINE"
                fi
                ;;
            2)
                log_file_with_label "OPENCV-$fh_fn" "$fh_log" 60
                test_result_finish FAIL "iteration $fh_it $fh_fn: the FastCV runtime failed to start ($OCVHAL_FCV_LINE)"
                ;;
        esac
        ocvhal_gtest_verdict "$fh_log" 1
        if ! ocvhal_rc_ok "$fh_rc" && [ "$OCVHAL_VERDICT" != FAIL ]; then
            OCVHAL_VERDICT=FAIL
            OCVHAL_REASON="exit status $fh_rc despite summary"
        fi
        # Each filter holds a test whose calls pass the hook's checks, so every
        # passing process must start the FastCV runtime, in every iteration.
        if [ "$OCVHAL_VERDICT" = PASS ] && [ "$fh_ev" -ne 0 ]; then
            OCVHAL_VERDICT=FAIL
            OCVHAL_REASON="$OCVHAL_REASON, but no call started the FastCV runtime (no 'FastCV Operation Mode Switched' line at OPENCV_LOG_LEVEL=INFO) although the filter holds tests the FastCV hook accepts"
        fi
        printf '%s %s %s %s\n' "$fh_it" "$fh_fn" "$OCVHAL_TESTS" "$OCVHAL_VERDICT"
        if [ "$OCVHAL_VERDICT" = FAIL ]; then
            ocvhal_log_hung "$fh_fn" "$fh_log" "$fh_rc"
            log_file_with_label "OPENCV-$fh_fn" "$fh_log" 60
            test_result_finish FAIL "iteration $fh_it $fh_fn ($fh_name, filter $fh_filter, rc=$fh_rc): $OCVHAL_REASON"
        fi
        [ "$OCVHAL_VERDICT" = PASS ] || continue
        fh_ran=$((fh_ran + 1))
        fh_set="$fh_set $fh_fn=$OCVHAL_TESTS"
    done
    if [ "$fh_cut" -eq 1 ]; then
        log_info "Time budget of ${DEADLINE_SECS}s used up inside iteration $fh_it; that partial iteration is discarded"
        break
    fi
    fh_done_it=$((fh_done_it + 1))
    fh_it_secs="$fh_it_secs $(( $(get_monotonic_seconds) - fh_it_start ))"
    if [ -z "$fh_first_pass" ]; then
        fh_first_pass="$fh_set"
    elif [ "$fh_set" != "$fh_first_pass" ]; then
        test_result_finish FAIL "iteration $fh_it PASS set '$fh_set' differs from iteration 1 '$fh_first_pass'"
    fi
    fh_it=$((fh_it + 1))
done
fh_elapsed=$(( $(get_monotonic_seconds) - START_EPOCH ))
log_info "Iterations completed: $fh_done_it of $ITERATIONS in ${fh_elapsed}s, seconds per iteration:${fh_it_secs:- none}"
log_info "FastCV runtime started in iteration 1 by:${fh_reached:- none}"
if [ "$fh_done_it" -lt "$ITERATIONS" ]; then
    test_result_record FAIL "Incomplete stability run: $fh_done_it of $ITERATIONS requested iterations completed before the ${DEADLINE_SECS}s run budget was used up (${fh_elapsed}s elapsed; a run stops with 5s or less left) (seconds per iteration:${fh_it_secs:- none}); raise --deadline or lower --iterations"
fi
if [ "$fh_ran" -eq 0 ]; then
    test_result_finish FAIL "No selected gtest passed in any iteration (filters matched no tests or every function was skipped)"
fi
sleep 2
fh_snap1=$(system_resource_snapshot)
fh_mem1=$(system_resource_field "$fh_snap1" mem_available_kb)
fh_proc1=$(count_processes_by_comm_prefix opencv_test_)
fh_mdrop=$((fh_mem0 - fh_mem1))
log_info "After: $fh_snap1 opencv_test processes=$fh_proc1 runs=$fh_ran"
log_info "MemAvailable ${fh_mem0}kB -> ${fh_mem1}kB (change ${fh_mdrop}kB) is logged only: it also moves with page cache and unrelated services"
if [ "$fh_proc1" -gt "$fh_proc0" ]; then
    test_result_record FAIL "opencv_test processes left behind: $fh_proc0 before, $fh_proc1 after"
fi
# Kernel-held memory (kernel_kb) and unreclaimable slab are judged; both exclude
# page cache, anonymous memory and reclaimable memory, so a leak in the kernel
# or a driver shows up and a busy userspace does not.
if fh_growth=$(system_resource_growth "$fh_snap0" "$fh_snap1" - - - "$MEM_DROP_KB" "$MEM_DROP_KB"); then
    :
else
    printf '%s\n' "$fh_growth"
    test_result_record FAIL "kernel memory grew after all test processes exited (bound ${MEM_DROP_KB}kB): $fh_growth"
fi
if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_record PASS "$fh_done_it of $ITERATIONS iterations x functions all passed with identical PASS sets, resources stable (seconds per iteration:$fh_it_secs)"
fi
test_result_finish
