#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Shared helpers of the Video_V4L2_Decode_*Seek suites. The suites drive the
# DynamicCommands RandomSeek and IDRSeek of iris_v4l2_test (stop and restart of
# the OUTPUT queue) and judge the decoded frames against a plain decode of the
# same stream by per-frame MD5. Needs functestlib.sh, lib_video.sh and the
# caller's TESTNAME, OUT_DIR and VIDEO_APP.

VSEEK_TOOL="${TOOLS:-.}/video_seek_tool.py"
VSEEK_FAULT_MODULES='iris|venus|vidc|v4l2|videobuf|vb2'
VSEEK_PIDS=""

# vseek_defaults: option defaults, the same as the YAML params.
vseek_defaults() {
    APP=""
    APP_DIR=""
    STREAMS=""
    CODECS="h264 hevc vp9 av1"
    AV1_CLIP=""
    SEEK_COUNT=20
    SEED=""
    TIMEOUT=120
    GEN_FRAMES=150
    GOP=15
    ITERATIONS=3
    WORKERS=2
    SAMPLES=5
    MAX_SEEK_OVERHEAD_MS=""
}

vseek_usage() {
    cat <<USAGE
Usage: $0 [options]
  --app PATH           iris_v4l2_test (default: installed one)
  --app-dir DIR        staged iris_v4l2_test directory, used when none is installed
  --streams PATH       video_clips_iris directory or tar archive (VP9 and fallback clips)
  --codecs LIST        subset of "h264 hevc vp9 av1" (default all)
  --av1-clip FILE      AV1 IVF clip with periodic key frames (av1 is skipped without)
  --seek-count N       seeks per stream (default 20)
  --seed N             seed of the seek positions and IDR targets (default: random,
                       always logged), iris_v4l2_test picks RandomSeek targets itself
  --timeout S          bound of one app run (default 120)
  --gen-frames N       frames of the on-device encoded AVC/HEVC stream (default 150)
  --gop N              key frame interval of that encode (default 15)
  --iterations N       stability cycles (default 3)
  --workers N          concurrent instances (default 2)
  --samples N          KPI samples (default 5)
  --max-seek-overhead-ms MS  optional KPI goal on the median seek overhead
USAGE
}

vseek_need_value() {
    case "$2" in
        ''|*[!0-9]*)
            test_result_finish FAIL "$1 needs a positive integer, got '$2'"
            ;;
    esac
    [ "$2" -gt 0 ] || test_result_finish FAIL "$1 needs a positive integer, got '$2'"
}

# shellcheck disable=SC2034 # The options are read by the calling run.sh.
vseek_parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -h|--help)
                vseek_usage
                exit 0
                ;;
            --app|--app-dir|--streams|--codecs|--av1-clip|--seek-count|--seed|--timeout|--gen-frames|--gop|--iterations|--workers|--samples|--max-seek-overhead-ms)
                [ "$#" -ge 2 ] || test_result_finish FAIL "Option $1 needs a value"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        case "$1" in
            --app) APP="$2" ;;
            --app-dir) APP_DIR="$2" ;;
            --streams) STREAMS="$2" ;;
            --codecs) CODECS="$2" ;;
            --av1-clip) AV1_CLIP="$2" ;;
            --seek-count) vseek_need_value "$1" "$2"; SEEK_COUNT="$2" ;;
            --seed) vseek_need_value "$1" "$2"; SEED="$2" ;;
            --timeout) vseek_need_value "$1" "$2"; TIMEOUT="$2" ;;
            --gen-frames) vseek_need_value "$1" "$2"; GEN_FRAMES="$2" ;;
            --gop) vseek_need_value "$1" "$2"; GOP="$2" ;;
            --iterations) vseek_need_value "$1" "$2"; ITERATIONS="$2" ;;
            --workers) vseek_need_value "$1" "$2"; WORKERS="$2" ;;
            --samples) vseek_need_value "$1" "$2"; SAMPLES="$2" ;;
            --max-seek-overhead-ms) vseek_need_value "$1" "$2"; MAX_SEEK_OVERHEAD_MS="$2" ;;
        esac
        shift 2
    done
    for vs_codec in $CODECS; do
        case "$vs_codec" in
            h264|hevc|vp9|av1) ;;
            *) test_result_finish FAIL "Unsupported codec '$vs_codec' in --codecs, use h264 hevc vp9 av1" ;;
        esac
    done
    if [ -z "$SEED" ]; then
        SEED=$(( $(get_monotonic_ms) % 100000 + 1 ))
    fi
}

