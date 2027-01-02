#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Shared helpers of the Video_V4L2_Decode_Conformance* suites: a manifest of
# conformance streams (clip|codec|WxH|frames|md5 file|md5 format), the
# iris_v4l2_test decoder JSON generated at runtime, per-frame MD5 and frame
# count verification, and the kernel fault window of every decode.
# Requires functestlib.sh and lib_video.sh to be sourced first.
#
# Manifest rows, one stream per line, '|' separated, '#' starts a comment:
#   clip|codec|WxH|frames|md5file|md5format
#   clip       path relative to the clip directory
#   codec      AVC, HEVC, VP9 or AV1 (also h264, h265, vp90, av01)
#   WxH        coded size, or '-' to probe it with ffprobe
#   frames     expected frame count, or '-' to take it from the reference
#   md5file    reference MD5 file relative to the clip directory, else to the
#              manifest's directory, or '-' for an FFmpeg software decode
#              (nv12 framemd5) as the reference
#   md5format  nv12 or i420, the pixel layout the reference MD5s hash
#              (default i420, what the public conformance md5 files hold); the
#              NV12 output is repacked for i420 with the bundled
#              nv12_planar_repack.py (python3), else FFmpeg
# A reference with one hash is the MD5 of the whole output, with more hashes
# one MD5 per frame. A hash is the first 32 hex digits of a line.

# shellcheck disable=SC2034 # read by lib_video.sh video_verify_active
VIDEO_VERIFY=off
VC_FAULT_MODULES='iris|venus|vidc|videobuf|vb2'
# Codec session and system errors, whatever the app printed:
# - upstream qcom-iris dev_err lines (iris_hfi_gen1_response.c,
#   iris_hfi_gen2_response.c, iris_firmware.c, iris_vidc.c, and the gen1
#   "received watchdog interrupt" of iris_vpu_common.c);
# - venus on its core device (core.c "SFR message from FW", "System error has
#   occurred") and on the decoder/encoder child devices, printed as
#   "qcom-venus-decoder <dev>:video-decoder: dec: event session error"
#   (vdec.c, venc.c, hfi_msgs.c);
# - the downstream msm_vidc driver of the overlay image, printed through
#   pr_info as "msm_vidc: err : <sid>: <codec>: ..." (video-driver
#   venus_hfi_response.c session/system error, venus_hfi.c "CPU WD error",
#   "SFR Message from FW").
# A decode window holding one is a codec failure. The firmware's own
# <VFW_E:...> lines right after the device name are not matched: healthy
# sessions print them too.
VC_CODEC_ERROR_RE='(qcom-iris|qcom-venus)[^ ]* [^ ]+: ([^<].*)?([Ss]ession error|[Ss]ys error|[Ss]ystem error|watchdog (error|interrupt)|error in [ef]tb done|firmware download failed|core init failed|SFR message from FW)|msm_vidc: +err : .*(session error|system error|CPU WD error|SFR Message from FW)'
VC_TOOL_NOTE=""

VC_MANIFEST=""
VC_CLIP_DIR=""
VC_CLIPS_TAR=""
VC_CODECS="auto"
VC_APP=""
VC_APP_DIR=""
VC_TIMEOUT="60"
VC_SUCCESS_RE="SUCCESS"
VC_LAST_RE=""
VC_QUEUED_JSON=""
VC_VARIANTS="eos"
VC_MAX_STREAMS="0"
VC_CODEC_DEVICE=""
VC_KEEP_OUTPUT="0"
VC_DEFAULT_MANIFEST=""
VC_OUT_DIR=""
VC_REASON=""
VC_FPS=""
VC_FRAMES=""
VC_ELAPSED_CS=0
VC_ROWS=0
VC_WANT=""
VC_CODEC_NODE=""

# vc_usage_common: print the options every conformance suite accepts.
vc_usage_common() {
    cat <<EOF
  --manifest <file>  Stream manifest, default \$CLIP_DIR/conformance_manifest.txt, else the public-vector manifest; the LAVA definitions pass the iris pack manifest
  --clip-dir <dir>  Directory with the clips and reference MD5 files
  --clips-tar <file>  Clip archive extracted under the run directory (lab clip pack, LAVA default video_clips_iris.tar.gz)
  --codecs <list>  Comma list of AVC,HEVC,VP9,AV1 that must each execute a stream, default auto (every codec with a runnable stream)
  --app <file>  iris_v4l2_test binary, otherwise the installed one
  --app-dir <dir>  Directory with a staged iris_v4l2_test, used when none is installed
  --timeout <s>  Per-stream decode timeout, default 60
  --success-re <re>  Success marker of the app log, default SUCCESS
  --last-re <re>  Marker the app log must hold for the LAST-flagged capture buffer / EOS, default unset (not asserted)
  --max-streams <n>  Run at most n streams, 0 for all
  --codec-device <sysfs dir>  Codec device, default the one bound iris or venus device
  --keep-output <0|1>  Keep decoded YUV of passing streams, default 0
EOF
}

# vc_usage_variants: print the drain-variant options, which only the
# functional suite runs (the other suites always decode with the eos drain).
vc_usage_variants() {
    cat <<EOF
  --queued-drain-json <text>  JSON members, for example '"Key": "Value"', that make the app stop with input still queued
  --variants <list>  Drain variants eos,queued, default eos (queued needs --queued-drain-json)
EOF
}

# vc_parse_variant_option <option> <value>: take a drain-variant option.
# Returns 0 when it was one, 1 otherwise.
vc_parse_variant_option() {
    case "$1" in
        --queued-drain-json) VC_QUEUED_JSON="$2" ;;
        --variants) VC_VARIANTS="$2" ;;
        *) return 1 ;;
    esac
    return 0
}

# vc_need_value <option> <argument-count> <value>: finish FAIL when the
# option has no value.
vc_need_value() {
    if [ "$2" -lt 2 ] || [ -z "$3" ]; then
        test_result_finish FAIL "Missing value for $1"
    fi
    case "$3" in
        --*)
            test_result_finish FAIL "Missing value for $1 before option=$3"
            ;;
    esac
}

# vc_parse_option <option> <value>: take a common option. Returns 0 when it
# was one, 1 when the caller must handle it.
vc_parse_option() {
    case "$1" in
        --manifest) VC_MANIFEST="$2" ;;
        --clip-dir) VC_CLIP_DIR="$2" ;;
        --clips-tar) VC_CLIPS_TAR="$2" ;;
        --codecs) VC_CODECS="$2" ;;
        --app) VC_APP="$2" ;;
        --app-dir) VC_APP_DIR="$2" ;;
        --timeout) VC_TIMEOUT="$2" ;;
        --success-re) VC_SUCCESS_RE="$2" ;;
        --last-re) VC_LAST_RE="$2" ;;
        --max-streams) VC_MAX_STREAMS="$2" ;;
        --codec-device) VC_CODEC_DEVICE="$2" ;;
        --keep-output) VC_KEEP_OUTPUT="$2" ;;
        *) return 1 ;;
    esac
    return 0
}

# vc_is_uint <value> <min> <max>: 0 when a decimal integer within the bounds.
vc_is_uint() {
    printf '%s\n' "$1" | grep -Eq '^[0-9]{1,9}$' || return 1
    [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}

# vc_canon_codec <name>: print AVC, HEVC, VP9 or AV1, return 1 otherwise.
vc_canon_codec() {
    vcc_lower=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    case "$vcc_lower" in
        avc|h264|h.264) echo AVC ;;
        hevc|h265|h.265) echo HEVC ;;
        vp9|vp90) echo VP9 ;;
        av1|av01|av1f) echo AV1 ;;
        *) return 1 ;;
    esac
}

