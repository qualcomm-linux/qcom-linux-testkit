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

TESTNAME="Video_Decode_Conformance"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

TEST_RUN_TIMEOUT="60"
TEST_RUN_FFMPEG="ffmpeg"
TEST_RUN_STREAMS="."
TEST_RUN_CODECS="h264,hevc,vp9"
TEST_RUN_ROUNDS="2"
TEST_RUN_BACKEND="auto"

# usage
# Show the suite options and safe defaults.
usage() {
    cat <<EOF
Usage: $0 [options]
Hardware V4L2 decode of reference clips must equal a software decode frame for
frame, and repeat identically across rounds.
  --timeout <value> (default: 60, bounds each decode)
  --backend <auto|ffmpeg|gstreamer> (default: auto, FFmpeg when it has the
            v4l2m2m decoders, else GStreamer V4L2 elements)
  --ffmpeg <value> (default: ffmpeg)
  --streams <dir-or-archive> (default: ., a clip directory or tar archive such as video_clips_iris.tar.gz)
  --codecs <value> (default: h264,hevc,vp9)
  --rounds <value> (default: 2)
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
            --streams)
                TEST_RUN_STREAMS="$2"
                ;;
            --codecs)
                TEST_RUN_CODECS="$2"
                ;;
            --rounds)
                TEST_RUN_ROUNDS="$2"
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
    if ! printf '%s\n' "$TEST_RUN_CODECS" | awk '/^(h264|hevc|vp9)(,(h264|hevc|vp9))*$/ {ok=1} END {exit !ok}'; then
        test_result_record FAIL "Invalid value for --codecs: $TEST_RUN_CODECS"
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
}

parse_args "$@"
test_run_start

# ---------- Codec discovery ----------
test_require_commands v4l2-ctl awk sed sort tr wc || test_run_finish
if [ ! -e "$TEST_RUN_STREAMS" ]; then
    test_result_record SKIP "Reference clips --streams=$TEST_RUN_STREAMS are absent, provide the image or job video_clips_iris directory or tar archive"
    test_run_finish
fi
clips=$(video_prepare_stream_dir "$TEST_RUN_STREAMS" "$TEST_RUN_DIR/clips") ||
    test_run_finish FAIL "Cannot use reference clips --streams=$TEST_RUN_STREAMS, provide a readable clip directory or tar archive"
if ! video_quality_codec_nodes "$TEST_RUN_DIR"; then
    test_result_record SKIP "No accessible runtime V4L2 memory-to-memory codec device"
    test_run_finish
fi
selection=$(video_quality_backend "$TEST_RUN_BACKEND" "$TEST_RUN_FFMPEG" decode "$TEST_RUN_CODECS")
backend=${selection%% *}
log_info "[VIDEO-DECODE] backend=$backend (${selection#* }) clips=$clips"
if [ "$backend" = ffmpeg ]; then
    test_require_commands "$TEST_RUN_FFMPEG" || test_run_finish
    [ -s "$TEST_RUN_DIR/ffmpeg-help.log" ] || video_quality_ffmpeg_usable "$TEST_RUN_FFMPEG" decode "$TEST_RUN_CODECS" >/dev/null || true
    fps_args=$(video_ffmpeg_fps_args "$TEST_RUN_DIR/ffmpeg-help.log")
else
    test_require_commands gst-launch-1.0 gst-inspect-1.0 python3 || test_run_finish
    if ! reason=$(gstreamer_quality_prereqs 256 144); then
        test_result_record SKIP "$reason"
        test_run_finish
    fi
    has_element parsebin || {
        test_result_record SKIP "GStreamer clip decode needs the image parsebin element (gst-plugins-base playback)"
        test_run_finish
    }
    stack=upstream
    gstreamer_is_downstream_stack && stack=downstream
    io_args=$(gstreamer_v4l2_decoder_args "$stack")
fi
# Existing stack discovery is diagnostic only, never switch modules here.
video_runtime_stack_status >"$TEST_RUN_DIR/runtime-stack.txt" || true
mark=$(kernel_log_mark) || mark=""