# vseek_drop <file-name>: remove a file of the current codec directory.
vseek_drop() {
    rm -f "${VS_DIR:?}/$1"
}

vseek_cleanup() {
    bounded_timeout_cancel || true
    for vs_pid in $VSEEK_PIDS; do
        kill "$vs_pid" 2>/dev/null || true
    done
    VSEEK_PIDS=""
    if [ -n "${OUT_DIR:-}" ] && [ -d "$OUT_DIR" ]; then
        find "$OUT_DIR" -name '*.yuv' -type f -exec rm -f {} + 2>/dev/null || true
    fi
    return 0
}

vseek_interrupted() {
    log_fail "interrupted by signal"
    test_result_finalize FAIL "interrupted"
    exit 1
}

# vseek_setup: resolve the app, gate on the seek commands, extract the clips.
# Finishes with SKIP or FAIL by itself.
vseek_setup() {
    pkg_apply_runtime_dependency_policy
    if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat awk grep sed tr uname mkdir mktemp wc tar md5sum python3 find sort; then
        test_result_finish SKIP "Required tools remain unavailable after permitted dependency recovery"
    fi
    vs_status=0
    if [ -n "$APP" ]; then
        VIDEO_APP=$(test_resolve_executable iris_v4l2_test "$APP") || vs_status=$?
    else
        VIDEO_APP=$(test_resolve_executable iris_v4l2_test) || vs_status=$?
        if [ "$vs_status" -eq 1 ] && [ -n "$APP_DIR" ] && [ -f "$APP_DIR/iris_v4l2_test" ]; then
            vs_status=0
            VIDEO_APP=$(test_resolve_executable iris_v4l2_test "$APP_DIR/iris_v4l2_test") || vs_status=$?
        fi
    fi
    case "$vs_status" in
        0) ;;
        1) test_result_finish SKIP "iris_v4l2_test is not installed and no staged copy is in ${APP_DIR:-an --app-dir}, provide --app or --app-dir" ;;
        *) test_result_finish FAIL "Cannot use iris_v4l2_test=${APP:-$APP_DIR/iris_v4l2_test}, provide a readable executable" ;;
    esac
    export VIDEO_APP
    OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
        test_result_finish FAIL "Cannot create results under CWD=$PWD"
    log_info "Test=$TESTNAME kernel=$(uname -r) arch=$(uname -m) app=$VIDEO_APP md5=$(md5sum "$VIDEO_APP" | cut -d' ' -f1) artifacts=$OUT_DIR"
    log_info "Selection codecs=[$CODECS] seek-count=$SEEK_COUNT seed=$SEED timeout=${TIMEOUT}s gen-frames=$GEN_FRAMES gop=$GOP"
    if ! grep -aq RandomSeek "$VIDEO_APP" || ! grep -aq IDRSeek "$VIDEO_APP"; then
        test_result_finish SKIP "$VIDEO_APP has no RandomSeek/IDRSeek DynamicCommands, provide an iris_v4l2_test that implements them"
    fi
    log_info "App advertises RandomSeek and IDRSeek"
    # Seed the wall clock and let time sync settle before the first timed
    # decode; the durations themselves are monotonic.
    ensure_reasonable_clock || true
    wait_for_time_sync || true
    VS_CLIPS=""
    if [ -n "$STREAMS" ]; then
        VS_CLIPS=$(video_prepare_stream_dir "$STREAMS" "$OUT_DIR/clips") ||
            test_result_finish FAIL "Cannot use reference clips --streams=$STREAMS, provide a readable clip directory or tar archive"
    fi
    VS_CFGDIR="$TOOLS/../suites/Multimedia/Video/Video_V4L2_Runner"
    VS_MARK=$(kernel_log_mark) || test_result_finish SKIP "Seek validation requires a readable kernel log"
}