# vc_codec_fourcc <AVC|HEVC|VP9|AV1>: the V4L2 OUTPUT pixel formats, '|' separated.
vc_codec_fourcc() {
    case "$1" in
        AVC) echo "H264" ;;
        HEVC) echo "HEVC" ;;
        VP9) echo "VP90" ;;
        AV1) echo "AV1F|AV01" ;;
    esac
}

# vc_codec_ffmpeg <codec>: the FFmpeg decoder name.
vc_codec_ffmpeg() {
    case "$1" in
        AVC) echo h264 ;;
        HEVC) echo hevc ;;
        VP9) echo vp9 ;;
        AV1) echo av1 ;;
    esac
}

# vc_field <row> <n>: the n-th '|' separated field of a manifest row.
vc_field() {
    printf '%s\n' "$1" | cut -d'|' -f"$2"
}

# vc_nv12_frame_size <w> <h>: bytes of one NV12 frame.
vc_nv12_frame_size() {
    echo $(( $1 * $2 + (($1 + 1) / 2 * 2) * (($2 + 1) / 2) ))
}

# vc_i420_frame_size <w> <h>: bytes of one planar 4:2:0 frame.
vc_i420_frame_size() {
    echo $(( $1 * $2 + 2 * (($1 + 1) / 2) * (($2 + 1) / 2) ))
}

# vc_ref_hashes <md5 file>: the 32-hex hashes, lowercase, one per line.
vc_ref_hashes() {
    sed -n 's/^[[:space:]]*\([0-9a-fA-F]\{32\}\)\([^0-9a-fA-F].*\)\{0,1\}$/\1/p' "$1" | tr 'A-F' 'a-f'
}

# vc_file_frame_md5 <file> <frame-bytes>: one MD5 per frame of a raw file.
vc_file_frame_md5() {
    vcf_size=$(wc -c <"$1" | tr -d ' ')
    vcf_n=$((vcf_size / $2))
    vcf_i=0
    while [ "$vcf_i" -lt "$vcf_n" ]; do
        dd if="$1" bs="$2" skip="$vcf_i" count=1 2>/dev/null | md5sum | cut -d' ' -f1
        vcf_i=$((vcf_i + 1))
    done
}

# vc_planar_converter: print how NV12 output is repacked to planar I420
# frames, "python3" (the bundled nv12_planar_repack.py), "ffmpeg", or nothing
# with status 1 when neither is available.
vc_planar_converter() {
    if command -v python3 >/dev/null 2>&1 && [ -r "${TOOLS:-}/nv12_planar_repack.py" ]; then
        echo python3
    elif command -v "${VIDEO_FFMPEG:-ffmpeg}" >/dev/null 2>&1; then
        echo ffmpeg
    else
        return 1
    fi
}

# vc_nv12_to_i420 <nv12-in> <i420-out> <w> <h>: repack NV12 frames to I420
# with the converter vc_planar_converter selects. Returns 0 when written.
vc_nv12_to_i420() {
    case "$(vc_planar_converter)" in
        python3)
            python3 "$TOOLS/nv12_planar_repack.py" --width "$3" --height "$4" "$1" "$2" >/dev/null
            ;;
        ffmpeg)
            video_ffmpeg -nostdin -hide_banner -v error -y -f rawvideo -pix_fmt nv12 -s "${3}x${4}" \
                -i "$1" -pix_fmt yuv420p -f rawvideo "$2"
            ;;
        *) return 1 ;;
    esac
}

# vc_write_decoder_member <index> <clip> <codec> <w> <h> <output> <extra> <last>
# Print one TestCases member of the decoder JSON. <last> is 1 for the last
# member (no trailing comma). <extra> is an optional JSON member of the case.
vc_write_decoder_member() {
    printf '        {\n'
    printf '            "Name" : "Conformance Decoder Testcase %s",\n' "$1"
    printf '            "TestConfigs" : {\n'
    printf '                "Domain": "Decoder",\n'
    printf '                "InputPath": "%s",\n' "$2"
    printf '                "NumFrames": -1,\n'
    printf '                "CodecName": "%s",\n' "$3"
    printf '                "PixelFormat": "NV12",\n'
    printf '                "Width": %s,\n' "$4"
    printf '                "Height": %s,\n' "$5"
    printf '                "Outputpath": "%s",\n' "$6"
    if [ -n "$7" ]; then
        printf '                %s,\n' "$7"
    fi
    if [ "$3" = VP9 ]; then
        # The shipped VP9 decoder configs of Video_V4L2_Runner set it.
        printf '                "UseMinBufferCtrl": false,\n'
    fi
    printf '                "InputBufferCount": 16,\n'
    printf '                "OutputBufferCount": 16,\n'
    printf '                "MemoryType": "MMAP"\n'
    printf '            }\n'
    if [ "$8" = 1 ]; then
        printf '        }\n'
    else
        printf '        },\n'
    fi
}

# vc_stage_cfg <json> <mode> <instances> <clip> <codec> <w> <h> <output-prefix> <extra>
# Write a decoder JSON. <mode> is Sequential or Concurrent. Instance i writes
# <output-prefix>.<i>.yuv. A path with a quote or backslash is refused.
vc_stage_cfg() {
    case "$4$8" in
        *\"*|*\\*)
            log_fail "vc_stage_cfg: quote or backslash in a path, refusing $4 / $8"
            return 1
            ;;
    esac
    {
        printf '{\n    "ExecutionMode": "%s",\n    "TestCases": [\n' "$2"
        vcs_i=1
        while [ "$vcs_i" -le "$3" ]; do
            vcs_last=0
            if [ "$vcs_i" -eq "$3" ]; then
                vcs_last=1
            fi
            vc_write_decoder_member "$vcs_i" "$4" "$5" "$6" "$7" "$8.$vcs_i.yuv" "$9" "$vcs_last"
            vcs_i=$((vcs_i + 1))
        done
        printf '    ]\n}\n'
    } >"$1"
}

# vc_resolve_app: set VIDEO_APP, finish SKIP or FAIL otherwise.
vc_resolve_app() {
    vra_status=0
    if [ -n "$VC_APP" ]; then
        VIDEO_APP=$(test_resolve_executable iris_v4l2_test "$VC_APP") || vra_status=$?
    else
        VIDEO_APP=$(test_resolve_executable iris_v4l2_test) || vra_status=$?
        if [ "$vra_status" -eq 1 ] && [ -n "$VC_APP_DIR" ] && [ -f "$VC_APP_DIR/iris_v4l2_test" ]; then
            vra_status=0
            VIDEO_APP=$(test_resolve_executable iris_v4l2_test "$VC_APP_DIR/iris_v4l2_test") || vra_status=$?
        fi
    fi
    case "$vra_status" in
        0) ;;
        1)
            test_result_finish SKIP "iris_v4l2_test is not installed and no staged copy is in ${VC_APP_DIR:-an --app-dir}, provide --app or --app-dir"
            ;;
        *)
            test_result_finish FAIL "Cannot use iris_v4l2_test=${VC_APP:-$VC_APP_DIR/iris_v4l2_test}, provide a readable executable"
            ;;
    esac
    export VIDEO_APP
}

