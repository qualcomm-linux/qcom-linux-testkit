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
. "$TOOLS/lib_video.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_gstreamer.sh"

TESTNAME="Video_Encode_Quality"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

TEST_RUN_TIMEOUT="60"
TEST_RUN_FFMPEG="ffmpeg"
TEST_RUN_CODECS="h264,hevc"
TEST_RUN_ROUNDS="2"
TEST_RUN_SIZE="320x240"
TEST_RUN_FRAMES="60"
TEST_RUN_PSNR="30"
TEST_RUN_BACKEND="auto"

# usage
# Show the suite options and safe defaults.
usage() {
    cat <<EOF
Usage: $0 [options]
Hardware V4L2 encode of a generated moving pattern must keep every frame and
reach the luma PSNR floor against the source, across repeat rounds.
  --timeout <value> (default: 60, bounds each encode or decode)
  --backend <auto|ffmpeg|gstreamer> (default: auto, FFmpeg when it has the
            v4l2m2m encoders and the psnr and testsrc2 filters, else
            GStreamer V4L2 elements with the bundled raw-frame comparator)
  --ffmpeg <value> (default: ffmpeg)
  --codecs <value> (default: h264,hevc)
  --rounds <value> (default: 2)
  --size <value> (default: 320x240)
  --frames <value> (default: 60)
  --min-psnr <value> (default: 30, luma dB)
  --help
EOF
}

# parse_args <arguments>...
# Reject malformed overrides before runtime discovery.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_record FAIL "Missing value for $1"
            test_result_finish
        fi
        case "$2" in
            --*)
                test_result_record FAIL "Missing value for $1 before option=$2"
                test_result_finish
                ;;
        esac
        case "$1" in
            --timeout)
                TEST_RUN_TIMEOUT="$2"
                ;;
            --backend)
                TEST_RUN_BACKEND="$2"
                ;;
            --ffmpeg)
                TEST_RUN_FFMPEG="$2"
                ;;
            --codecs)
                TEST_RUN_CODECS="$2"
                ;;
            --rounds)
                TEST_RUN_ROUNDS="$2"
                ;;
            --size)
                TEST_RUN_SIZE="$2"
                ;;
            --frames)
                TEST_RUN_FRAMES="$2"
                ;;
            --min-psnr)
                TEST_RUN_PSNR="$2"
                ;;
            *)
                test_result_record FAIL "Unknown option: $1"
                test_result_finish
                ;;
        esac
        shift 2
    done
    if ! is_decimal_in_range "$TEST_RUN_TIMEOUT" 1 600; then
        test_result_record FAIL "Invalid value for --timeout: $TEST_RUN_TIMEOUT"
        test_result_finish
    fi
    if ! printf '%s\n' "$TEST_RUN_CODECS" | awk '/^(h264|hevc)(,(h264|hevc))*$/ {ok=1} END {exit !ok}'; then
        test_result_record FAIL "Invalid value for --codecs: $TEST_RUN_CODECS, use h264 and/or hevc"
        test_result_finish
    fi
    case "$TEST_RUN_BACKEND" in
        auto|ffmpeg|gstreamer)
            ;;
        *)
            test_result_record FAIL "Invalid value for --backend: $TEST_RUN_BACKEND, use auto, ffmpeg or gstreamer"
            test_result_finish
            ;;
    esac
    if ! is_decimal_in_range "$TEST_RUN_ROUNDS" 1 10; then
        test_result_record FAIL "Invalid value for --rounds: $TEST_RUN_ROUNDS"
        test_result_finish
    fi
    if ! printf '%s\n' "$TEST_RUN_SIZE" | awk -F x '/^[0-9]+x[0-9]+$/ && $1 >= 16 && $2 >= 16 && $1 <= 8192 && $2 <= 8192 && $1 % 2 == 0 && $2 % 2 == 0 {ok=1} END {exit !ok}'; then
        test_result_record FAIL "Invalid value for --size: $TEST_RUN_SIZE"
        test_result_finish
    fi
    if ! is_decimal_in_range "$TEST_RUN_FRAMES" 1 600; then
        test_result_record FAIL "Invalid value for --frames: $TEST_RUN_FRAMES"
        test_result_finish
    fi
    if ! is_decimal_in_range "$TEST_RUN_PSNR" 1 100; then
        test_result_record FAIL "Invalid value for --min-psnr: $TEST_RUN_PSNR"
        test_result_finish
    fi
}

parse_args "$@"
test_run_start
# Settle the wall clock once before the first step (RTC, then the kernel
# build time, then a running time sync) so the log timestamps match the
# job; durations stay on the monotonic clock, which NTP cannot step.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true

# ---------- Codec discovery ----------
test_require_commands v4l2-ctl awk sed sort tr wc || test_run_finish
video_quality_codec_nodes_ready "$TEST_RUN_DIR" >"$TEST_RUN_DIR/codec-ready.txt"
case $? in
    0) ;;
    2)
        test_result_record SKIP "No V4L2 memory-to-memory codec device, and the runtime device tree enables no qcom iris or venus video codec"
        test_run_finish
        ;;
    *)
        log_file_with_label VIDEO-DT "$TEST_RUN_DIR/video-dt.txt"
        test_result_record FAIL "No V4L2 memory-to-memory codec device: $(cat "$TEST_RUN_DIR/codec-ready.txt")"
        test_run_finish
        ;;
