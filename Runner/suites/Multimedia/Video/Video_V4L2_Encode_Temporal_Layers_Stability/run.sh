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

TESTNAME="Video_V4L2_Encode_Temporal_Layers_Stability"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

APP=""
APP_DIR=""
CODECS="avc hevc"
SIZES="1280x720"
FRAMES="48"
VL_TIMEOUT="300"
FPS="30"
ITERATIONS="6"
DURATION="0"
VL_BG_PIDS=""

usage() {
    cat <<EOF
Usage: $0 [options]
Repeat hierarchical-P encode, check and base layer decode with resource health checks.
  --app <value>  iris_v4l2_test binary, otherwise the installed one
  --app-dir <value>  Directory with a staged iris_v4l2_test, used when none is installed
  --codecs <value>  Blank-separated codecs, avc and/or hevc
  --sizes <value>  Blank-separated WIDTHxHEIGHT list, for example "1280x720 1920x1080 3840x2160 4096x2160"
  --frames <value>  Frames per stream, a multiple of 16
  --timeout <value>  Per iris_v4l2_test run deadline in seconds
  --fps <value>  Encoder frame rate and operating rate
  --iterations <value>  Iterations, each one a full encode, check and decode
  --duration <value>  Seconds of sustained operation, 0 uses --iterations only, otherwise it is the bound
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
            --iterations) ITERATIONS="$2" ;;
            --duration) DURATION="$2" ;;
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
trap 'test_result_finish FAIL "Video_V4L2_Encode_Temporal_Layers_Stability interrupted"' HUP INT TERM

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
if ! vl_is_uint "$ITERATIONS" 100000; then
    test_result_finish FAIL "--iterations must be 1..100000, got=$ITERATIONS"
fi
if [ "$DURATION" != 0 ] && ! vl_is_uint "$DURATION" 86400; then
    test_result_finish FAIL "--duration must be 0 or 1..86400 seconds, got=$DURATION"
fi
VL_OUT=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create results under CWD=$PWD"
export VL_OUT VL_TIMEOUT
VL_FPS=${FPS:-30}
export VL_FPS
vl_prepare "$APP" "$APP_DIR"
mark=$(kernel_log_mark) || test_result_finish SKIP "Kernel log is unreadable, codec faults cannot be judged"
log_info "Test=$TESTNAME kernel=$(uname -r) arch=$(uname -m) nproc=$(nproc 2>/dev/null || echo ?) artifacts=$VL_OUT"

# sample_resources: fds of this shell, running iris_v4l2_test processes,
# MemAvailable and Slab in kB.
sample_resources() {
    sr_fds=$(find "/proc/$$/fd" -type l 2>/dev/null | wc -l)
    sr_procs=$(awk 'FNR == 1 && $0 == "iris_v4l2_test" { n++ } END { print n + 0 }' /proc/[0-9]*/comm 2>/dev/null)
    sr_mem=$(meminfo_kb MemAvailable 2>/dev/null || echo 0)
    sr_slab=$(meminfo_kb Slab 2>/dev/null || echo 0)
    printf '%s %s %s %s\n' "$sr_fds" "$sr_procs" "${sr_mem:-0}" "${sr_slab:-0}"
}

half=$((FRAMES / 2))
size_first=${SIZES%% *}
w=${size_first%x*}
h=${size_first#*x}
usable=""
for codec in $CODECS; do
    if vl_find_node "$codec"; then
        usable="$usable $codec"
    else
        test_result_record SKIP "$codec: $VL_NODE_MSG"
    fi
done
CODECS=${usable# }
if [ -z "$CODECS" ]; then
    test_result_finish SKIP "No codec in the list exposes the hierarchical coding controls"
fi
ncodec=$(printf '%s\n' "$CODECS" | awk '{ print NF }')
base_res=$(sample_resources)
log_info "baseline resources fds/procs/MemAvailable kB/Slab kB: $base_res size=${w}x${h} codecs=$CODECS iterations=$ITERATIONS duration=$DURATION"
base_fds=${base_res%% *}
start=$(get_monotonic_seconds)
iter=0
failed=0
printf '%s\n' "iter codec plan result fds procs MemAvailable_kB Slab_kB" >"$VL_OUT/iterations.table"
while :; do
    if [ "$DURATION" -gt 0 ]; then
        [ $(($(get_monotonic_seconds) - start)) -lt "$DURATION" ] || break
    else
        [ "$iter" -lt "$ITERATIONS" ] || break
    fi
    codec=$(printf '%s\n' "$CODECS" | awk -v n=$((iter % ncodec + 1)) '{ print $n }')
    layers=$((2 + iter % 3))
    case $((iter % 4)) in
        # Down from 4 layers: msm_vidc caps a dynamic count at the start count.
        3) plan="4:$half,$((2 + iter % 2)):$half" ;;
        *) plan="$layers:$FRAMES" ;;
    esac
    vl_find_node "$codec" || true
    it_mark=$(kernel_log_mark) || it_mark=$mark
    rc=0
    vl_case "it$iter" "$codec" "$w" "$h" "$plan" 0 || rc=$?
    res=PASS
    if [ "$rc" -ne 0 ]; then res="rc$rc"; fi
    it_k=0
    vl_kernel_faults "$it_mark" "it$iter" || it_k=$?
    res_now=$(sample_resources)
    printf '%s %s %s %s %s\n' "$iter" "$codec" "$plan" "$res" "$res_now" >>"$VL_OUT/iterations.table"
    log_info "iteration $iter codec=$codec plan=$plan result=$res resources(fds procs mem slab)=$res_now"
    if [ "$rc" -ne 0 ]; then
        vl_report_case "it$iter" "$rc" "iteration $iter $codec plan=$plan"
        failed=1
        break
    fi
    if [ "$it_k" -ne 0 ]; then
        test_result_record FAIL "iteration $iter: codec kernel fault or unreadable kernel log (status $it_k)"
        failed=1
        break
    fi
    now_procs=$(printf '%s' "$res_now" | awk '{ print $2 }')
    if [ "$now_procs" -ne 0 ]; then
        test_result_record FAIL "iteration $iter: $now_procs iris_v4l2_test process(es) left running after the session"
        failed=1
        break
    fi
    now_fds=${res_now%% *}
    if [ "$now_fds" -gt "$base_fds" ]; then
        test_result_record FAIL "iteration $iter: file descriptors of the test shell grew from $base_fds to $now_fds"
        failed=1
        break
    fi
    if [ ! -L "$VL_DEVICE/driver" ]; then
        test_result_record FAIL "iteration $iter: codec device $VL_DEVICE is no longer bound to a driver"
        failed=1
        break
    fi
    iter=$((iter + 1))
done
log_info "iteration table (iter codec plan result fds procs MemAvailable_kB Slab_kB):"
log_file_tail_with_label ITERATIONS "$VL_OUT/iterations.table" 60
end_res=$(sample_resources)
log_info "MemAvailable and Slab are system wide and reported only, baseline=$base_res end=$end_res"
if [ "$failed" -eq 0 ]; then
    test_result_record PASS "$iter iterations of hierarchical-P encode passed, no leaked process or descriptor, driver bound, no codec fault"
fi
test_result_finish