# vc_cleanup: the suite changes no target state. Passing streams already
# removed their YUV, converted planar copies are dropped here.
vc_cleanup() {
    if [ -n "$VC_OUT_DIR" ] && [ -d "$VC_OUT_DIR" ]; then
        rm -f "${VC_OUT_DIR:?}"/*.i420 2>/dev/null || true
    fi
    return 0
}

# vc_on_signal: publish the result for HUP, INT and TERM.
vc_on_signal() {
    test_result_finish FAIL "interrupted by a signal while decoding conformance streams"
}

# vc_setup <testname>: validate common options, resolve the tools, the clips,
# the manifest and the codec device. Finishes SKIP or FAIL itself.
vc_setup() {
    vs_name="$1"
    if ! vc_is_uint "$VC_TIMEOUT" 1 3600; then
        test_result_finish FAIL "--timeout must be between 1 and 3600 seconds, got $VC_TIMEOUT"
    fi
    if ! vc_is_uint "$VC_MAX_STREAMS" 0 100000; then
        test_result_finish FAIL "--max-streams must be a non-negative integer, got $VC_MAX_STREAMS"
    fi
    case "$VC_KEEP_OUTPUT" in
        0|1) ;;
        *) test_result_finish FAIL "--keep-output must be 0 or 1, got $VC_KEEP_OUTPUT" ;;
    esac
    for vs_v in $(printf '%s' "$VC_VARIANTS" | tr ',' ' '); do
        case "$vs_v" in
            eos|queued) ;;
            *) test_result_finish FAIL "--variants takes eos and queued, got $vs_v" ;;
        esac
    done
    VC_WANT=""
    if [ "$VC_CODECS" != auto ]; then
        for vs_c in $(printf '%s' "$VC_CODECS" | tr ',' ' '); do
            vs_canon=$(vc_canon_codec "$vs_c") ||
                test_result_finish FAIL "--codecs takes AVC, HEVC, VP9 or AV1, got $vs_c"
            VC_WANT="$VC_WANT $vs_canon"
        done
    fi
    pkg_apply_runtime_dependency_policy
    if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr cut dd wc md5sum mktemp date uname mkdir cmp diff; then
        test_result_finish SKIP "Required shell tools remain unavailable after permitted dependency recovery"
    fi
    vc_resolve_app
    VC_OUT_DIR=$(test_create_run_directory "$PWD/results/$vs_name") ||
        test_result_finish FAIL "Cannot create results under CWD=$PWD"
    # shellcheck disable=SC2034 # read by test_result_finalize
    TEST_RESULT_CLEANUP=vc_cleanup
    trap vc_on_signal HUP INT TERM
    if [ -n "$VC_CLIPS_TAR" ]; then
        VC_CLIP_DIR=$(video_prepare_stream_dir "$VC_CLIPS_TAR" "$VC_OUT_DIR/clips") ||
            test_result_finish FAIL "Cannot extract clip archive --clips-tar=$VC_CLIPS_TAR"
    fi
    if [ -z "$VC_MANIFEST" ] && [ -n "$VC_CLIP_DIR" ] && [ -f "$VC_CLIP_DIR/conformance_manifest.txt" ]; then
        VC_MANIFEST="$VC_CLIP_DIR/conformance_manifest.txt"
    fi
    if [ -z "$VC_MANIFEST" ]; then
        VC_MANIFEST="$VC_DEFAULT_MANIFEST"
    fi
    if [ ! -r "$VC_MANIFEST" ]; then
        test_result_finish FAIL "Manifest $VC_MANIFEST is not readable"
    fi
    if [ -z "$VC_CLIP_DIR" ] || [ ! -d "$VC_CLIP_DIR" ]; then
        test_result_finish SKIP "Conformance clips ${VC_CLIP_DIR:-unset} are absent, provide --clip-dir or --clips-tar with the public vectors or the lab clip pack"
    fi
    VC_CLIP_DIR=$(cd "$VC_CLIP_DIR" && pwd -P)
    if [ -n "$VC_CODEC_DEVICE" ]; then
        VC_DEVICE="$VC_CODEC_DEVICE"
        if [ ! -d "$VC_DEVICE" ]; then
            test_result_finish FAIL "--codec-device $VC_DEVICE is not a directory"
        fi
    elif ! VC_DEVICE=$(video_codec_device 2>"$VC_OUT_DIR/codec-device.log"); then
        log_file_with_label VIDEO-CODEC "$VC_OUT_DIR/codec-device.log"
        test_result_finish SKIP "No unique driver-bound codec device owns a registered V4L2 node, load the iris or venus codec driver"
    fi
    log_file_with_label VIDEO-CODEC "$VC_OUT_DIR/codec-device.log"
    VC_NODES=$(video_device_nodes "$VC_DEVICE" 2>/dev/null || true)
    kernel_log_mark >/dev/null || test_result_finish SKIP "Conformance validation requires a readable kernel log"
    # Faults of an earlier run are reported, not attributed to these streams.
    if kernel_log_since 0 "$VC_OUT_DIR/dmesg-before.log" 2>/dev/null; then
        if kernel_log_filter_faults "$VC_OUT_DIR/dmesg-before.log" "$VC_FAULT_MODULES" >"$VC_OUT_DIR/dmesg-before.faults" 2>/dev/null &&
           [ -s "$VC_OUT_DIR/dmesg-before.faults" ]; then
            log_warn "Codec faults were already in the kernel log before this run, not attributed to a stream"
            log_file_with_label_escaped KERNEL-PRE "$VC_OUT_DIR/dmesg-before.faults" 20
        fi
    fi
    # Settle the wall clock once before the first measurement: boards without an
    # RTC step from 1970 at NTP sync. Durations use the monotonic clock.
    ensure_reasonable_clock || true
    wait_for_time_sync || true
    log_info "Test=$vs_name kernel=$(uname -r) arch=$(uname -m) app=$VIDEO_APP device=$VC_DEVICE nodes=$(printf '%s' "$VC_NODES" | tr '\n' ' ')"
    log_info "Selection manifest=$VC_MANIFEST clips=$VC_CLIP_DIR codecs=$VC_CODECS timeout=${VC_TIMEOUT}s variants=$VC_VARIANTS last-re=${VC_LAST_RE:-unset} artifacts=$VC_OUT_DIR"
}

# vc_decoder_supports <codec>: 0 when an OUTPUT format of the codec is listed
# by v4l2-ctl on a codec node (sets VC_CODEC_NODE), 1 when v4l2-ctl lists
# formats without it, 2 when that cannot be told (no v4l2-ctl or no node).
vc_decoder_supports() {
    command -v v4l2-ctl >/dev/null 2>&1 || return 2
    [ -n "$VC_NODES" ] || return 2
    vds_re=$(vc_codec_fourcc "$1")
    vds_listed=0
    for vds_node in $VC_NODES; do
        vds_out=$(v4l2-ctl -d "$vds_node" --list-formats-out 2>/dev/null) || continue
        vds_listed=1
        if printf '%s\n' "$vds_out" | grep -Eq "'($vds_re)'"; then
            VC_CODEC_NODE=$vds_node
            return 0
        fi
    done
    if [ "$vds_listed" -eq 1 ]; then
        return 1
    fi
    return 2
}

# vc_within_caps <codec> <w> <h>: 0 when the stream fits the decoder's
# VIDIOC_ENUM_FRAMESIZES range or the range is unknown, 1 when it exceeds the
# maximum, 2 when it is below the minimum. VC_REASON is set for 1 and 2.
vc_within_caps() {
    command -v v4l2-ctl >/dev/null 2>&1 || return 0
    [ -n "$VC_CODEC_NODE" ] || return 0
    vwc_fcc=$(vc_codec_fourcc "$1" | cut -d'|' -f1)
    vwc_out=$(v4l2-ctl -d "$VC_CODEC_NODE" --list-framesizes="$vwc_fcc" 2>/dev/null) || return 0
    vwc_rng=$(printf '%s\n' "$vwc_out" | sed -n \
        -e 's/.*Stepwise \([0-9]*\)x\([0-9]*\) - \([0-9]*\)x\([0-9]*\).*/\1 \2 \3 \4/p' \
        -e 's/.*Discrete \([0-9]*\)x\([0-9]*\).*/\1 \2 \1 \2/p' |
        awk 'NR == 1 || $1 < nw { nw = $1 } NR == 1 || $2 < nh { nh = $2 }
             $3 > mw { mw = $3 } $4 > mh { mh = $4 } END { if (NR) print nw, nh, mw, mh }')
    [ -n "$vwc_rng" ] || return 0
    # shellcheck disable=SC2086 # four numbers: min w, min h, max w, max h
    set -- "$1" "$2" "$3" $vwc_rng
    if [ "$2" -gt "$6" ] || [ "$3" -gt "$7" ]; then
        VC_REASON="stream ${2}x${3} exceeds VIDIOC_ENUM_FRAMESIZES maximum ${6}x${7} of $VC_CODEC_NODE for $1"
        return 1
    fi
    if [ "$2" -lt "$4" ] || [ "$3" -lt "$5" ]; then
        VC_REASON="stream ${2}x${3} is below VIDIOC_ENUM_FRAMESIZES minimum ${4}x${5} of $VC_CODEC_NODE for $1"
        return 2
    fi
    return 0
}

