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

TESTNAME="Video_V4L2_Encode_Temporal_Layers_Concurrency"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

APP=""
APP_DIR=""
CODECS="avc hevc"
SIZES="1280x720"
FRAMES="48"
VL_TIMEOUT="300"
FPS="30"
WORKERS="2"
BG_LOAD="1"
VL_BG_PIDS=""

usage() {
    cat <<EOF
Usage: $0 [options]
Run overlapping hierarchical-P encoder sessions and verify each stream independently.
  --app <value>  iris_v4l2_test binary, otherwise the installed one
  --app-dir <value>  Directory with a staged iris_v4l2_test, used when none is installed
  --codecs <value>  Blank-separated codecs, avc and/or hevc
  --sizes <value>  Blank-separated WIDTHxHEIGHT list, for example "1280x720 1920x1080 3840x2160 4096x2160"
  --frames <value>  Frames per stream, a multiple of 16
  --timeout <value>  Per iris_v4l2_test run deadline in seconds
  --fps <value>  Encoder frame rate and operating rate
  --workers <value>  Concurrent encoder sessions 2..4
  --bg-load <value>  1 runs CPU busy loops during the load scenario, 0 disables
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
            --workers) WORKERS="$2" ;;
            --bg-load) BG_LOAD="$2" ;;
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
trap 'test_result_finish FAIL "Video_V4L2_Encode_Temporal_Layers_Concurrency interrupted"' HUP INT TERM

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
if ! vl_is_uint "$WORKERS" 4 || [ "$WORKERS" -lt 2 ]; then
    test_result_finish FAIL "--workers must be 2..4, got=$WORKERS"
fi
case "$BG_LOAD" in
    0|1) ;;
    *) test_result_finish FAIL "--bg-load must be 0 or 1, got=$BG_LOAD" ;;
esac
VL_OUT=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create results under CWD=$PWD"
export VL_OUT VL_TIMEOUT
VL_FPS=${FPS:-30}
export VL_FPS
vl_prepare "$APP" "$APP_DIR"
mark=$(kernel_log_mark) || test_result_finish SKIP "Kernel log is unreadable, codec faults cannot be judged"
log_info "Test=$TESTNAME kernel=$(uname -r) arch=$(uname -m) nproc=$(nproc 2>/dev/null || echo ?) artifacts=$VL_OUT"

# run_group <label> <width> <height> <codec-list> <background 0|1>
# Start one session per worker together. The codec of worker i is taken in
# turn from <codec-list> and its layer count in turn from 2 3 4.
run_group() {
    rg_label=$1
    rg_w=$2
    rg_h=$3
    rg_codecs=$4
    rg_bg=$5
    rg_mark=$(kernel_log_mark) || rg_mark=$mark
    vl_yuv "$rg_w" "$rg_h" "$FRAMES" >/dev/null || {
        test_result_record FAIL "$rg_label: cannot generate the shared ${rg_w}x${rg_h} NV12 input"
        return 0
    }
    rg_set=$(printf '%s\n' "$rg_codecs" | awk '{ print NF }')
    rg_bgpids=""
    if [ "$rg_bg" -eq 1 ]; then
        rg_cpus=$(nproc 2>/dev/null || echo 2)
        rg_i=0
        while [ "$rg_i" -lt "$rg_cpus" ]; do
            ( while :; do :; done ) &
            rg_bgpids="$rg_bgpids $!"
            rg_i=$((rg_i + 1))
        done
        VL_BG_PIDS="$VL_BG_PIDS $rg_bgpids"
        log_info "$rg_label: $rg_cpus CPU busy loops started as background load"
    fi
    rg_pids=""
    rg_i=0
    while [ "$rg_i" -lt "$WORKERS" ]; do
        rg_codec=$(printf '%s\n' "$rg_codecs" | awk -v n=$((rg_i % rg_set + 1)) '{ print $n }')
        rg_layers=$((2 + rg_i % 3))
        rg_tag="$rg_label-w$rg_i-$rg_codec-L$rg_layers"
        (
            awk '{ print $1 }' /proc/uptime >"$VL_OUT/$rg_tag.start"
            if ! vl_find_node "$rg_codec"; then
                printf '%s\n' "$VL_NODE_MSG" >"$VL_OUT/$rg_tag.msg"
                exit 3
            fi
            rg_rc=0
            vl_case "$rg_tag" "$rg_codec" "$rg_w" "$rg_h" "$rg_layers:$FRAMES" 0 || rg_rc=$?
            awk '{ print $1 }' /proc/uptime >"$VL_OUT/$rg_tag.end"
            exit "$rg_rc"
        ) >"$VL_OUT/$rg_tag.console" 2>&1 &
        rg_pids="$rg_pids $!:$rg_tag"
        rg_i=$((rg_i + 1))
    done
    for rg_entry in $rg_pids; do
        rg_rc=0
        wait "${rg_entry%%:*}" || rg_rc=$?
        rg_tag=${rg_entry#*:}
        log_file_tail_with_label "$rg_tag" "$VL_OUT/$rg_tag.console" 40
        vl_report_case "$rg_tag" "$rg_rc" "$rg_label $rg_tag"
    done
    for rg_pid in $rg_bgpids; do
        kill "$rg_pid" 2>/dev/null || true
        wait "$rg_pid" 2>/dev/null || true
    done
    VL_BG_PIDS=""
    rg_first_end=$(cat "$VL_OUT/$rg_label"-w*.end 2>/dev/null | sort -n | head -n 1)
    rg_last_start=$(cat "$VL_OUT/$rg_label"-w*.start 2>/dev/null | sort -n | tail -n 1)
    log_info "$rg_label: last session started at ${rg_last_start:-?}s, first finished at ${rg_first_end:-?}s (uptime)"
    if [ -z "$rg_first_end" ] || [ -z "$rg_last_start" ]; then
        test_result_record FAIL "$rg_label: session start/end times missing, overlap cannot be shown"
    elif awk -v a="$rg_last_start" -v b="$rg_first_end" 'BEGIN { exit !(a + 0 < b + 0) }'; then
        test_result_record PASS "$rg_label: sessions overlapped (last start $rg_last_start < first end $rg_first_end)"
    else
        test_result_record FAIL "$rg_label: sessions did not overlap, last start $rg_last_start >= first end $rg_first_end (serialised)"
    fi
    rg_k=0
    vl_kernel_faults "$rg_mark" "$rg_label" || rg_k=$?
    case "$rg_k" in
        1) test_result_record FAIL "$rg_label: codec kernel fault logged while sessions overlapped" ;;
        2) test_result_record FAIL "$rg_label: kernel log unreadable, a clean window cannot be claimed" ;;
        *) test_result_record PASS "$rg_label: no codec kernel fault in the window" ;;
    esac
}

for size in $SIZES; do
    w=${size%x*}
    h=${size#*x}
    for codec in $CODECS; do
        if ! vl_find_node "$codec"; then
            test_result_record SKIP "$codec: $VL_NODE_MSG"
            continue
        fi
        run_group "same-$codec-$size" "$w" "$h" "$codec" 0
        if [ "$BG_LOAD" -eq 1 ]; then
            run_group "load-$codec-$size" "$w" "$h" "$codec" 1
        fi
    done
    if [ "$(printf '%s\n' "$CODECS" | awk '{ print NF }')" -gt 1 ]; then
        run_group "mixed-$size" "$w" "$h" "$CODECS" 0
    fi
done
test_result_finish
