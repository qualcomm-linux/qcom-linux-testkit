#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# OpenCV FastCV HAL stability: repeat the HAL gtests for ITERATIONS passes with
# identical PASS sets and check leftover processes, MemAvailable and SUnreclaim.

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
FUNCTIONS="${FUNCTIONS:-arithm convertTo resize warpAffine GaussianBlur Sobel threshold remap}"
HAL_INFO_FILE="${HAL_INFO_FILE:-}"
DEADLINE_SECS="${DEADLINE_SECS:-720}"
START_EPOCH=$(date +%s)
MEM_DROP_KB="${MEM_DROP_KB:-65536}"

print_usage() {
    cat <<EOF
Usage: $0 [options]
  --build-dir <path>   Directory with OpenCV binaries (default: . then PATH)
  --testdata <path>    OPENCV_TEST_DATA_PATH (default: auto-detect)
  --timeout <sec>      Bound per gtest run (default: 300)
  --iterations <N>     Full passes over the functions (default: 5)
  --functions "<list>" HAL functions (default: all eight)
  --mem-drop-kb <kB>   Allowed MemAvailable and SUnreclaim change after the
                       processes exited (default: 65536)
  --hal-info-file <f>  Use this build-information text
  --deadline <sec>      Total time budget of this run (default: 720)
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

log_info "Config: build_dir=$BUILD_DIR functions='$FUNCTIONS' iterations=$ITERATIONS timeout=${TIMEOUT_SECS}s testdata=${OPENCV_TEST_DATA_PATH:-<none>}"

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
    test_result_finish SKIP "OpenCV build information does not list the FastCV HAL (base image or HAL not built)"
fi
test_result_record PASS "Build information lists the FastCV HAL"


count_procs() {
    cp_n=0
    for cp_comm in /proc/[0-9]*/comm; do
        [ -r "$cp_comm" ] || continue
        case "$(cat "$cp_comm" 2>/dev/null)" in
            opencv_test_*) cp_n=$((cp_n + 1)) ;;
        esac
    done
    printf '%s\n' "$cp_n"
}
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

fh_mem0=$(ocvhal_meminfo_kb MemAvailable)
fh_slab0=$(ocvhal_meminfo_kb SUnreclaim)
fh_proc0=$(count_procs)
log_info "Baseline: MemAvailable=${fh_mem0}kB SUnreclaim=${fh_slab0}kB opencv_test processes=$fh_proc0"
fh_it=1
fh_done_it=0
fh_cut=0
fh_ran=0
fh_first_pass=""
printf 'iter function tests verdict\n'
while [ "$fh_it" -le "$ITERATIONS" ]; do
    fh_set=""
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
        run_with_managed_timeout "$fh_to" "$LOG_DIR" "$TESTNAME" \
            "$fh_bin" --gtest_color=no "--gtest_filter=$fh_filter" >"$fh_log" 2>&1
        fh_rc=$?
        ocvhal_gtest_verdict "$fh_log" 1
        if ! ocvhal_rc_ok "$fh_rc" && [ "$OCVHAL_VERDICT" != FAIL ]; then
            OCVHAL_VERDICT=FAIL
            OCVHAL_REASON="exit status $fh_rc despite summary"
        fi
        printf '%s %s %s %s\n' "$fh_it" "$fh_fn" "$OCVHAL_TESTS" "$OCVHAL_VERDICT"
        if [ "$OCVHAL_VERDICT" = FAIL ]; then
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
    if [ -z "$fh_first_pass" ]; then
        fh_first_pass="$fh_set"
    elif [ "$fh_set" != "$fh_first_pass" ]; then
        test_result_finish FAIL "iteration $fh_it PASS set '$fh_set' differs from iteration 1 '$fh_first_pass'"
    fi
    fh_it=$((fh_it + 1))
done
if [ "$fh_done_it" -lt "$ITERATIONS" ]; then
    log_info "Completed $fh_done_it of $ITERATIONS iterations within the ${DEADLINE_SECS}s budget"
fi
if [ "$fh_done_it" -lt "$ITERATIONS" ] && [ "$fh_done_it" -lt 2 ]; then
    test_result_finish_skip_unless_failed "Only $fh_done_it of $ITERATIONS iterations completed within the ${DEADLINE_SECS}s budget, no repeated iteration was compared (slow board; raise --deadline or lower --iterations)"
fi
if [ "$fh_ran" -eq 0 ]; then
    test_result_finish SKIP "No selected gtest executed in any iteration (filters matched no tests)"
fi
sleep 2
fh_mem1=$(ocvhal_meminfo_kb MemAvailable)
fh_slab1=$(ocvhal_meminfo_kb SUnreclaim)
fh_proc1=$(count_procs)
fh_mdrop=$((fh_mem0 - fh_mem1))
fh_sgrow=$((fh_slab1 - fh_slab0))
log_info "After: MemAvailable=${fh_mem1}kB (drop ${fh_mdrop}kB) SUnreclaim=${fh_slab1}kB (growth ${fh_sgrow}kB) opencv_test processes=$fh_proc1 bound=${MEM_DROP_KB}kB runs=$fh_ran"
if [ "$fh_proc1" -gt "$fh_proc0" ]; then
    test_result_record FAIL "opencv_test processes left behind: $fh_proc0 before, $fh_proc1 after"
fi
if [ "$fh_mdrop" -gt "$MEM_DROP_KB" ]; then
    test_result_record FAIL "MemAvailable dropped ${fh_mdrop}kB after all test processes exited (bound ${MEM_DROP_KB}kB)"
fi
if [ "$fh_sgrow" -gt "$MEM_DROP_KB" ]; then
    test_result_record FAIL "SUnreclaim grew ${fh_sgrow}kB (bound ${MEM_DROP_KB}kB)"
fi
if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_record PASS "$fh_done_it of $ITERATIONS iterations x functions all passed with identical PASS sets, resources stable"
fi
test_result_finish