# vc_prepare_rows: parse the manifest, apply the codec filter and the clip,
# decoder and size checks. Runnable rows (clip|codec|w|h|frames|md5|fmt, the
# clip and md5 made absolute) go to $VC_OUT_DIR/rows.run; every skipped stream
# is recorded as SKIP with its reason, a malformed row as FAIL. Sets VC_ROWS.
vc_prepare_rows() {
    : >"$VC_OUT_DIR/rows.run"
    : >"$VC_OUT_DIR/rows.reject"
    vpr_line=0
    vpr_ran=0
    vpr_manifest_dir=$(cd "$(dirname "$VC_MANIFEST")" && pwd -P)
    grep -v '^[[:space:]]*\(#.*\)\{0,1\}$' "$VC_MANIFEST" >"$VC_OUT_DIR/manifest.rows" || true
    vpr_total=$(wc -l <"$VC_OUT_DIR/manifest.rows" | tr -d ' ')
    if [ "$vpr_total" -eq 0 ]; then
        test_result_finish FAIL "Manifest $VC_MANIFEST holds no stream row"
    fi
    while [ "$vpr_line" -lt "$vpr_total" ]; do
        vpr_line=$((vpr_line + 1))
        vpr_row=$(sed -n "${vpr_line}p" "$VC_OUT_DIR/manifest.rows")
        vpr_clip=$(vc_field "$vpr_row" 1 | tr -d ' ')
        vpr_codec_raw=$(vc_field "$vpr_row" 2 | tr -d ' ')
        vpr_size=$(vc_field "$vpr_row" 3 | tr -d ' ')
        vpr_frames=$(vc_field "$vpr_row" 4 | tr -d ' ')
        vpr_md5=$(vc_field "$vpr_row" 5 | tr -d ' ')
        vpr_fmt=$(vc_field "$vpr_row" 6 | tr -d ' ')
        vpr_md5=${vpr_md5:--}
        vpr_fmt=${vpr_fmt:-i420}
        if [ -z "$vpr_clip" ] || ! vpr_codec=$(vc_canon_codec "$vpr_codec_raw"); then
            test_result_record FAIL "Manifest row $vpr_line is malformed, codec=$vpr_codec_raw clip=$vpr_clip: $vpr_row"
            continue
        fi
        case "$vpr_fmt" in
            nv12|i420) ;;
            *)
                test_result_record FAIL "Manifest row $vpr_line ($vpr_clip) has md5 format $vpr_fmt, expected nv12 or i420"
                continue
                ;;
        esac
        case "$vpr_frames" in
            -|[0-9]*) ;;
            *)
                test_result_record FAIL "Manifest row $vpr_line ($vpr_clip) has frame count $vpr_frames, expected a number or -"
                continue
                ;;
        esac
        if [ "$VC_CODECS" != auto ]; then
            case " $VC_WANT " in
                *" $vpr_codec "*) ;;
                *) continue ;;
            esac
        fi
        if [ ! -s "$VC_CLIP_DIR/$vpr_clip" ]; then
            test_result_record SKIP "Stream $vpr_clip ($vpr_codec) is not in $VC_CLIP_DIR, provide the clip pack"
            continue
        fi
        # A reference md5 is looked up in the clip directory, then next to the
        # manifest, so a manifest can ship the references of a staged pack.
        vpr_md5_path=""
        if [ "$vpr_md5" != - ]; then
            if [ -s "$VC_CLIP_DIR/$vpr_md5" ]; then
                vpr_md5_path="$VC_CLIP_DIR/$vpr_md5"
            elif [ -s "$vpr_manifest_dir/$vpr_md5" ]; then
                vpr_md5_path="$vpr_manifest_dir/$vpr_md5"
            else
                test_result_record SKIP "Reference md5 $vpr_md5 of $vpr_clip is neither in $VC_CLIP_DIR nor beside $VC_MANIFEST"
                continue
            fi
        fi
        if [ "$vpr_size" = - ]; then
            vpr_size=""
            if command -v ffprobe >/dev/null 2>&1; then
                vpr_size=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=s=x:p=0 "$VC_CLIP_DIR/$vpr_clip" 2>/dev/null | head -n 1)
            fi
        fi
        if ! printf '%s\n' "$vpr_size" | grep -Eq '^[1-9][0-9]*x[1-9][0-9]*$'; then
            test_result_record SKIP "Stream $vpr_clip has no usable size (${vpr_size:-unset}), give WxH in the manifest or install ffprobe"
            continue
        fi
        vpr_w=${vpr_size%x*}
        vpr_h=${vpr_size#*x}
        vpr_sup=0
        vc_decoder_supports "$vpr_codec" || vpr_sup=$?
        if [ "$vpr_sup" -eq 1 ]; then
            test_result_record SKIP "No m2m decoder of $VC_DEVICE enumerates $vpr_codec ($(vc_codec_fourcc "$vpr_codec")) on OUTPUT, skipping $vpr_clip"
            continue
        fi
        vpr_cap=0
        vc_within_caps "$vpr_codec" "$vpr_w" "$vpr_h" || vpr_cap=$?
        if [ "$vpr_cap" -eq 1 ]; then
            test_result_record SKIP "Stream $vpr_clip: $VC_REASON"
            continue
        fi
        if [ "$vpr_cap" -eq 2 ]; then
            # Not a conformance case on this decoder: the functional suite runs
            # it as a negative case that must be rejected cleanly.
            log_info "Stream $vpr_clip: $VC_REASON, listed in rows.reject as an expected clean rejection"
            printf '%s|%s|%s|%s|%s|%s|%s\n' "$VC_CLIP_DIR/$vpr_clip" "$vpr_codec" "$vpr_w" "$vpr_h" "$vpr_frames" "$vpr_md5" "$vpr_fmt" >>"$VC_OUT_DIR/rows.reject"
            continue
        fi
        if [ "$vpr_md5" != - ] && [ "$vpr_fmt" = i420 ] && ! vc_planar_converter >/dev/null; then
            test_result_record SKIP "Stream $vpr_clip: reference $vpr_md5 hashes planar frames and neither python3 (with $TOOLS/nv12_planar_repack.py) nor FFmpeg is available to repack the NV12 output, give an nv12 reference"
            continue
        fi
        if [ "$vpr_md5" = - ] && ! { command -v "${VIDEO_FFMPEG:-ffmpeg}" >/dev/null 2>&1 && video_ffmpeg_has_decoder "$(vc_codec_ffmpeg "$vpr_codec")"; }; then
            test_result_record SKIP "Stream $vpr_clip has no reference md5 and no FFmpeg $(vc_codec_ffmpeg "$vpr_codec") decoder for a software reference"
            continue
        fi
        if [ "$VC_MAX_STREAMS" -gt 0 ] && [ "$vpr_ran" -ge "$VC_MAX_STREAMS" ]; then
            log_info "--max-streams=$VC_MAX_STREAMS reached, $vpr_clip and later rows are not run"
            break
        fi
        vpr_ran=$((vpr_ran + 1))
        if [ "$vpr_md5" != - ]; then
            vpr_md5="$vpr_md5_path"
        fi
        printf '%s|%s|%s|%s|%s|%s|%s\n' "$VC_CLIP_DIR/$vpr_clip" "$vpr_codec" "$vpr_w" "$vpr_h" "$vpr_frames" "$vpr_md5" "$vpr_fmt" >>"$VC_OUT_DIR/rows.run"
    done
    log_info "Runnable streams: $vpr_ran of $vpr_total manifest rows, list=$VC_OUT_DIR/rows.run"
    log_file_with_label ROWS "$VC_OUT_DIR/rows.run" 40
    # shellcheck disable=SC2034 # read by the suite runners
    VC_ROWS=$vpr_ran
    # shellcheck disable=SC2034 # read by the suite runners
    VC_REJECT_ROWS=$(wc -l <"$VC_OUT_DIR/rows.reject" | tr -d ' ')
    if [ "$VC_REJECT_ROWS" -gt 0 ]; then
        log_info "Streams below the decoder minimum size: $VC_REJECT_ROWS, list=$VC_OUT_DIR/rows.reject"
        log_file_with_label REJECT-ROWS "$VC_OUT_DIR/rows.reject" 40
    fi
}

