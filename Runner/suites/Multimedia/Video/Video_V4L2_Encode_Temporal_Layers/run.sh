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

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video_layers.sh"

TESTNAME="Video_V4L2_Encode_Temporal_Layers"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

APP=""
APP_DIR=""
CODECS="avc hevc"
SIZES="1280x720"
FRAMES="48"
VL_TIMEOUT="300"
FPS="30"
LAYERS="2 3 4"
REFRESH_PERIOD="10"
VL_BG_PIDS=""

usage() {
    cat <<EOF
Usage: $0 [options]
Encode AVC and HEVC hierarchical-P streams and verify temporal ids and the base layer.
  --app <value>  iris_v4l2_test binary, otherwise the installed one
  --app-dir <value>  Directory with a staged iris_v4l2_test, used when none is installed
  --codecs <value>  Blank-separated codecs, avc and/or hevc
  --sizes <value>  Blank-separated WIDTHxHEIGHT list, for example "1280x720 1920x1080 3840x2160 4096x2160"
  --frames <value>  Frames per stream, a multiple of 16
  --timeout <value>  Per iris_v4l2_test run deadline in seconds
  --fps <value>  Encoder frame rate and operating rate
  --layers <value>  Blank-separated layer counts 2..4 for the cycle cases
  --refresh-period <value>  Random intra refresh period of the refresh case
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$2" in
            --*)
                test_result_finish FAIL "Missing value for $1 before option=$2"
                ;;
        esac
        case "$1" in
            --app) APP="$2" ;;
            --app-dir) APP_DIR="$2" ;;
            --codecs) CODECS="$2" ;;
            --sizes) SIZES="$2" ;;
            --frames) FRAMES="$2" ;;
            --timeout) VL_TIMEOUT="$2" ;;
            --fps) FPS="$2" ;;
            --layers) LAYERS="$2" ;;
            --refresh-period) REFRESH_PERIOD="$2" ;;
            *) test_result_finish FAIL "Unknown option=$1" ;;
        esac
        shift 2
    done
}

cleanup() {
    cl_status=0
    for cl_pid in $VL_BG_PIDS; do
        kill "$cl_pid" 2>/dev/null || true
        wait "$cl_pid" 2>/dev/null || true
    done
    VL_BG_PIDS=""
    return "$cl_status"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Video_V4L2_Encode_Temporal_Layers interrupted"' HUP INT TERM

parse_args "$@"
pkg_apply_runtime_dependency_policy
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat awk grep sed tr sort wc mkdir date; then
    test_result_finish SKIP "Required shell tools remain unavailable after permitted dependency recovery"
fi
if ! vl_valid_list "$CODECS" 'avc|hevc'; then
    test_result_finish FAIL "--codecs must be a list of avc and hevc, got=$CODECS"
fi
if ! vl_valid_list "$SIZES" '[1-9][0-9]{2,4}x[1-9][0-9]{2,4}'; then
    test_result_finish FAIL "--sizes must be WIDTHxHEIGHT words, got=$SIZES"
fi
for size in $SIZES; do
    if [ $((${size%x*} % 16)) -ne 0 ] || [ $((${size#*x} % 16)) -ne 0 ]; then
        test_result_finish FAIL "--sizes entry $size must have both dimensions a multiple of 16"
    fi
done
if ! vl_is_uint "$FRAMES" 960 || [ $((FRAMES % 16)) -ne 0 ]; then
    test_result_finish FAIL "--frames must be a multiple of 16 up to 960, got=$FRAMES"
fi
if ! vl_is_uint "$VL_TIMEOUT" 3600; then
    test_result_finish FAIL "--timeout must be 1..3600 seconds, got=$VL_TIMEOUT"
fi
if ! vl_is_uint "$FPS" 240; then
    test_result_finish FAIL "--fps must be 1..240, got=$FPS"
fi
if ! vl_valid_list "$LAYERS" '[2-4]'; then
    test_result_finish FAIL "--layers must be a list of counts 2..4, got=$LAYERS"
fi
if ! vl_is_uint "$REFRESH_PERIOD" 1000; then
    test_result_finish FAIL "--refresh-period must be 1..1000, got=$REFRESH_PERIOD"
fi
VL_OUT=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create results under CWD=$PWD"
export VL_OUT VL_TIMEOUT
VL_FPS=${FPS:-30}
export VL_FPS
vl_prepare "$APP" "$APP_DIR"
mark=$(kernel_log_mark) || test_result_finish SKIP "Kernel log is unreadable, codec faults cannot be judged"
log_info "Test=$TESTNAME kernel=$(uname -r) arch=$(uname -m) nproc=$(nproc 2>/dev/null || echo ?) artifacts=$VL_OUT"

# fcase <tag> <label> <codec> <width> <height> <plan> <refresh> [flat]
fcase() {
    fc_mark=$(kernel_log_mark) || fc_mark=$mark
    fc_rc=0
    vl_case "$1" "$3" "$4" "$5" "$6" "$7" "${8:-}" || fc_rc=$?
    vl_report_case "$1" "$fc_rc" "$2"
    fc_k=0
    vl_kernel_faults "$fc_mark" "$1" || fc_k=$?
    case "$fc_k" in
        1) test_result_record FAIL "$2: codec kernel fault logged during the case, see KERNEL-FAULT block" ;;
        2) test_result_record FAIL "$2: kernel log unreadable, a clean window cannot be claimed" ;;
    esac
}

half=$((FRAMES / 2))
third=$((FRAMES / 3))
for codec in $CODECS; do
    if ! vl_find_node "$codec"; then
        test_result_record SKIP "$codec: $VL_NODE_MSG"
        continue
    fi
    log_info "codec=$codec node=$VL_NODE layer control range=$VL_LMIN..$VL_LMAX (enhancement layers) max size=${VL_MAXW:-unknown}x${VL_MAXH:-unknown}"
    for size in $SIZES; do
        w=${size%x*}
        h=${size#*x}
        base="$codec-$size"
        for n in $LAYERS; do
            fcase "$base-L$n" "$codec $size HierP L$n cycle and base layer" "$codec" "$w" "$h" "$n:$FRAMES" 0
        done
        fcase "$base-flat" "$codec $size no hierarchy, every frame TId 0" "$codec" "$w" "$h" "1:$FRAMES" 0 flat
        fcase "$base-refresh" "$codec $size HierP L3 with random intra refresh" "$codec" "$w" "$h" "3:$FRAMES" "$REFRESH_PERIOD"
        fcase "$base-dyn-down" "$codec $size layer count 3 to 2 mid-stream" "$codec" "$w" "$h" "3:$half,2:$half" 0
        # Up again only to the count the session started with: msm_vidc takes the
        # static count as the maximum (msm_vidc_adjust_static_layer_count_and_type)
        # and clamps a larger dynamic value to it.
        fcase "$base-dyn-up" "$codec $size layer count 4 to 2 and back to 4 mid-stream" "$codec" "$w" "$h" "4:$third,2:$third,4:$((FRAMES - 2 * third))" 0
    done
done
test_result_finish