# ---------- Decode conformance ----------
for codec in $(printf '%s\n' "$TEST_RUN_CODECS" | tr ',' ' '); do
    fourcc=$(video_codec_fourcc "$codec")
    if ! stream=$(video_quality_find_clip "$clips" "$codec"); then
        test_result_record SKIP "codec=$codec has no reference clip in $TEST_RUN_STREAMS"
        continue
    fi
    if ! grep -q "'$fourcc'" "$TEST_RUN_DIR/decode-formats.log"; then
        test_result_record SKIP "No runtime V4L2 codec advertises $codec compressed input"
        continue
    fi
    reference=""
    reference_kind=""
    reference_software=0
    if [ "$backend" = ffmpeg ]; then
        if ! grep -Eq "[[:space:]]${codec}_v4l2m2m[[:space:]]" "$TEST_RUN_DIR/decoders.log"; then
            test_result_record SKIP "Installed FFmpeg has no ${codec}_v4l2m2m decoder"
            continue
        fi
        # shellcheck disable=SC2086 # fps_args is an option and its value.
        if test_run_command "reference-$codec" "$TEST_RUN_FFMPEG" -nostdin -y -hide_banner -loglevel verbose \
            -c:v "$codec" -i "$stream" $fps_args -pix_fmt nv12 -f framemd5 "$TEST_RUN_DIR/reference-$codec.md5" &&
           video_framemd5_hashes "$TEST_RUN_DIR/reference-$codec.md5" >"$TEST_RUN_DIR/reference-$codec.hashes"; then
            reference="$TEST_RUN_DIR/reference-$codec.hashes"
            reference_kind="FFmpeg software $codec decode"
        else
            test_result_record FAIL "Software reference decode failed or emitted invalid frame hashes: codec=$codec clip=$stream"
            continue
        fi
    else
        element=$(gstreamer_v4l2_codec_element decoder "$codec" "$TEST_RUN_DIR/codec-nodes.txt")
        case $? in
            0) ;;
            1)
                test_result_record SKIP "codec=$codec has no GStreamer V4L2 decoder element although a runtime codec advertises $fourcc input"
                continue
                ;;
            2)
                test_result_record FAIL "GStreamer $element, not a runtime V4L2 codec node from $(tr '\n' ' ' <"$TEST_RUN_DIR/codec-nodes.txt")"
                continue
                ;;
            *)
                test_result_record FAIL "codec=$codec hardware decoder probe is unusable: $element"
                continue
                ;;
        esac
        sw_decoder=$(gstreamer_software_decoder_for_codec "$codec") || sw_decoder=""
        if [ -n "$sw_decoder" ]; then
            # shellcheck disable=SC2086 # The pipeline is gst-launch argument words.
            if test_run_command "reference-$codec" gst-launch-1.0 -e -v filesrc location="$stream" ! parsebin ! \
                $sw_decoder ! videoconvert ! video/x-raw,format=I420 ! filesink location="$TEST_RUN_DIR/reference-$codec.yuv" &&
               gstreamer_validate_log "$TEST_RUN_DIR/reference-$codec.log" "reference-$codec"; then
                reference="$TEST_RUN_DIR/reference-$codec.yuv"
                reference_kind="$sw_decoder software decode"
                reference_software=1
            else
                test_result_record FAIL "Software reference decode failed: codec=$codec decoder=$sw_decoder clip=$stream"
                continue
            fi
        else
            log_info "[VIDEO-DECODE] codec=$codec has no software GStreamer decoder, round 1 of the hardware decode is the reference for the later rounds"
        fi
    fi
    round=1
    while [ "$round" -le "$TEST_RUN_ROUNDS" ]; do
        label="decode-$codec-$round"
        if [ "$backend" = ffmpeg ]; then
            # shellcheck disable=SC2086 # fps_args is an option and its value.
            if ! test_run_command "$label" "$TEST_RUN_FFMPEG" -nostdin -y -hide_banner -loglevel verbose \
                -c:v "${codec}_v4l2m2m" -i "$stream" $fps_args -pix_fmt nv12 -f framemd5 "$TEST_RUN_DIR/$label.md5"; then
                test_result_record FAIL "Hardware decode failed: codec=$codec round=$round clip=$stream"
                round=$((round + 1))
                continue
            fi
            if ! video_quality_hardware_evidence "$TEST_RUN_DIR/$label.log" "$TEST_RUN_DIR/codec-nodes.txt" ||
               ! video_framemd5_hashes "$TEST_RUN_DIR/$label.md5" >"$TEST_RUN_DIR/$label.hashes"; then
                test_result_record FAIL "Hardware decode lacks a runtime V4L2 codec device or complete frame hashes: codec=$codec round=$round"
            elif video_md5_compare "$reference" "$TEST_RUN_DIR/$label.hashes" "$label"; then
                # shellcheck disable=SC2034 # Required by test_run_finish.
                TEST_RUN_VALIDATED=1
                test_result_record PASS "codec=$codec round=$round all $(wc -l <"$TEST_RUN_DIR/$label.hashes") ${codec}_v4l2m2m frames of ${stream##*/} equal the $reference_kind"
            else
                test_result_record FAIL "codec=$codec round=$round ${codec}_v4l2m2m frame count or content differs from the $reference_kind of ${stream##*/}"
            fi
            round=$((round + 1))
            continue
        fi
        # shellcheck disable=SC2086 # The pipeline is gst-launch argument words.
        if ! test_run_command "$label" gst-launch-1.0 -e -v filesrc location="$stream" ! parsebin ! \
            $element $io_args ! videoconvert ! video/x-raw,format=I420 ! filesink location="$TEST_RUN_DIR/$label.yuv" ||
           ! gstreamer_validate_log "$TEST_RUN_DIR/$label.log" "$label"; then
            test_result_record FAIL "Hardware decode failed: codec=$codec round=$round element=$element clip=$stream"
            round=$((round + 1))
            continue
        fi
        size=$(gstreamer_log_video_size "$TEST_RUN_DIR/$label.log" I420)
        if [ -z "$size" ] || ! gstreamer_verify_size_ok "${size% *}" "${size#* }"; then
            test_result_record SKIP "codec=$codec clip size=${size:-unknown} is not a width multiple of 8 and even height, raw frames cannot be compared exactly"
            break
        fi
        if [ -z "$reference" ]; then
            reference="$TEST_RUN_DIR/$label.yuv"
            reference_kind="round-1 $element decode"
            if [ ! -s "$reference" ]; then
                test_result_record FAIL "codec=$codec round=$round $element wrote no frame for ${stream##*/}"
                break
            fi
            log_info "[VIDEO-DECODE] codec=$codec round 1 $element wrote $(($(wc -c <"$reference") * 2 / (3 * ${size% *} * ${size#* }))) frames, the reference for later rounds"
            # Repeatability is checked against round 1, conformance is not.
            test_result_record SKIP "codec=$codec conformance not judged, no software reference, later rounds are checked for repeatability only"
            round=$((round + 1))
            continue
        fi
        if video_yuv_md5_compare "$label-md5" "${size% *}" "${size#* }" "$reference" "$TEST_RUN_DIR/$label.yuv"; then
            frames_ref=$(video_yuv_summary_value "$TEST_RUN_DIR/$label-md5.log" frames_ref)
            # Only a software reference makes this a conformance verdict.
            if [ "$reference_software" = 1 ]; then
                # shellcheck disable=SC2034 # Required by test_run_finish.
                TEST_RUN_VALIDATED=1
            fi
            test_result_record PASS "codec=$codec round=$round all $frames_ref $element frames of ${stream##*/} equal the $reference_kind"
        else
            frames_ref=$(video_yuv_summary_value "$TEST_RUN_DIR/$label-md5.log" frames_ref)
            frames_test=$(video_yuv_summary_value "$TEST_RUN_DIR/$label-md5.log" frames_test)
            identical=$(video_yuv_summary_value "$TEST_RUN_DIR/$label-md5.log" identical)
            test_result_record FAIL "codec=$codec round=$round $element frames=${frames_test:-unknown} identical=${identical:-unknown} of the $reference_kind frames=${frames_ref:-unknown}, first_difference=$(video_yuv_summary_value "$TEST_RUN_DIR/$label-md5.log" first_difference) $(grep -m 1 '^yuv_frame_compare:' "$TEST_RUN_DIR/$label-md5.log")"
        fi
        round=$((round + 1))
    done
done
test_kernel_window_check "$mark" decode 'iris|venus|vidc|v4l2|videobuf|vb2' "$(video_kernel_error_regex)" || true
video_kernel_smmu_note "$TEST_RUN_DIR/decode.kernel.log"
test_run_finish