# vc_md5_common_prefix <ref.md5> <out.md5>: print how many leading lines of
# the two hash lists are equal.
vc_md5_common_prefix() {
    awk 'NR == FNR { r[FNR] = $1; next } { if (FNR in r && r[FNR] == $1) n++; else exit } END { print n + 0 }' "$1" "$2"
}

# vc_count_or_noref: inside vc_verify_output, when no reference can be built.
# A wrong frame count is still a FAIL (1), otherwise 2 (no reference).
vc_count_or_noref() {
    if [ -n "$vvo_count_bad" ]; then
        VC_REASON="$vvo_count_bad (the written frames could not be compared: $VC_REASON)"
        return 1
    fi
    return 2
}

# vc_note_tool_stop <app.log> <instances>: after a frame-count FAIL, prepare
# VC_TOOL_NOTE when iris_v4l2_test itself may have ended the decode; the caller
# appends it only when the decode's kernel window holds no codec error
# (vc_append_tool_note). Its poll loop stops on the first
# POLLERR, and the V4L2 mem2mem poll returns EPOLLERR while both queues are
# momentarily empty, so the app writes a prefix of the stream and exits 0
# (quic/v4l-video-test-app issue 26). The FAIL stays: only the reason names
# the owner. Evidence: the app logged "poll error received" and fewer
# "last flag for drain arrived" lines (one per drained session) than decode
# instances.
vc_note_tool_stop() {
    case "$VC_REASON" in
        *"manifest expects"*) ;;
        *) return 0 ;;
    esac
    [ -r "$1" ] || return 0
    grep -q 'poll error received' "$1" 2>/dev/null || return 0
    vnts_last=$(grep -c 'last flag for drain arrived' "$1" 2>/dev/null || :)
    if [ "${vnts_last:-0}" -lt "$2" ]; then
        log_info "iris_v4l2_test logged 'poll error received' with $vnts_last of $2 drain LAST buffers in $1"
        VC_TOOL_NOTE="iris_v4l2_test stopped on a mem2mem POLLERR before the drain LAST buffer ($vnts_last of $2 LAST buffers logged) and no codec session or system error is in the kernel log window: the known tool defect https://github.com/quic/v4l-video-test-app/issues/26"
    fi
    return 0
}

# vc_append_tool_note <window-status>: append VC_TOOL_NOTE to VC_REASON when
# kernel_log_window_faults found the window clean (1). A codec error in the
# window (0) or an unreadable log (2) keeps the decoder wording.
vc_append_tool_note() {
    if [ -n "$VC_TOOL_NOTE" ] && [ "$1" -eq 1 ]; then
        VC_REASON="$VC_REASON; $VC_TOOL_NOTE"
    fi
    VC_TOOL_NOTE=""
}

# vc_verify_output <out.yuv> <row> <tag>: compare what the decoder wrote with
# the reference. 0 match, 1 mismatch, 2 no reference possible (VC_REASON set).
# Sets VC_FRAMES to the decoded frame count.
vc_verify_output() {
    vvo_out="$1"
    vvo_clip=$(vc_field "$2" 1)
    vvo_w=$(vc_field "$2" 3)
    vvo_h=$(vc_field "$2" 4)
    vvo_want=$(vc_field "$2" 5)
    vvo_md5=$(vc_field "$2" 6)
    vvo_fmt=$(vc_field "$2" 7)
    vvo_dir=$(dirname "$vvo_out")
    vvo_fs=$(vc_nv12_frame_size "$vvo_w" "$vvo_h")
    VC_FRAMES=""
    if [ ! -s "$vvo_out" ]; then
        VC_REASON="decoder wrote no output $vvo_out"
        return 1
    fi
    vvo_size=$(wc -c <"$vvo_out" | tr -d ' ')
    if [ $((vvo_size % vvo_fs)) -ne 0 ]; then
        VC_REASON="output of $vvo_size bytes is not a whole number of ${vvo_w}x${vvo_h} NV12 frames of $vvo_fs bytes"
        return 1
    fi
    VC_FRAMES=$((vvo_size / vvo_fs))
    vvo_count_bad=""
    if [ "$vvo_want" != - ] && [ "$VC_FRAMES" -ne "$vvo_want" ]; then
        vvo_count_bad="decoded $VC_FRAMES frames, manifest expects $vvo_want"
    fi
    if [ "$vvo_md5" = - ]; then
        video_framemd5 "$vvo_dir/$3.ref.framemd5" nv12 -1 -i "$vvo_clip" || {
            VC_REASON="the FFmpeg software reference decode of $vvo_clip failed${vvo_count_bad:+, also $vvo_count_bad}"
            return 1
        }
        video_framemd5_hashes "$vvo_dir/$3.ref.framemd5" >"$vvo_dir/$3.ref.md5"
        vc_file_frame_md5 "$vvo_out" "$vvo_fs" >"$vvo_dir/$3.out.md5"
        vvo_cmp_label="FFmpeg software decode"
    else
        vc_ref_hashes "$vvo_md5" >"$vvo_dir/$3.ref.md5"
        if [ ! -s "$vvo_dir/$3.ref.md5" ]; then
            VC_REASON="reference md5 file $vvo_md5 holds no 32-hex hash (malformed manifest input)${vvo_count_bad:+, also $vvo_count_bad}"
            return 1
        fi
        vvo_raw="$vvo_out"
        vvo_rfs=$vvo_fs
        vvo_conv=""
        if [ "$vvo_fmt" = i420 ]; then
            if ! vvo_conv=$(vc_planar_converter); then
                VC_REASON="reference $vvo_md5 hashes planar frames and neither python3 nor FFmpeg can repack the NV12 output"
                vc_count_or_noref; return $?
            fi
            vvo_raw="$vvo_dir/$3.i420"
            vc_nv12_to_i420 "$vvo_out" "$vvo_raw" "$vvo_w" "$vvo_h" 2>"$vvo_dir/$3.repack.err" || {
                log_file_with_label REPACK "$vvo_dir/$3.repack.err" 10
                VC_REASON="$vvo_conv could not repack the NV12 output to planar frames: $(tail -n 1 "$vvo_dir/$3.repack.err" 2>/dev/null)${vvo_count_bad:+, also $vvo_count_bad}"
                return 1
            }
            vvo_rfs=$(vc_i420_frame_size "$vvo_w" "$vvo_h")
        fi
        if [ "$(wc -l <"$vvo_dir/$3.ref.md5" | tr -d ' ')" -eq 1 ] && [ "$VC_FRAMES" -ne 1 ]; then
            md5sum "$vvo_raw" | cut -d' ' -f1 >"$vvo_dir/$3.out.md5"
            vvo_cmp_label="whole-output md5 of $vvo_md5${vvo_conv:+, NV12 repacked by $vvo_conv}"
        else
            vc_file_frame_md5 "$vvo_raw" "$vvo_rfs" >"$vvo_dir/$3.out.md5"
            vvo_cmp_label="per-frame md5 of $vvo_md5${vvo_conv:+, NV12 repacked by $vvo_conv}"
        fi
        if [ "$vvo_raw" != "$vvo_out" ]; then
            rm -f "$vvo_raw"
        fi
    fi
    log_info "[$3] reference=$vvo_cmp_label frames=$VC_FRAMES first-out=$(head -n 1 "$vvo_dir/$3.out.md5") first-ref=$(head -n 1 "$vvo_dir/$3.ref.md5")"
    vvo_nref=$(wc -l <"$vvo_dir/$3.ref.md5" | tr -d ' ')
    vvo_nout=$(wc -l <"$vvo_dir/$3.out.md5" | tr -d ' ')
    if [ -n "$vvo_count_bad" ]; then
        # Say whether the frames that were written are the right ones, so a
        # truncated decode and a corrupt one are told apart on the console.
        vvo_prefix=$(vc_md5_common_prefix "$vvo_dir/$3.ref.md5" "$vvo_dir/$3.out.md5")
        VC_REASON="$vvo_count_bad, the first $vvo_prefix of $vvo_nout decoded frame hashes equal the reference ($vvo_cmp_label)"
        return 1
    fi
    if [ "$vvo_nref" -ne "$vvo_nout" ]; then
        VC_REASON="$vvo_nout frame hashes decoded, the reference holds $vvo_nref ($vvo_cmp_label)"
        return 1
    fi
    if ! cmp -s "$vvo_dir/$3.ref.md5" "$vvo_dir/$3.out.md5"; then
        vvo_bad=$(diff "$vvo_dir/$3.ref.md5" "$vvo_dir/$3.out.md5" | sed -n 's/^[0-9,]*[acd]\([0-9]*\).*/\1/p' | head -n 1)
        VC_REASON="md5 mismatch against $vvo_cmp_label, first differing hash line ${vvo_bad:-1} of $vvo_nref, see $vvo_dir/$3.out.md5"
        return 1
    fi
    return 0
}

