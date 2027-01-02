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

TESTNAME="Video_V4L2_Encode_Temporal_Layers_KPI"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

APP=""
APP_DIR=""
CODECS="avc hevc"
SIZES="1280x720"
FRAMES="48"
VL_TIMEOUT="300"
FPS="30"
SAMPLES="5"
WARMUP="1"
MIN_FPS="0"
VL_BG_PIDS=""

usage() {
    cat <<EOF
Usage: $0 [options]
Measure hierarchical-P encode throughput and bitrate per layer count.
  --app <value>  iris_v4l2_test binary, otherwise the installed one
  --app-dir <value>  Directory with a staged iris_v4l2_test, used when none is installed
  --codecs <value>  Blank-separated codecs, avc and/or hevc
  --sizes <value>  Blank-separated WIDTHxHEIGHT list, for example "1280x720 1920x1080 3840x2160 4096x2160"
  --frames <value>  Frames per stream, a multiple of 16
  --timeout <value>  Per iris_v4l2_test run deadline in seconds
  --fps <value>  Encoder frame rate and operating rate
  --samples <value>  Measured samples per codec and layer count
  --warmup <value>  Unmeasured warm-up runs per codec and layer count
  --min-fps <value>  Optional goal for the median fps, 0 means report only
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
            --samples) SAMPLES="$2" ;;
            --warmup) WARMUP="$2" ;;
            --min-fps) MIN_FPS="$2" ;;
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
trap 'test_result_finish FAIL "Video_V4L2_Encode_Temporal_Layers_KPI interrupted"' HUP INT TERM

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
if ! vl_is_uint "$SAMPLES" 100; then
    test_result_finish FAIL "--samples must be 1..100, got=$SAMPLES"
fi
if [ "$WARMUP" != 0 ] && ! vl_is_uint "$WARMUP" 20; then
    test_result_finish FAIL "--warmup must be 0..20, got=$WARMUP"
fi
if [ "$MIN_FPS" != 0 ] && ! vl_is_uint "$MIN_FPS" 100000; then
    test_result_finish FAIL "--min-fps must be 0 or a positive integer, got=$MIN_FPS"
fi
VL_OUT=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create results under CWD=$PWD"
export VL_OUT VL_TIMEOUT
VL_FPS=${FPS:-30}
export VL_FPS
vl_prepare "$APP" "$APP_DIR"
mark=$(kernel_log_mark) || test_result_finish SKIP "Kernel log is unreadable, codec faults cannot be judged"
log_info "Test=$TESTNAME kernel=$(uname -r) arch=$(uname -m) nproc=$(nproc 2>/dev/null || echo ?) artifacts=$VL_OUT"

