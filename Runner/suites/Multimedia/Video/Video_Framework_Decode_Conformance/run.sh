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

TESTNAME="Video_Framework_Decode_Conformance"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

TEST_RUN_TIMEOUT="60"
TEST_RUN_FFMPEG="ffmpeg"
TEST_RUN_STREAMS="."
TEST_RUN_CODECS="h264,hevc,vp9"
TEST_RUN_ROUNDS="2"
TEST_RUN_BACKEND="auto"
TEST_RUN_MANIFEST="$SCRIPT_DIR/reference_manifest.txt"
TEST_RUN_APP=""
TEST_RUN_APP_DIR=""
IRIS_CONFIGS="$TOOLS/../suites/Multimedia/Video/Video_V4L2_Runner"

# usage
# Show the suite options and safe defaults.
usage() {
    cat <<EOF
Usage: $0 [options]
FFmpeg or GStreamer hardware V4L2 decode of reference clips must equal a
reference frame for frame, and repeat identically across rounds. The
reference is, in order: the pinned per-frame md5s of reference_manifest.txt,
a software decoder on the target, or iris_v4l2_test decoding the same clip
through the driver's V4L2 interface directly.
  --timeout <value> (default: 60, bounds each decode)
  --backend <auto|ffmpeg|gstreamer> (default: auto, FFmpeg when it has the
            v4l2m2m decoders, else GStreamer V4L2 elements)
  --ffmpeg <value> (default: ffmpeg)
  --streams <dir-or-archive> (default: ., a clip directory or tar archive such as video_clips_iris.tar.gz)
  --codecs <value> (default: h264,hevc,vp9)
  --rounds <value> (default: 2)
  --manifest <file> (default: reference_manifest.txt next to run.sh)
  --app <file> (default: an installed iris_v4l2_test, for the cross-path reference)
  --app-dir <dir> (default: none, a directory holding a staged iris_v4l2_test)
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
            --manifest)
                TEST_RUN_MANIFEST="$2"
                ;;
            --app)
                TEST_RUN_APP="$2"
                ;;
            --app-dir)
                TEST_RUN_APP_DIR="$2"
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
    if [ ! -f "$TEST_RUN_MANIFEST" ] || [ ! -r "$TEST_RUN_MANIFEST" ]; then
        test_result_record FAIL "Invalid value for --manifest: $TEST_RUN_MANIFEST is not a readable file"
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
test_require_commands v4l2-ctl awk sed sort tr wc sha256sum || test_run_finish
if [ ! -e "$TEST_RUN_STREAMS" ]; then
    test_result_record FAIL "Reference clips --streams=$TEST_RUN_STREAMS are absent, so no decode can be checked; stage the job video_clips_iris directory or tar archive"
    test_run_finish
fi
clips=$(video_prepare_stream_dir "$TEST_RUN_STREAMS" "$TEST_RUN_DIR/clips") ||
    test_run_finish FAIL "Cannot use reference clips --streams=$TEST_RUN_STREAMS, provide a readable clip directory or tar archive"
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
selection=$(video_quality_backend "$TEST_RUN_BACKEND" "$TEST_RUN_FFMPEG" decode "$TEST_RUN_CODECS")
backend=${selection%% *}
log_info "[VIDEO-DECODE] backend=$backend (${selection#* }) clips=$clips"
if [ "$backend" = ffmpeg ]; then
    test_require_commands "$TEST_RUN_FFMPEG" python3 || test_run_finish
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

# ---------- Reference sources ----------
log_info "[VIDEO-DECODE] manifest=$TEST_RUN_MANIFEST $(grep -m 1 '^# FFmpeg:' "$TEST_RUN_MANIFEST" || echo 'names no FFmpeg build')"
pack=$(video_reference_manifest_pack "$TEST_RUN_MANIFEST" "$TEST_RUN_STREAMS")
case $? in
    0)
        log_info "[VIDEO-DECODE] clip pack $TEST_RUN_STREAMS has the pinned sha256: $pack"
        ;;
    1)
        test_result_record FAIL "Reference out of date for the clip pack $TEST_RUN_STREAMS: sha256=$(printf '%s\n' "$pack" | awk '{ print $3 }'), ${TEST_RUN_MANIFEST##*/} pins $(printf '%s\n' "$pack" | awk '{ print $1, $2 }'); stage that pack or regenerate the manifest"
        ;;
    *)
        log_info "[VIDEO-DECODE] no clip pack sha256 check: --streams is a directory or ${TEST_RUN_MANIFEST##*/} pins no pack, each clip is still checked"
        ;;