# vc_app_error_line <app-log>: print the first error line of an
# iris_v4l2_test log ("[E]", "Error", "failed"), else "no error line".
vc_app_error_line() {
    vael_l=$(grep -m 1 -E '\[E\]|[Ee]rror|[Ff]ailed' "$1" 2>/dev/null | cut -c1-200)
    printf '%s\n' "${vael_l:-no error line in $1}"
}

# vc_show_app_failure <tag> <app-log> <run-output>: print the command line and
# the tail of the app log and of the run output of a failed decode, so the
# app error is on the console and not only in files on the target.
vc_show_app_failure() {
    vsaf_cmd=$(grep -m 1 '^CMD=' "$2" 2>/dev/null)
    log_info "[$1] ${vsaf_cmd:-CMD line missing from $2}"
    log_file_tail_with_label "$1-APP" "$2" 30
    log_file_tail_with_label "$1-RUN-TAIL" "$3" 10
}

# vc_decode_reject <row> <tag>: decode a stream below the decoder's minimum
# frame size, which the driver must reject cleanly: the app ends within the
# timeout without a codec fault, and a later decode still works (the caller
# runs the conformance rows after it). A decode the driver accepts anyway is
# verified like a conformance row. Returns 0 for a clean rejection or a
# bit-exact decode, 1 for a hang, a fault or a wrong output, 2 when no
# reference is possible, with VC_REASON set.
vc_decode_reject() {
    vdr_rc=0
    vc_decode_one "$1" "$2" eos 1 || vdr_rc=$?
    case "$vdr_rc" in
        0)
            VC_REASON="decoded $VC_FRAMES frames bit-exact although below the advertised minimum"
            return 0
            ;;
        2)
            return 2
            ;;
    esac
    case "$VC_REASON" in
        *"hung past"*|*"fault logged"*|*"kernel log became unreadable"*|*"md5 mismatch"*|*"frame hashes decoded"*|*"decoded "*" frames, manifest expects"*|*"NV12 frames of"*)
            return 1
            ;;
    esac
    VC_REASON="rejected cleanly ($VC_REASON)"
    return 0
}