RESULTS_CSV="$VL_OUT/kpi.csv"
printf '%s\n' "codec,size,layers,sample,elapsed_s,fps,bitrate_kbps" >"$RESULTS_CSV"
SUMMARY="$VL_OUT/kpi-summary.txt"
: >"$SUMMARY"
log_info "KPI workload: generated NV12 moving pattern, frames=$FRAMES fps=$FPS, VBR 8 Mbit/s target, warmup=$WARMUP samples=$SAMPLES. Metric fps is frames / wall time of the whole iris_v4l2_test encode session including session setup, build=$(uname -r)"
for codec in $CODECS; do
    if ! vl_find_node "$codec"; then
        test_result_record SKIP "$codec: $VL_NODE_MSG"
        continue
    fi
    for size in $SIZES; do
        w=${size%x*}
        h=${size#*x}
        for layers in 1 2 3 4; do
            flat=""
            if [ "$layers" -eq 1 ]; then flat=flat; fi
            tagb="$codec-$size-L$layers"
            kpi_ok=1
            : >"$VL_OUT/$tagb.fps"
            : >"$VL_OUT/$tagb.kbps"
            n=0
            total=$((WARMUP + SAMPLES))
            while [ "$n" -lt "$total" ]; do
                tag="$tagb-s$n"
                rc=0
                vl_case "$tag" "$codec" "$w" "$h" "$layers:$FRAMES" 0 "$flat" || rc=$?
                if [ "$rc" -eq 3 ]; then
                    vl_report_case "$tag" 3 "$tagb"
                    kpi_ok=0
                    break
                fi
                if [ "$rc" -ne 0 ]; then
                    if [ "$n" -lt "$WARMUP" ]; then
                        vl_report_case "$tag" "$rc" "$tagb warm-up run $n failed"
                    else
                        vl_report_case "$tag" "$rc" "$tagb sample $n invalid measurement"
                    fi
                    kpi_ok=0
                    break
                fi
                el=$(cat "$VL_OUT/$tag.elapsed")
                bytes=$(cat "$VL_OUT/$tag.bytes")
                fps=$(awk -v f="$FRAMES" -v e="$el" 'BEGIN { if (e > 0) printf "%.3f", f / e; else print 0 }')
                kbps=$(awk -v b="$bytes" -v f="$FRAMES" -v r="$FPS" 'BEGIN { printf "%.1f", b * 8 * r / f / 1000 }')
                if [ "$n" -ge "$WARMUP" ]; then
                    printf '%s,%s,%s,%s,%s,%s,%s\n' "$codec" "$size" "$layers" "$((n - WARMUP))" "$el" "$fps" "$kbps" >>"$RESULTS_CSV"
                    printf '%s\n' "$fps" >>"$VL_OUT/$tagb.fps"
                    printf '%s\n' "$kbps" >>"$VL_OUT/$tagb.kbps"
                    log_info "[$tagb] sample $((n - WARMUP)): elapsed=${el}s fps=$fps bitrate=${kbps}kbit/s"
                else
                    log_info "[$tagb] warm-up run $n: elapsed=${el}s fps=$fps (not counted)"
                fi
                n=$((n + 1))
            done
            [ "$kpi_ok" -eq 1 ] || continue
            kpi_fps=$(vl_median "$VL_OUT/$tagb.fps")
            kpi_kbps=$(vl_median "$VL_OUT/$tagb.kbps")
            fmin=$(printf '%s\n' "$kpi_fps" | awk '{ print $1 }')
            fmed=$(printf '%s\n' "$kpi_fps" | awk '{ print $2 }')
            fmax=$(printf '%s\n' "$kpi_fps" | awk '{ print $3 }')
            bmed=$(printf '%s\n' "$kpi_kbps" | awk '{ print $2 }')
            printf '%s\n' "$codec $size L$layers fps min/median/max=$fmin/$fmed/$fmax bitrate_kbps min/median/max=$(printf '%s' "$kpi_kbps" | tr ' ' '/')" >>"$SUMMARY"
            if [ "$MIN_FPS" -gt 0 ] && ! awk -v a="$fmed" -v b="$MIN_FPS" 'BEGIN { exit !(a >= b) }'; then
                test_result_record FAIL "$tagb median $fmed fps is below the goal $MIN_FPS fps (min $fmin max $fmax over $SAMPLES samples)"
            else
                test_result_record PASS "$tagb measured $SAMPLES samples, fps min/median/max=$fmin/$fmed/$fmax, median bitrate ${bmed} kbit/s"
            fi
        done
    done
done
log_info "KPI results table (min/median/max), raw samples in $RESULTS_CSV"
log_file_with_label KPI-SUMMARY "$SUMMARY"
log_file_tail_with_label KPI-SAMPLES "$RESULTS_CSV" 80
kpi_k=0
vl_kernel_faults "$mark" kpi || kpi_k=$?
case "$kpi_k" in
    1) test_result_record FAIL "codec kernel fault logged during the measurement run" ;;
    2) test_result_record FAIL "kernel log unreadable, a clean window cannot be claimed" ;;
esac
test_result_finish