esac
iris_status=0
iris_note="no iris_v4l2_test is installed or staged (no meta-qcom image recipe ships it, give --app or --app-dir)"
VIDEO_APP=$(video_iris_app_resolve "$TEST_RUN_APP" "$TEST_RUN_APP_DIR") || iris_status=$?
case "$iris_status" in
    0)
        export VIDEO_APP
        log_info "[VIDEO-DECODE] cross-path reference tool iris_v4l2_test=$VIDEO_APP sha256=$(sha256sum "$VIDEO_APP" | awk '{ print $1 }')"
        ;;
    1)
        VIDEO_APP=""
        log_info "[VIDEO-DECODE] no cross-path reference: iris_v4l2_test is neither installed nor staged in --app-dir=${TEST_RUN_APP_DIR:-unset} (no meta-qcom image recipe ships it)"
        ;;
    *)
        VIDEO_APP=""
        iris_note="the iris_v4l2_test override is unusable"
        test_result_record FAIL "Cannot use iris_v4l2_test=${TEST_RUN_APP:-$TEST_RUN_APP_DIR/iris_v4l2_test} for the cross-path reference, provide a readable executable"
        ;;
esac
mark=$(kernel_log_mark) || mark=""

# ---------- Decode conformance ----------
for codec in $(printf '%s\n' "$TEST_RUN_CODECS" | tr ',' ' '); do
    fourcc=$(video_codec_fourcc "$codec")
    if ! grep -q "'$fourcc'" "$TEST_RUN_DIR/decode-formats.log"; then
        test_result_record SKIP "No runtime V4L2 codec advertises $codec compressed input"
        continue
    fi
    # The clip is the one the manifest pins for the codec, else the one the
    # iris_v4l2_test decode config names, else any clip of the codec.
    case "$codec" in
        hevc) iris_cfg="$IRIS_CONFIGS/base_h265Decoder.json" ;;
        *) iris_cfg="$IRIS_CONFIGS/base_${codec}Decoder.json" ;;
    esac
    iris_clip=""
    [ -r "$iris_cfg" ] && iris_clip=$(video_extract_scalar InputPath "$iris_cfg" | head -n 1)
    iris_clip=${iris_clip##*/}
    clip_name=$(awk -v c="$codec" '$1 == "clip" && $4 == c { print $2; exit }' "$TEST_RUN_MANIFEST")
    if [ -n "$clip_name" ]; then
        if [ ! -s "$clips/$clip_name" ]; then
            test_result_record FAIL "Reference out of date for $clip_name: ${TEST_RUN_MANIFEST##*/} pins it for codec=$codec but $TEST_RUN_STREAMS has no such clip"
            continue
        fi
        stream="$clips/$clip_name"
    elif [ -n "$iris_clip" ] && [ -s "$clips/$iris_clip" ]; then
        stream="$clips/$iris_clip"
    elif ! stream=$(video_quality_find_clip "$clips" "$codec"); then
        test_result_record FAIL "codec=$codec is advertised but $TEST_RUN_STREAMS has no reference clip for it, so its decode cannot be checked"
        continue
    fi
    log_info "[VIDEO-DECODE] codec=$codec clip=${stream##*/} sha256=$(sha256sum "$stream" | awk '{ print $1 }')"
    reference=""
    reference_kind=""
    reference_format=i420
    reference_size=""
    reference_frames=""
    entry=$(video_reference_manifest_clip "$TEST_RUN_MANIFEST" "$stream" "$codec" "$TEST_RUN_DIR/manifest-$codec.md5")
    case $? in
        0)
            reference="$TEST_RUN_DIR/manifest-$codec.md5"
            reference_kind="pinned host FFmpeg software decode in ${TEST_RUN_MANIFEST##*/}"
            reference_format=list
            reference_size=${entry% *}
            reference_frames=${entry##* }
            log_info "[VIDEO-DECODE] codec=$codec reference=manifest size=$reference_size frames=$reference_frames"
            ;;
        1)
            test_result_record FAIL "Reference out of date for ${stream##*/}: sha256=${entry#* }, ${TEST_RUN_MANIFEST##*/} pins ${entry%% *}; stage the pinned clip or regenerate the manifest"
            continue
            ;;
        2)
            log_info "[VIDEO-DECODE] codec=$codec ${TEST_RUN_MANIFEST##*/} has no entry for ${stream##*/}"
            ;;
        *)
            test_result_record FAIL "${TEST_RUN_MANIFEST##*/} cannot pin ${stream##*/}: $entry"
            continue
            ;;
    esac
    if [ "$backend" = ffmpeg ]; then
        if ! grep -Eq "[[:space:]]${codec}_v4l2m2m[[:space:]]" "$TEST_RUN_DIR/decoders.log"; then
            test_result_record SKIP "Installed FFmpeg has no ${codec}_v4l2m2m decoder"
            continue
        fi
        if [ -z "$reference" ]; then
            # shellcheck disable=SC2086 # fps_args is an option and its value.
            if test_run_command "reference-$codec" "$TEST_RUN_FFMPEG" -nostdin -y -hide_banner -loglevel verbose \
                -c:v "$codec" -i "$stream" $fps_args -pix_fmt yuv420p -f framemd5 "$TEST_RUN_DIR/reference-$codec.md5" &&
               video_framemd5_hashes "$TEST_RUN_DIR/reference-$codec.md5" >"$TEST_RUN_DIR/reference-$codec.hashes"; then
                reference="$TEST_RUN_DIR/reference-$codec.hashes"
                reference_kind="FFmpeg software $codec decode"
                reference_format=list
            else
                test_result_record FAIL "Software reference decode failed or emitted invalid frame hashes: codec=$codec clip=$stream"
                continue
            fi
        fi
    else
        element=$(gstreamer_v4l2_codec_element decoder "$codec" "$TEST_RUN_DIR/codec-nodes.txt")
        case $? in
            0) ;;
            1)
                test_result_record FAIL "codec=$codec has no GStreamer V4L2 decoder element although a runtime codec advertises $fourcc input (gstreamer1.0-plugins-good v4l2 or -bad v4l2codecs)"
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
        sw_decoder=""
        [ -n "$reference" ] || sw_decoder=$(gstreamer_software_decoder_for_codec "$codec") || sw_decoder=""
        if [ -n "$sw_decoder" ]; then
            # shellcheck disable=SC2086 # The pipeline is gst-launch argument words.
            if test_run_command "reference-$codec" gst-launch-1.0 -e -v filesrc location="$stream" ! parsebin ! \
                $sw_decoder ! videoconvert ! video/x-raw,format=I420 ! filesink location="$TEST_RUN_DIR/reference-$codec.yuv" &&
               gstreamer_validate_log "$TEST_RUN_DIR/reference-$codec.log" "reference-$codec"; then
                reference="$TEST_RUN_DIR/reference-$codec.yuv"
                reference_kind="$sw_decoder software decode"
            else
                test_result_record FAIL "Software reference decode failed: codec=$codec decoder=$sw_decoder clip=$stream"
                continue
            fi
        fi
    fi
    # Cross-path: the same clip through the driver's V4L2 interface directly.
    cross_note=$iris_note
    if [ -z "$reference" ] && [ -n "$VIDEO_APP" ]; then
        if [ "$iris_clip" != "${stream##*/}" ]; then
            cross_note="the iris_v4l2_test config ${iris_cfg##*/} decodes ${iris_clip:-no clip}, not ${stream##*/}"
            log_info "[VIDEO-DECODE] codec=$codec no cross-path reference: $cross_note"
        elif video_iris_decode_output "$iris_cfg" "$clips" "$TEST_RUN_DIR/iris-$codec.nv12" \
            "$TEST_RUN_DIR/iris-$codec.log" "$TEST_RUN_TIMEOUT"; then
            reference="$TEST_RUN_DIR/iris-$codec.nv12"
            reference_kind="iris_v4l2_test direct V4L2 decode"
            reference_format=nv12
            reference_size="$(video_cfg_number Width "$iris_cfg") $(video_cfg_number Height "$iris_cfg")"
            log_info "[VIDEO-DECODE] codec=$codec reference=iris_v4l2_test config=${iris_cfg##*/} size=$reference_size output=$(wc -c <"$reference") bytes"
        else
            log_file_with_label IRIS-DECODE "$TEST_RUN_DIR/iris-$codec.log"
            test_result_record FAIL "Cross-path reference decode failed: $VIDEO_APP --config ${iris_cfg##*/} on ${stream##*/}, see IRIS-DECODE above"
            continue
        fi
    fi
    round=1
    while [ "$round" -le "$TEST_RUN_ROUNDS" ]; do
        label="decode-$codec-$round"
        if [ "$backend" = ffmpeg ]; then
            # shellcheck disable=SC2086 # fps_args is an option and its value.
            if ! test_run_command "$label" "$TEST_RUN_FFMPEG" -nostdin -y -hide_banner -loglevel verbose \
                -c:v "${codec}_v4l2m2m" -i "$stream" $fps_args -pix_fmt yuv420p -f framemd5 "$TEST_RUN_DIR/$label.md5"; then
                test_result_record FAIL "Hardware decode failed: codec=$codec round=$round clip=$stream"
                round=$((round + 1))
                continue
            fi
            if ! video_quality_hardware_evidence "$TEST_RUN_DIR/$label.log" "$TEST_RUN_DIR/codec-nodes.txt" ||
               ! video_framemd5_hashes "$TEST_RUN_DIR/$label.md5" >"$TEST_RUN_DIR/$label.hashes"; then
                test_result_record FAIL "Hardware decode lacks a runtime V4L2 codec device or complete frame hashes: codec=$codec round=$round"
                round=$((round + 1))
                continue
            fi
            compare_rc=0
            if [ "$reference_format" = list ]; then
                video_yuv_md5_compare "$label-md5" - - "$reference" "$TEST_RUN_DIR/$label.hashes" \
                    "$reference_frames" list list || compare_rc=$?
            else
                video_yuv_md5_compare "$label-md5" "${reference_size% *}" "${reference_size#* }" "$reference" \
                    "$TEST_RUN_DIR/$label.hashes" "" "$reference_format" list || compare_rc=$?
            fi
            if [ "$compare_rc" -eq 0 ]; then
                # shellcheck disable=SC2034 # Required by test_run_finish.
                TEST_RUN_VALIDATED=1
                test_result_record PASS "codec=$codec round=$round all $(video_yuv_summary_value "$TEST_RUN_DIR/$label-md5.log" frames_ref) ${codec}_v4l2m2m frames of ${stream##*/} equal the $reference_kind"
            else
                test_result_record FAIL "codec=$codec round=$round ${codec}_v4l2m2m decode of ${stream##*/} differs from the $reference_kind: $(video_yuv_md5_mismatch "$label-md5")"
            fi
            round=$((round + 1))
            continue
        fi
        # The decoder output is pinned to linear NV12: with videoconvert
        # alone, msm_vidc negotiates the first raw format it lists (NV21)
        # and emits no frame. NV12 to I420 only reorders the chroma planes.
        # shellcheck disable=SC2086 # The pipeline is gst-launch argument words.
        if ! test_run_command "$label" gst-launch-1.0 -e -v filesrc location="$stream" ! parsebin ! \
            $element $io_args ! video/x-raw,format=NV12 ! videoconvert ! video/x-raw,format=I420 ! \
            filesink location="$TEST_RUN_DIR/$label.yuv" ||
           ! gstreamer_validate_log "$TEST_RUN_DIR/$label.log" "$label"; then
            test_result_record FAIL "Hardware decode failed: codec=$codec round=$round element=$element clip=$stream decoder src caps: $(video_decoder_src_caps "$TEST_RUN_DIR/$label.log")"
            round=$((round + 1))
            continue
        fi
        size=$(gstreamer_log_video_size "$TEST_RUN_DIR/$label.log" I420)
        if [ -z "$size" ] || ! gstreamer_verify_size_ok "${size% *}" "${size#* }"; then
            test_result_record FAIL "codec=$codec clip size=${size:-unknown} is not a width multiple of 8 and even height, so the staged clip cannot be compared exactly; stage a clip with such a size"
            break
        fi
        if [ -n "$reference_size" ] && [ "$reference_size" != "$size" ]; then
            test_result_record FAIL "codec=$codec round=$round $element decoded ${stream##*/} at ${size% *}x${size#* }, the $reference_kind is ${reference_size% *}x${reference_size#* }"
            round=$((round + 1))
            continue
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
            test_result_record SKIP "codec=$codec conformance: no reference for ${stream##*/}: ${TEST_RUN_MANIFEST##*/} pins no frames for it, the image ships no software $codec decoder (none of avdec_*, openh264dec, libde265dec or vp9dec) and $cross_note, so later rounds are checked for repeatability only"
            round=$((round + 1))
            continue
        fi
        if video_yuv_md5_compare "$label-md5" "${size% *}" "${size#* }" "$reference" "$TEST_RUN_DIR/$label.yuv" \
            "$reference_frames" "$reference_format" i420; then
            # Only an independent reference makes this a conformance verdict.
            case "$reference_kind" in
                round-1*) ;;
                *)
                    # shellcheck disable=SC2034 # Required by test_run_finish.
                    TEST_RUN_VALIDATED=1
                    ;;
            esac
            test_result_record PASS "codec=$codec round=$round all $(video_yuv_summary_value "$TEST_RUN_DIR/$label-md5.log" frames_ref) $element frames of ${stream##*/} equal the $reference_kind"
        else
            test_result_record FAIL "codec=$codec round=$round $element decode of ${stream##*/} differs from the $reference_kind: $(video_yuv_md5_mismatch "$label-md5")"
        fi
        round=$((round + 1))
    done
done
test_kernel_window_check "$mark" decode 'iris|venus|vidc|v4l2|videobuf|vb2' "$(video_kernel_error_regex)" || true
video_kernel_smmu_note "$TEST_RUN_DIR/decode.kernel.log"
test_run_finish