# vc_decode_one <row> <tag> <variant> [instances]
# Decode one stream (instances > 1 selects ExecutionMode Concurrent with one
# identical case per instance) and verify every output. Returns 0 PASS, 1 FAIL,
# 2 SKIP, with VC_REASON, VC_FPS (frames per second over the whole app run),
# VC_FRAMES and VC_ELAPSED_CS set. A passing stream's YUV is removed.
vc_decode_one() {
    vdo_row="$1"
    vdo_tag="$2"
    vdo_variant="$3"
    vdo_inst="${4:-1}"
    vdo_clip=$(vc_field "$vdo_row" 1)
    vdo_codec=$(vc_field "$vdo_row" 2)
    vdo_w=$(vc_field "$vdo_row" 3)
    vdo_h=$(vc_field "$vdo_row" 4)
    vdo_extra=""
    if [ "$vdo_variant" = queued ]; then
        vdo_extra=$VC_QUEUED_JSON
    fi
    vdo_mode=Sequential
    if [ "$vdo_inst" -gt 1 ]; then
        vdo_mode=Concurrent
    fi
    VC_REASON=""
    VC_TOOL_NOTE=""
    VC_FPS=""
    VC_FRAMES=""
    VC_ELAPSED_CS=0
    vdo_cfg="$VC_OUT_DIR/$vdo_tag.json"
    vdo_log="$VC_OUT_DIR/$vdo_tag.log"
    vc_stage_cfg "$vdo_cfg" "$vdo_mode" "$vdo_inst" "$vdo_clip" "$vdo_codec" "$vdo_w" "$vdo_h" \
        "$VC_OUT_DIR/$vdo_tag" "$vdo_extra" || {
        VC_REASON="cannot stage the decoder JSON"
        return 1
    }
    vdo_mark=$(kernel_log_mark) || {
        VC_REASON="kernel log mark failed before the decode"
        return 1
    }
    vdo_t0=$(get_monotonic_ms)
    vdo_rc=0
    video_run_once "$vdo_cfg" "$vdo_log" "$VC_TIMEOUT" "$VC_SUCCESS_RE" "${LOGLEVEL:-15}" </dev/null >"$VC_OUT_DIR/$vdo_tag.run.out" 2>&1 || vdo_rc=$?
    vdo_t1=$(get_monotonic_ms)
    VC_ELAPSED_CS=$(((vdo_t1 - vdo_t0) / 10))
    log_file_with_label "$vdo_tag-RUN" "$VC_OUT_DIR/$vdo_tag.run.out" 10
    vdo_verdict=0
    if [ "$vdo_rc" -ne 0 ]; then
        vc_show_app_failure "$vdo_tag" "$vdo_log" "$VC_OUT_DIR/$vdo_tag.run.out"
    fi
    if [ "$vdo_rc" -eq 124 ]; then
        VC_REASON="decode hung past the ${VC_TIMEOUT}s timeout"
        vdo_verdict=1
    elif [ "$vdo_rc" -ne 0 ]; then
        VC_REASON="iris_v4l2_test failed rc=$vdo_rc: $(vc_app_error_line "$vdo_log")"
        vdo_verdict=1
    elif [ -n "$VC_LAST_RE" ] && ! grep -Eq -- "$VC_LAST_RE" "$vdo_log"; then
        VC_REASON="app log has no LAST/EOS marker matching '$VC_LAST_RE'"
        vdo_verdict=1
    else
        vdo_i=1
        while [ "$vdo_i" -le "$vdo_inst" ]; do
            vdo_vrc=0
            vc_verify_output "$VC_OUT_DIR/$vdo_tag.$vdo_i.yuv" "$vdo_row" "$vdo_tag.$vdo_i" || vdo_vrc=$?
            if [ "$vdo_vrc" -ne 0 ]; then
                vc_note_tool_stop "$vdo_log" "$vdo_inst"
                if [ "$vdo_inst" -gt 1 ]; then
                    VC_REASON="instance $vdo_i: $VC_REASON"
                fi
                vdo_verdict=$vdo_vrc
                break
            fi
            vdo_i=$((vdo_i + 1))
        done
    fi
    if [ "$vdo_verdict" -ne 0 ] && [ "$vdo_rc" -eq 0 ]; then
        vc_show_app_failure "$vdo_tag" "$vdo_log" "$VC_OUT_DIR/$vdo_tag.run.out"
    fi
    if [ "$vdo_verdict" -eq 0 ] && [ "$VC_ELAPSED_CS" -gt 0 ]; then
        VC_FPS=$(awk -v f="$VC_FRAMES" -v n="$vdo_inst" -v cs="$VC_ELAPSED_CS" 'BEGIN { printf "%.2f", f * n * 100 / cs }')
    fi
    vdo_wstat=0
    kernel_log_window_faults "$vdo_mark" "$VC_OUT_DIR/$vdo_tag.kernel.log" "$VC_FAULT_MODULES" "$VC_CODEC_ERROR_RE" || vdo_wstat=$?
    vc_append_tool_note "$vdo_wstat"
    case "$vdo_wstat" in
        0)
            log_file_with_label_escaped KERNEL-FAULT "$VC_OUT_DIR/$vdo_tag.kernel.log.faults" 20
            VC_REASON="codec driver or firmware fault logged while decoding${VC_REASON:+, also $VC_REASON}"
            vdo_verdict=1
            ;;
        2)
            VC_REASON="kernel log became unreadable during the decode${VC_REASON:+, also $VC_REASON}"
            vdo_verdict=1
            ;;
    esac
    if [ "$vdo_verdict" -eq 0 ] && [ "$VC_KEEP_OUTPUT" != 1 ]; then
        rm -f "${VC_OUT_DIR:?}/$vdo_tag".*.yuv
    fi
    log_info "[$vdo_tag] variant=$vdo_variant instances=$vdo_inst rc=$vdo_rc elapsed=${VC_ELAPSED_CS}cs frames=${VC_FRAMES:-n/a} fps=${VC_FPS:-n/a} verdict=$vdo_verdict ${VC_REASON}"
    return "$vdo_verdict"
}

# vc_intervals_overlap <file>: the file holds "<start> <end>" lines, one
# per worker. Returns 0 when every interval shares a common instant (latest
# start strictly before earliest end), 1 otherwise, 2 for an unusable file.
# Prints the latest start and earliest end.
vc_intervals_overlap() {
    awk 'NF == 2 { n++; if (n == 1 || $1 + 0 > ls) ls = $1 + 0; if (n == 1 || $2 + 0 < ee) ee = $2 + 0 }
        END { if (n < 2) exit 2; print ls, ee; exit !(ls < ee) }' "$1"
}