# vseek_codec_enumerated <codec>: 0 enumerated or not checkable, 1 absent.
vseek_codec_enumerated() {
    command -v v4l2-ctl >/dev/null 2>&1 || return 0
    case "$1" in
        h264) vs_fcc=H264 ;;
        hevc) vs_fcc=HEVC ;;
        vp9) vs_fcc=VP90 ;;
        av1) vs_fcc=AV1F ;;
    esac
    vs_any=0
    for vs_node in /dev/video*; do
        [ -e "$vs_node" ] || continue
        vs_fmts=$(v4l2-ctl -d "$vs_node" --list-formats-out 2>/dev/null) || continue
        if printf '%s\n' "$vs_fmts" | grep -q "'$vs_fcc'"; then
            return 0
        fi
        if printf '%s\n' "$vs_fmts" | grep -q "^[[:space:]]*\\[[0-9]*\\]:"; then
            vs_any=1
        fi
    done
    # No node answered with a format list: the check is not possible.
    [ "$vs_any" -eq 0 ]
}

# vseek_prepare_codec <codec>
# Sets VS_DIR VS_STREAM VS_FRAMES VS_IDR VS_BASECFG VS_W VS_H VS_SRC VS_NAME
# VS_INFLIGHT VS_FSIZE (decoded frame bytes, 0 when the size is unknown).
# Returns 0 ready, 1 SKIP with VS_SKIP set.
# shellcheck disable=SC2034 # VS_SKIP and VS_SRC are read by the calling run.sh.
vseek_prepare_codec() {
    vp_codec="$1"
    VS_DIR="$OUT_DIR/$vp_codec${VS_SLOT:+-$VS_SLOT}"
    mkdir -p "$VS_DIR" || { VS_SKIP="cannot create $VS_DIR"; return 1; }
    VS_W=""
    VS_H=""
    VS_STREAM=""
    VS_SRC=""
    case "$vp_codec" in
        h264) VS_BASECFG="$VS_CFGDIR/base_h264Decoder.json"; VS_NAME=AVC; vp_enc=v4l2h264enc; vp_parse=h264parse; vp_caps="video/x-h264,stream-format=byte-stream,alignment=au" ;;
        hevc) VS_BASECFG="$VS_CFGDIR/base_h265Decoder.json"; VS_NAME=HEVC; vp_enc=v4l2h265enc; vp_parse=h265parse; vp_caps="video/x-h265,stream-format=byte-stream,alignment=au" ;;
        vp9) VS_BASECFG="$VS_CFGDIR/base_vp9Decoder.json"; VS_NAME=VP9 ;;
        av1) VS_BASECFG="$VS_CFGDIR/base_vp9Decoder.json"; VS_NAME=AV1 ;;
    esac
    if ! vseek_codec_enumerated "$vp_codec"; then
        VS_SKIP="codec $vp_codec is not enumerated on any V4L2 OUTPUT node"
        return 1
    fi
    case "$vp_codec" in
        h264|hevc)
            if command -v gst-launch-1.0 >/dev/null 2>&1 && gst-inspect-1.0 "$vp_enc" >/dev/null 2>&1; then
                vp_file="$VS_DIR/gen.$vp_codec"
                log_info "[$vp_codec] encoding $GEN_FRAMES frames 320x240 ball pattern with $vp_enc video_gop_size=$GOP"
                # shellcheck disable=SC2086 # Caps and element names carry no spaces.
                if run_with_timeout "$TIMEOUT" gst-launch-1.0 -q videotestsrc pattern=ball num-buffers="$GEN_FRAMES" ! \
                    video/x-raw,format=NV12,width=320,height=240,framerate=30/1 ! \
                    "$vp_enc" extra-controls="controls,video_gop_size=$GOP" ! "$vp_parse" ! $vp_caps ! \
                    filesink location="$vp_file" >"$VS_DIR/gen.log" 2>&1 && [ -s "$vp_file" ]; then
                    VS_STREAM=$vp_file
                    VS_SRC="encoded on device by $vp_enc"
                    VS_W=320
                    VS_H=240
                else
                    log_file_tail_with_label "GEN-$vp_codec" "$VS_DIR/gen.log" 15
                    log_warn "[$vp_codec] on-device encode failed, falling back to the bundled clip"
                fi
            fi
            if [ -z "$VS_STREAM" ]; then
                vp_in=$(video_extract_scalar InputPath "$VS_BASECFG" | head -n 1)
                if [ -n "$VS_CLIPS" ] && [ -s "$VS_CLIPS/$vp_in" ]; then
                    VS_STREAM="$VS_CLIPS/$vp_in"
                    VS_SRC="bundled clip $vp_in"
                else
                    VS_SKIP="no gst $vp_enc encoder and no bundled clip $vp_in, provide --streams"
                    return 1
                fi
            fi
            ;;
        vp9)
            vp_in=$(video_extract_scalar InputPath "$VS_BASECFG" | head -n 1)
            if [ -n "$VS_CLIPS" ] && [ -s "$VS_CLIPS/$vp_in" ]; then
                VS_STREAM="$VS_CLIPS/$vp_in"
                VS_SRC="bundled clip $vp_in"
            else
                VS_SKIP="clip $vp_in is missing, provide --streams with the video_clips_iris bundle"
                return 1
            fi
            ;;
        av1)
            if [ -n "$AV1_CLIP" ] && [ -s "$AV1_CLIP" ]; then
                VS_STREAM=$AV1_CLIP
                VS_SRC="user clip $AV1_CLIP"
            else
                VS_SKIP="no AV1 clip, the iris bundle has none, provide --av1-clip"
                return 1
            fi
            ;;
    esac
    if ! python3 "$VSEEK_TOOL" frames "$vp_codec" "$VS_STREAM" >"$VS_DIR/frames.txt" 2>&1; then
        log_file_with_label "FRAMES-$vp_codec" "$VS_DIR/frames.txt"
        VS_SKIP="cannot parse frames of $VS_STREAM"
        return 1
    fi
    VS_FRAMES=$(sed -n 's/^frames //p' "$VS_DIR/frames.txt")
    VS_IDR=$(sed -n 's/^idr //p' "$VS_DIR/frames.txt")
    vp_size=$(sed -n 's/^size //p' "$VS_DIR/frames.txt")
    if [ -n "$vp_size" ]; then
        VS_W=${vp_size% *}
        VS_H=${vp_size#* }
    fi
    # Input frames queued on the OUTPUT queue when a seek stops it are
    # dropped, so a restart is only visible for targets outside that window.
    VS_INFLIGHT=$(sed -n 's/.*"InputBufferCount"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$VS_BASECFG" | head -n 1)
    [ -n "$VS_INFLIGHT" ] || VS_INFLIGHT=16
    # The app writes the decoded NV12 frames without stride padding: a W*H
    # luma plane and a half-size interleaved chroma plane. The bundled AVC/HEVC
    # clips take W and H from the config.
    if [ -z "$VS_W" ]; then
        VS_W=$(sed -n 's/.*"Width"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$VS_BASECFG" | head -n 1)
        VS_H=$(sed -n 's/.*"Height"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$VS_BASECFG" | head -n 1)
    fi
    VS_FSIZE=0
    if [ -n "$VS_W" ] && [ -n "$VS_H" ]; then
        VS_FSIZE=$((VS_W * VS_H + 2 * ((VS_W + 1) / 2) * ((VS_H + 1) / 2)))
    fi
    log_info "[$vp_codec] stream=$VS_STREAM ($VS_SRC) frames=$VS_FRAMES key_frames=[$VS_IDR] size=${VS_W:-?}x${VS_H:-?} frame_bytes=$VS_FSIZE input_buffers_in_flight=$VS_INFLIGHT"
    if [ "$VS_FRAMES" -lt $((VS_INFLIGHT + 8)) ] || [ -z "$VS_IDR" ]; then
        VS_SKIP="stream $VS_STREAM has $VS_FRAMES frames and key frames [$VS_IDR], verifiable seeks need at least $((VS_INFLIGHT + 8)) frames ($VS_INFLIGHT input buffers in flight) and one key frame, provide a longer clip"
        return 1
    fi
    return 0
}

# vseek_stage <name> <plan-file or ""> <output-yuv>: write $VS_DIR/<name>.json
vseek_stage() {
    vst_extra=""
    [ -z "$VS_W" ] || vst_extra="--width $VS_W --height $VS_H"
    # shellcheck disable=SC2086 # vst_extra holds fixed option words.
    python3 "$VSEEK_TOOL" cfg "$VS_BASECFG" "$VS_DIR/$1.json" --input "$VS_STREAM" --output "$3" \
        --codec "$VS_NAME" ${2:+--plan "$2"} $vst_extra
}

# vseek_run <name>: run the app on $VS_DIR/<name>.json, sets VS_MS. Returns app status.
# shellcheck disable=SC2153 # VS_CODEC is set by the calling run.sh.
vseek_run() {
    log_info "[$VS_CODEC] run $1: $VIDEO_APP --config $VS_DIR/$1.json --loglevel ${LOGLEVEL:-15} (timeout ${TIMEOUT}s, log $VS_DIR/$1.log)"
    vr_start=$(get_monotonic_ms)
    vr_rc=0
    if ! video_run_once "$VS_DIR/$1.json" "$VS_DIR/$1.log" "$TIMEOUT" "${SUCCESS_RE:-SUCCESS}" "${LOGLEVEL:-15}" >"$VS_DIR/$1.run.out" 2>&1; then
        vr_rc=1
    fi
    VS_MS=$(($(get_monotonic_ms) - vr_start))
    log_file_tail_with_label "RUN-$VS_CODEC-$1" "$VS_DIR/$1.run.out" 6
    if [ "$vr_rc" -ne 0 ]; then
        log_file_tail_with_label "APP-$VS_CODEC-$1" "$VS_DIR/$1.log" 25
    fi
    return "$vr_rc"
}

# vseek_app_evidence <name>: print the app log lines that decide how a run
# ended (seeks, poll errors, drain LAST buffer, errors, exit status).
vseek_app_evidence() {
    grep -E 'seek from|Random seek to|poll error|last flag for drain|rror|[Ff]ail|Passed|END-RUN' \
        "$VS_DIR/$1.log" >"$VS_DIR/$1.evidence" 2>/dev/null || true
    log_file_tail_with_label "APP-$VS_CODEC-$1" "$VS_DIR/$1.evidence" 20
}

# vseek_baseline: plain decode of $VS_STREAM into $VS_DIR/base.yuv. It must
# cover every frame of the stream and end with the drain LAST buffer. Returns 1
# with VS_WHY set otherwise.
vseek_baseline() {
    VS_WHY=""
    if ! vseek_stage base "" "$VS_DIR/base.yuv"; then
        VS_WHY="cannot stage the plain decode config"
        return 1
    fi
    vseek_drop base.yuv
    if ! vseek_run base; then
        VS_WHY="app failed or hung (timeout ${TIMEOUT}s) after ${VS_MS}ms"
        return 1
    fi
    vb_bytes=0
    [ -f "$VS_DIR/base.yuv" ] && vb_bytes=$(wc -c <"$VS_DIR/base.yuv")
    log_info "[$VS_CODEC] baseline decode ${VS_MS}ms bytes=$vb_bytes expected=$((VS_FRAMES * VS_FSIZE)) md5=$(md5sum "$VS_DIR/base.yuv" 2>/dev/null | cut -d' ' -f1)"
    if [ "$vb_bytes" -eq 0 ]; then
        VS_WHY="the plain decode wrote no frames"
    elif [ "$VS_FSIZE" -gt 0 ] && [ "$vb_bytes" -ne $((VS_FRAMES * VS_FSIZE)) ]; then
        VS_WHY="the plain decode wrote $((vb_bytes / VS_FSIZE)) of $VS_FRAMES frames ($vb_bytes bytes, $VS_FSIZE per ${VS_W}x${VS_H} NV12 frame, $((vb_bytes % VS_FSIZE)) bytes left over)"
    elif ! grep -q 'last flag for drain arrived' "$VS_DIR/base.log"; then
        VS_WHY="the plain decode log has no drain LAST buffer (last flag for drain arrived), it did not reach end of stream"
    fi
    [ -n "$VS_WHY" ] || return 0
    if grep -q 'V4l2Driver: poll error received' "$VS_DIR/base.log"; then
        VS_WHY="$VS_WHY; the app stopped on 'poll error received' while streaming (iris_v4l2_test ends a decode on a transient mem2mem POLLERR)"
    fi
    vseek_app_evidence base
    return 1
}

# vseek_plan <name> <kind> <count> <seed>: write $VS_DIR/<name>.plan
vseek_plan() {
    python3 "$VSEEK_TOOL" plan --kind "$2" --count "$3" --seed "$4" --frames "$VS_FRAMES" --idr "$VS_IDR" \
        --inflight "$VS_INFLIGHT" >"$VS_DIR/$1.plan" &&
        log_info "[$VS_CODEC] plan $1 kind=$2 count=$3 seed=$4: $(tr '\n' ';' <"$VS_DIR/$1.plan" | cut -c1-400)"
}

# vseek_targets <plan>: print the IDR target frames of a plan
vseek_targets() {
    awk '$1 == "IDRSeek" { printf "%s ", $3 }' "$1"
}

# vseek_seek_case <name> <idr|random> <plan>: run and verify one plan.
# Returns 0 verified, 1 mismatch or app failure, with VS_WHY set.
# shellcheck disable=SC2034 # VS_PERFORMED is read by the calling run.sh.
vseek_seek_case() {
    vc_name=$1
    vc_kind=$2
    vc_plan=$3
    VS_WHY=""
    vc_seeks=$(awk 'END { print NR }' "$vc_plan")
    if ! vseek_stage "$vc_name" "$vc_plan" "$VS_DIR/$vc_name.yuv"; then
        VS_WHY="cannot stage the seek config"
        return 1
    fi
    vseek_drop "$vc_name.yuv"
    if ! vseek_run "$vc_name"; then
        VS_WHY="app failed or hung (timeout ${TIMEOUT}s) in $vc_name after ${VS_MS}ms"
        return 1
    fi
    if [ ! -s "$VS_DIR/$vc_name.yuv" ]; then
        VS_WHY="$vc_name wrote no decoded frames"
        return 1
    fi
    vc_rc=0
    python3 "$VSEEK_TOOL" check --mode "$vc_kind" --baseline "$VS_DIR/base.yuv" --out "$VS_DIR/$vc_name.yuv" \
        --frames "$VS_FRAMES" --idr "$VS_IDR" --issued "$vc_seeks" --targets "$(vseek_targets "$vc_plan")" \
        --log "$VS_DIR/$vc_name.log" --frame-size "$VS_FSIZE" \
        >"$VS_DIR/$vc_name.check" 2>&1 || vc_rc=$?
    log_file_with_label "CHECK-$VS_CODEC-$vc_name" "$VS_DIR/$vc_name.check" 20
    VS_PERFORMED=$(sed -n 's/^check: .* performed=\([0-9][0-9]*\).*/\1/p' "$VS_DIR/$vc_name.check" | head -n 1)
    vseek_drop "$vc_name.yuv"
    if [ "$vc_rc" -ne 0 ]; then
        vseek_app_evidence "$vc_name"
        VS_WHY=$(grep 'problem:' "$VS_DIR/$vc_name.check" | head -n 3 | tr '\n' ';')
        [ -n "$VS_WHY" ] || VS_WHY="frame check exit $vc_rc: $(grep '^check: ' "$VS_DIR/$vc_name.check" | tail -n 1)"
        return 1
    fi
    return 0
}

# vseek_kernel_gate <label>: record FAIL on codec faults since the mark.
vseek_kernel_gate() {
    vk_status=0
    kernel_log_window_faults "$VS_MARK" "$OUT_DIR/kernel-$1.log" "$VSEEK_FAULT_MODULES" || vk_status=$?
    case "$vk_status" in
        0)
            log_file_with_label_escaped KERNEL-FAULT "$OUT_DIR/kernel-$1.log.faults" 30
            test_result_record FAIL "$1: kernel faults of the codec stack were logged during the seeks"
            ;;
        2)
            test_result_record FAIL "$1: kernel evidence is unavailable"
            ;;
        *)
            test_result_record PASS "$1: no codec kernel faults in the window"
            ;;
    esac
}

# vseek_app_video_users <output-file>: write "<node> <pid> <comm>" of every
# process of the $VIDEO_APP command that still holds a /dev/video* node open.
# The /proc scan is bounded to 30 s. Returns 0 when one does, 1 when none,
# 2 when the scan did not finish (the tasks in uninterruptible sleep are then
# in <output-file>.blocked), 3 when the scan itself failed.
vseek_app_video_users() {
    vu_comm=$(basename "$VIDEO_APP")
    vu_rc=0
    run_with_bounded_timeout 30 python3 "$VSEEK_TOOL" users "$vu_comm" >"$1" 2>&1 || vu_rc=$?
    case "$vu_rc" in
        0|1) return "$vu_rc" ;;
        124|125) ;;
        *) return 3 ;;
    esac
    kernel_blocked_tasks "$1.blocked" || true
    return 2
}