esac
log_file_with_label VIDEO-DT "$TEST_RUN_DIR/video-dt.txt"
selection=$(video_quality_backend "$TEST_RUN_BACKEND" "$TEST_RUN_FFMPEG" encode "$TEST_RUN_CODECS")
backend=${selection%% *}
log_info "[VIDEO-ENCODE] backend=$backend (${selection#* })"
width=${TEST_RUN_SIZE%x*}
height=${TEST_RUN_SIZE#*x}
if [ "$backend" = ffmpeg ]; then
    test_require_commands "$TEST_RUN_FFMPEG" || test_run_finish
    [ -s "$TEST_RUN_DIR/ffmpeg-help.log" ] || video_quality_ffmpeg_usable "$TEST_RUN_FFMPEG" encode "$TEST_RUN_CODECS" >/dev/null || true
    if ! grep -Eq '[[:space:]]psnr[[:space:]]' "$TEST_RUN_DIR/filters.log" ||
       ! grep -Eq '[[:space:]]testsrc2[[:space:]]' "$TEST_RUN_DIR/filters.log"; then
        test_result_record SKIP "Installed FFmpeg lacks the psnr or testsrc2 quality-reference filter"
        test_run_finish
    fi
else
    test_require_commands gst-launch-1.0 gst-inspect-1.0 python3 || test_run_finish
    gstreamer_quality_prereqs "$width" "$height" >"$TEST_RUN_DIR/prereqs.txt"
    case $? in
        0) ;;
        2)
            test_result_record FAIL "--size=$TEST_RUN_SIZE: $(cat "$TEST_RUN_DIR/prereqs.txt")"
            test_run_finish
            ;;
        *)
            test_result_record SKIP "$(cat "$TEST_RUN_DIR/prereqs.txt")"
            test_run_finish
            ;;
    esac
    stack=upstream
    gstreamer_is_downstream_stack && stack=downstream
    io_args=$(gstreamer_v4l2_decoder_args "$stack")
    bitrate=$(gstreamer_bitrate_for_resolution "$width" "$height")
    log_info "[VIDEO-ENCODE] gstreamer stack=$stack size=${width}x$height frames=$TEST_RUN_FRAMES bitrate=$bitrate io_args=${io_args:-none}"
fi
# Existing stack discovery is diagnostic only, never switch modules here.
video_runtime_stack_status >"$TEST_RUN_DIR/runtime-stack.txt" || true
mark=$(kernel_log_mark) || mark=""

# ---------- Encode quality ----------
for codec in $(printf '%s\n' "$TEST_RUN_CODECS" | tr ',' ' '); do
    fourcc=$(video_codec_fourcc "$codec")
    if ! grep -q "'$fourcc'" "$TEST_RUN_DIR/encode-formats.log"; then
        test_result_record SKIP "No runtime V4L2 codec advertises $codec compressed output"
        continue
    fi
    if [ "$backend" = ffmpeg ]; then
        if ! grep -Eq "[[:space:]]${codec}_v4l2m2m[[:space:]]" "$TEST_RUN_DIR/encoders.log"; then
            test_result_record SKIP "Installed FFmpeg has no ${codec}_v4l2m2m encoder"
            continue
        fi
        round=1
        while [ "$round" -le "$TEST_RUN_ROUNDS" ]; do
            video_encode_ffmpeg_round "$TEST_RUN_FFMPEG" "$codec" "$round" "$TEST_RUN_SIZE" \
                "$TEST_RUN_FRAMES" "$TEST_RUN_PSNR"
            round=$((round + 1))
        done
        continue
    fi
    encoder=$(gstreamer_v4l2_codec_element encoder "$codec" "$TEST_RUN_DIR/codec-nodes.txt")
    case $? in
        0) ;;
        1)
            test_result_record FAIL "codec=$codec has no GStreamer V4L2 encoder element although a runtime codec advertises $fourcc output (gstreamer1.0-plugins-good v4l2)"
            continue
            ;;
        2)
            test_result_record FAIL "GStreamer $encoder, not a runtime V4L2 codec node from $(tr '\n' ' ' <"$TEST_RUN_DIR/codec-nodes.txt")"
            continue
            ;;
        *)
            test_result_record FAIL "codec=$codec hardware encoder probe is unusable: $encoder"
            continue
            ;;
    esac
    if ! parser=$(gstreamer_codec_parser "$codec"); then
        test_result_record SKIP "codec=$codec encode check needs the image $codec parser element (gst-plugins-bad videoparsersbad)"
        continue
    fi
    hw_decoder=$(gstreamer_v4l2_codec_element decoder "$codec" "$TEST_RUN_DIR/codec-nodes.txt")
    case $? in
        0) ;;
        1)
            hw_decoder=""
            ;;
        2)
            test_result_record FAIL "GStreamer $hw_decoder, not a runtime V4L2 codec node"
            hw_decoder=""
            ;;
        *)
            test_result_record FAIL "codec=$codec hardware decoder probe is unusable: $hw_decoder"
            hw_decoder=""
            ;;
    esac
    sw_decoder=$(gstreamer_software_decoder_for_codec "$codec") || sw_decoder=""
    log_info "[VIDEO-ENCODE] codec=$codec encoder=$encoder parser=$parser hw_decoder=${hw_decoder:-none} sw_decoder=${sw_decoder:-none}"
    round=1
    while [ "$round" -le "$TEST_RUN_ROUNDS" ]; do
        video_encode_gstreamer_round "$codec" "$round" "$width" "$height" "$TEST_RUN_FRAMES" \
            "$TEST_RUN_PSNR" "$bitrate" "$encoder" "$parser" "$hw_decoder" "$sw_decoder" "$io_args"
        round=$((round + 1))
    done
done
test_kernel_window_check "$mark" encode 'iris|venus|vidc|v4l2|videobuf|vb2' "$(video_kernel_error_regex)" || true
video_kernel_smmu_note "$TEST_RUN_DIR/encode.kernel.log"
test_run_finish