# vc_decode_parallel <row> <tag> <workers>
# Start <workers> separate iris_v4l2_test processes on one stream behind a
# start gate (every worker reports ready and waits for the go file), collect
# every PID, wait for each and verify every output. Per-worker start and end
# times are printed and must share a common instant, otherwise the decodes
# ran one after another (FAIL). The window runs from the gate to the process
# exit, so it shows that the processes ran together; it does not show the
# driver's own session scheduling, which iris_v4l2_test does not log.
# Returns 0 when all are bit-exact, fault-free and overlapped, 1 on a failure,
# with VC_REASON set.
vc_decode_parallel() {
    vdp_row="$1"
    vdp_tag="$2"
    vdp_n="$3"
    vdp_clip=$(vc_field "$vdp_row" 1)
    vdp_codec=$(vc_field "$vdp_row" 2)
    vdp_w=$(vc_field "$vdp_row" 3)
    vdp_h=$(vc_field "$vdp_row" 4)
    VC_REASON=""
    VC_TOOL_NOTE=""
    vdp_gate="$VC_OUT_DIR/$vdp_tag.gate"
    rm -rf "$vdp_gate"
    mkdir -p "$vdp_gate" || {
        VC_REASON="cannot create the start gate $vdp_gate"
        return 1
    }
    vdp_mark=$(kernel_log_mark) || {
        VC_REASON="kernel log mark failed before the parallel decode"
        return 1
    }
    vdp_pids=""
    vdp_i=1
    while [ "$vdp_i" -le "$vdp_n" ]; do
        vc_stage_cfg "$VC_OUT_DIR/$vdp_tag$vdp_i.json" Sequential 1 "$vdp_clip" "$vdp_codec" "$vdp_w" "$vdp_h" \
            "$VC_OUT_DIR/$vdp_tag$vdp_i" "" || {
            VC_REASON="cannot stage the decoder JSON of worker $vdp_i"
            return 1
        }
        (
            vdp_rc=0
            : >"$vdp_gate/ready.$vdp_i"
            vdp_wait=0
            while [ ! -e "$vdp_gate/go" ] && [ "$vdp_wait" -lt 600 ]; do
                sleep 0.1 2>/dev/null || sleep 1
                vdp_wait=$((vdp_wait + 1))
            done
            monotonic_ms_now
            vdp_s=$MONOTONIC_MS
            video_run_once "$VC_OUT_DIR/$vdp_tag$vdp_i.json" "$VC_OUT_DIR/$vdp_tag$vdp_i.log" "$VC_TIMEOUT" \
                "$VC_SUCCESS_RE" "${LOGLEVEL:-15}" </dev/null >"$VC_OUT_DIR/$vdp_tag$vdp_i.run.out" 2>&1 || vdp_rc=$?
            monotonic_ms_now
            vdp_e=$MONOTONIC_MS
            echo "$vdp_s $vdp_e" >"$vdp_gate/span.$vdp_i"
            echo "$vdp_rc" >"$VC_OUT_DIR/$vdp_tag$vdp_i.rc"
        ) &
        vdp_pids="$vdp_pids $!"
        vdp_i=$((vdp_i + 1))
    done
    log_info "[$vdp_tag] staged $vdp_n parallel iris_v4l2_test workers pids:$vdp_pids, waiting for all to be ready"
    vdp_wait=0
    while [ "$(find "$vdp_gate" -name 'ready.*' 2>/dev/null | wc -l | tr -d ' ')" -lt "$vdp_n" ] && [ "$vdp_wait" -lt 300 ]; do
        sleep 0.1 2>/dev/null || sleep 1
        vdp_wait=$((vdp_wait + 1))
    done
    : >"$vdp_gate/go"
    log_info "[$vdp_tag] start gate released, ready=$(find "$vdp_gate" -name 'ready.*' | wc -l | tr -d ' ') of $vdp_n"
    vdp_i=1
    for vdp_pid in $vdp_pids; do
        wait "$vdp_pid" || log_warn "[$vdp_tag] worker $vdp_i (pid $vdp_pid) subshell exit nonzero"
        vdp_i=$((vdp_i + 1))
    done
    vdp_bad=0
    vdp_i=1
    : >"$vdp_gate/spans"
    while [ "$vdp_i" -le "$vdp_n" ]; do
        vdp_rc=$(cat "$VC_OUT_DIR/$vdp_tag$vdp_i.rc" 2>/dev/null || echo missing)
        if [ -s "$vdp_gate/span.$vdp_i" ]; then
            cat "$vdp_gate/span.$vdp_i" >>"$vdp_gate/spans"
            log_info "[$vdp_tag$vdp_i] worker $vdp_i start/end monotonic ms: $(cat "$vdp_gate/span.$vdp_i") rc=$vdp_rc"
        fi
        if [ "$vdp_rc" != 0 ]; then
            log_file_with_label "$vdp_tag$vdp_i-RUN" "$VC_OUT_DIR/$vdp_tag$vdp_i.run.out" 10
            vc_show_app_failure "$vdp_tag$vdp_i" "$VC_OUT_DIR/$vdp_tag$vdp_i.log" "$VC_OUT_DIR/$vdp_tag$vdp_i.run.out"
            VC_REASON="worker $vdp_i of $vdp_n failed rc=$vdp_rc (124 is a hang past ${VC_TIMEOUT}s): $(vc_app_error_line "$VC_OUT_DIR/$vdp_tag$vdp_i.log")"
            vdp_bad=1
            break
        fi
        vdp_vrc=0
        vc_verify_output "$VC_OUT_DIR/$vdp_tag$vdp_i.1.yuv" "$vdp_row" "$vdp_tag$vdp_i" || vdp_vrc=$?
        if [ "$vdp_vrc" -ne 0 ]; then
            vc_note_tool_stop "$VC_OUT_DIR/$vdp_tag$vdp_i.log" 1
            VC_REASON="worker $vdp_i of $vdp_n: $VC_REASON"
            vdp_bad=1
            break
        fi
        log_info "[$vdp_tag$vdp_i] worker $vdp_i of $vdp_n decoded $VC_FRAMES frames bit-exact"
        vdp_i=$((vdp_i + 1))
    done
    vdp_wstat=0
    kernel_log_window_faults "$vdp_mark" "$VC_OUT_DIR/$vdp_tag.kernel.log" "$VC_FAULT_MODULES" "$VC_CODEC_ERROR_RE" || vdp_wstat=$?
    vc_append_tool_note "$vdp_wstat"
    if [ "$vdp_wstat" -eq 0 ]; then
        log_file_with_label_escaped KERNEL-FAULT "$VC_OUT_DIR/$vdp_tag.kernel.log.faults" 20
        VC_REASON="codec driver or firmware fault logged during the parallel decode${VC_REASON:+, also $VC_REASON}"
        vdp_bad=1
    elif [ "$vdp_wstat" -eq 2 ]; then
        VC_REASON="kernel log became unreadable during the parallel decode${VC_REASON:+, also $VC_REASON}"
        vdp_bad=1
    fi
    if [ "$vdp_bad" -eq 0 ]; then
        vdp_ov=0
        vdp_span=$(vc_intervals_overlap "$vdp_gate/spans") || vdp_ov=$?
        log_info "[$vdp_tag] overlap check latest-start/earliest-end ms: ${vdp_span:-n/a} verdict=$vdp_ov (0 overlapped)"
        if [ "$vdp_ov" -ne 0 ]; then
            VC_REASON="the $vdp_n workers decoded correctly but their run intervals share no common instant although the gate released them together (latest start/earliest end ms: ${vdp_span:-n/a}): the decode sessions ran one after another"
            vdp_bad=1
        fi
    fi
    if [ "$vdp_bad" -eq 0 ] && [ "$VC_KEEP_OUTPUT" != 1 ]; then
        rm -f "${VC_OUT_DIR:?}/$vdp_tag"*.yuv
    fi
    return "$vdp_bad"
}

# vc_app_proc_count: number of running processes whose name is the decoder app.
vc_app_proc_count() {
    vap_n=0
    for vap_f in /proc/[0-9]*/comm; do
        [ -r "$vap_f" ] || continue
        if [ "$(cat "$vap_f" 2>/dev/null)" = iris_v4l2_test ]; then
            vap_n=$((vap_n + 1))
        fi
    done
    echo "$vap_n"
}

# vc_kmemleak_count: scan kmemleak (debug build) and print the number of
# report lines naming the codec driver, or "-" when kmemleak is unavailable.
vc_kmemleak_count() {
    vkl_f=/sys/kernel/debug/kmemleak
    if [ ! -w "$vkl_f" ] || [ ! -r "$vkl_f" ]; then
        echo "-"
        return 0
    fi
    echo scan >"$vkl_f" 2>/dev/null || {
        echo "-"
        return 0
    }
    grep -Eci 'iris|venus|vidc' "$vkl_f" 2>/dev/null || true
}

# vc_variants_list: the requested drain variants that can run, one per line.
# queued needs --queued-drain-json, the JSON member that makes the app stop
# with input still queued.
vc_variants_list() {
    for vvl_v in $(printf '%s' "$VC_VARIANTS" | tr ',' ' '); do
        if [ "$vvl_v" = queued ] && [ -z "$VC_QUEUED_JSON" ]; then
            continue
        fi
        echo "$vvl_v"
    done
}

# vc_note_unrunnable_variants: record one SKIP for a requested drain variant
# that has no --queued-drain-json.
vc_note_unrunnable_variants() {
    case ",$VC_VARIANTS," in
        *,queued,*)
            if [ -z "$VC_QUEUED_JSON" ]; then
                test_result_record SKIP "Drain variant queued (stop with input still queued) needs --queued-drain-json with the app's JSON member, not run"
            fi
            ;;
    esac
}

# vc_codec_device_lost: return 0 when the codec device VC_DEVICE is gone or,
# when it was found without --device, no longer bound to a driver, so a
# crashed driver or firmware ends a multi-codec run with that reason; 1 when
# it is still usable.
vc_codec_device_lost() {
    [ ! -d "$VC_DEVICE" ] || { [ -z "$VC_CODEC_DEVICE" ] && [ ! -L "$VC_DEVICE/driver" ]; }
}

# vc_codec_gate <executed codecs>: record one SKIP per explicitly requested
# codec that executed no stream. The verdict then follows the executed streams,
# so their PASS records are kept.
vc_codec_gate() {
    if [ "$VC_CODECS" = auto ]; then
        return 0
    fi
    for vcg_c in $VC_WANT; do
        case " $1 " in
            *" $vcg_c "*) ;;
            *)
                test_result_record SKIP "Requested codec $vcg_c executed no stream, see the per-stream SKIP reasons above"
                ;;
        esac
    done
}

# vc_select_rows_per_codec <WxH>: print one runnable row per codec, in the
# order the codecs first appear: the first row of that size, else the row of
# that codec with the largest area. Returns 1 when there is no row.
vc_select_rows_per_codec() {
    awk -F'|' -v want="$1" '
        { c = $2; if (!(c in seen)) { seen[c] = 1; order[++n] = c }
          if (!(c in exact) && $3 "x" $4 == want) exact[c] = $0
          if (!(c in area) || $3 * $4 > area[c]) { area[c] = $3 * $4; big[c] = $0 } }
        END { for (i = 1; i <= n; i++) { c = order[i]; print ((c in exact) ? exact[c] : big[c]) }
              exit n ? 0 : 1 }' "$VC_OUT_DIR/rows.run"
}
