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
. "$TOOLS/lib_video_er.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video.sh"

TESTNAME="Video_V4L2_Encode_MultiSlice_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

APP=""
APP_DIR=""
CODECS="avc hevc"
RESOLUTIONS="320x240 1280x720"
FRAMES="30"
TIMEOUT="120"
PROFILES="avc:BASELINE avc:HIGH hevc:MAIN"
SLICES_TARGET="4"
SLICE_BYTES="1200"
SLICE_BYTES_SLACK="100"

usage() {
    cat <<EOF
Usage: $0 [options]
Validate multi-slice encoding (MAX_MB and MAX_BYTES modes) of the V4L2 encoder from the bitstream.
  --app <path>  iris_v4l2_test binary, otherwise the installed one
  --app-dir <dir>  Directory with a staged iris_v4l2_test, used when none is installed
  --codecs <list>  Space separated avc and/or hevc (default: $CODECS)
  --resolutions <list>  WxH list, for example "320x240 640x480 1280x720 1920x1080" (default: $RESOLUTIONS)
  --frames <n>  Frames per encode (default: $FRAMES)
  --timeout <s>  Per-encode deadline in seconds (default: $TIMEOUT)
  --profiles <list>  codec:profile entries (default: $PROFILES)
  --slices-target <n>  Target slices per frame, sets MaxMacroBlocksPerSlice=ceil(MBs/n) (default: $SLICES_TARGET)
  --slice-bytes <n>  MaxBytesPerSlice (default: $SLICE_BYTES)
  --slice-bytes-slack <n>  Allowed slice NAL header overhead in bytes (default: $SLICE_BYTES_SLACK)
EOF
}

cleanup_run() {
    if [ -n "${OUT_DIR:-}" ] && [ -n "${KEEP_YUV:-}" ] && [ "$KEEP_YUV" = 0 ]; then
        rm -f "$OUT_DIR"/*.yuv
    fi
}

on_signal() {
    cleanup_run
    test_result_finish FAIL "interrupted by signal, the encode series did not complete"
}
trap on_signal HUP INT TERM

parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ] || [ "$1" = -h ]; then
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
            --resolutions) RESOLUTIONS="$2" ;;
            --frames) FRAMES="$2" ;;
            --timeout) TIMEOUT="$2" ;;
            --profiles) PROFILES="$2" ;;
            --slices-target) SLICES_TARGET="$2" ;;
            --slice-bytes) SLICE_BYTES="$2" ;;
            --slice-bytes-slack) SLICE_BYTES_SLACK="$2" ;;
            *) test_result_finish FAIL "Unknown option=$1" ;;
        esac
        shift 2
    done
}

parse_args "$@"

for vn in "$SLICES_TARGET" "$SLICE_BYTES" "$SLICE_BYTES_SLACK"; do
    if ! printf '%s\n' "$vn" | grep -Eq '^[1-9][0-9]{0,5}$|^0$'; then
        test_result_finish FAIL "slice parameters must be numbers, got $vn"
    fi
done
if [ "$SLICES_TARGET" -lt 2 ] || [ "$SLICE_BYTES" -lt 200 ]; then
    test_result_finish FAIL "--slices-target must be >= 2 and --slice-bytes >= 200"
fi

for vc in $CODECS; do
    case "$vc" in
        avc|hevc) ;;
        *) test_result_finish FAIL "--codecs entry $vc is not avc or hevc" ;;
    esac
done
for vr in $RESOLUTIONS; do
    if ! printf '%s\n' "$vr" | grep -Eq '^[1-9][0-9]{1,4}x[1-9][0-9]{1,4}$'; then
        test_result_finish FAIL "--resolutions entry $vr is not WxH"
    fi
done
if ! printf '%s\n' "$FRAMES" | grep -Eq '^[1-9][0-9]{0,3}$' || [ "$FRAMES" -lt 12 ]; then
    test_result_finish FAIL "--frames must be 12..9999, got $FRAMES"
fi
if ! printf '%s\n' "$TIMEOUT" | grep -Eq '^[1-9][0-9]{0,3}$'; then
    test_result_finish FAIL "--timeout must be a positive number of seconds, got $TIMEOUT"
fi

if ! ver_prepare "$APP" "$APP_DIR"; then
    test_result_finish SKIP "$VER_WHY, provide --app or --app-dir"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create results under CWD=$PWD"
FFMPEG=$(ver_ffmpeg_bin)
KEEP_YUV=0
log_info "Test=$TESTNAME kernel=$(uname -r) arch=$(uname -m) app=$VIDEO_APP codecs=$CODECS resolutions=$RESOLUTIONS frames=$FRAMES ffmpeg=${FFMPEG:-none} artifacts=$OUT_DIR"

GOP=$((FRAMES * 4))

# run_case <tag> <codec> <profile> <w> <h> <mode mb|bytes> <node> <expected> <control-value>
# <expected> is the slices per frame for mb mode; for bytes mode 1 when the
# driver applies no slicing at that size, else 0 (size limit check).
run_case() {
    rc_tag=$1
    rc_codec=$2
    rc_w=$4
    rc_h=$5
    rc_mode=$6
    if ! rc_in=$(ver_input "$OUT_DIR" "$rc_w" "$rc_h" "$FRAMES"); then
        test_result_record FAIL "$rc_tag cannot generate the ${rc_w}x${rc_h} input"
        return
    fi
    rc_stat="$OUT_DIR/$rc_tag.ctrl"
    {
        ver_ctrl_json "$VER_NAME_SLICE_MODE" String "$(if [ "$rc_mode" = mb ]; then echo MAX_MB; else echo MAX_BYTES; fi)"
        if [ "$rc_mode" = mb ]; then
            ver_ctrl_json "$VER_NAME_SLICE_MB" Int "$9"
        else
            ver_ctrl_json "$VER_NAME_SLICE_BYTES" Int "$9"
        fi
    } >"$rc_stat"
    rc_bit="$OUT_DIR/$rc_tag.bit"
    rm -f "$rc_bit"
    ver_write_cfg "$OUT_DIR/$rc_tag.json" "$rc_codec" "$3" "$rc_w" "$rc_h" "$FRAMES" "$GOP" "$7" "$rc_in" "$rc_bit" "$rc_stat"
    rc_mark=$(kernel_log_mark) || rc_mark=""
    rc_enc=0
    ver_encode "$OUT_DIR/$rc_tag.json" "$OUT_DIR/$rc_tag.log" "$TIMEOUT" || rc_enc=$?
    case "$rc_enc" in
        0) ;;
        3)
            log_file_tail_with_label "ENC-$rc_tag" "$OUT_DIR/$rc_tag.log" 15
            test_result_record SKIP "$rc_tag iris_v4l2_test does not accept the slice controls ($VER_NAME_SLICE_MODE/$VER_NAME_SLICE_MB/$VER_NAME_SLICE_BYTES), see README to map the tool names"
            return
            ;;
        *)
            log_file_tail_with_label "ENC-$rc_tag" "$OUT_DIR/$rc_tag.log" 30
            test_result_record FAIL "$rc_tag encode failed with ${rc_mode} slice control $9 on $7 (first tool error $VER_APP_ERR, log $OUT_DIR/$rc_tag.log)"
            return
            ;;
    esac
    if [ ! -s "$rc_bit" ]; then
        log_file_tail_with_label "ENC-$rc_tag" "$OUT_DIR/$rc_tag.log" 30
        test_result_record FAIL "$rc_tag encode reported success but $rc_bit is empty or missing"
        return
    fi
    if ! ver_stream_stats "$rc_bit" "$rc_codec" "$OUT_DIR/$rc_tag.stats"; then
        log_file_with_label "STATS-$rc_tag" "$OUT_DIR/$rc_tag.stats" 20
        test_result_record FAIL "$rc_tag output is not a decodable Annex B $rc_codec stream (no frames found)"
        return
    fi
    log_file_with_label "STATS-$rc_tag" "$OUT_DIR/$rc_tag.stats" 20
    rc_nf=$(ver_stat "$OUT_DIR/$rc_tag.stats" frames)
    rc_smin=$(ver_stat "$OUT_DIR/$rc_tag.stats" slices_min)
    rc_smax=$(ver_stat "$OUT_DIR/$rc_tag.stats" slices_max)
    rc_big=$(ver_stat "$OUT_DIR/$rc_tag.stats" max_slice_bytes)
    rc_fmin=$(ver_stat "$OUT_DIR/$rc_tag.stats" frame_bytes_min)
    rc_ok=1
    for rc_v in "$rc_nf" "$rc_smin" "$rc_smax" "$rc_big" "$rc_fmin"; do
        case $rc_v in
            ''|*[!0-9]*)
                log_file_with_label "STATS-$rc_tag" "$OUT_DIR/$rc_tag.stats" 40
                test_result_record FAIL "$rc_tag stream stats are incomplete or not numeric (frames='$rc_nf' slices_min='$rc_smin' slices_max='$rc_smax' max_slice_bytes='$rc_big' frame_bytes_min='$rc_fmin'), see the stats dump above"
                return
                ;;
        esac
    done
    if [ "$rc_nf" != "$FRAMES" ]; then
        test_result_record FAIL "$rc_tag stream holds $rc_nf frames, expected $FRAMES"
        rc_ok=0
    fi
    if [ "$rc_mode" = mb ]; then
        # Expected slices per frame from ver_slice_expect (rule printed above).
        if [ "$rc_smin" != "$8" ] || [ "$rc_smax" != "$8" ]; then
            test_result_record FAIL "$rc_tag slices per frame min=$rc_smin max=$rc_smax, expected exactly $8 with MaxMacroBlocksPerSlice=$9 on every frame (rule in the EXPECT line above), per-frame list in the stats above"
            rc_ok=0
        fi
    elif [ "$8" = 1 ]; then
        # The driver applies no byte slicing at this size (EXPECT line above).
        if [ "$rc_smin" != 1 ] || [ "$rc_smax" != 1 ]; then
            test_result_record FAIL "$rc_tag slices per frame min=$rc_smin max=$rc_smax, expected a single slice: the driver does not slice ${rc_w}x${rc_h} (rule in the EXPECT line above)"
            rc_ok=0
        fi
    else
        rc_lim=$(($9 + SLICE_BYTES_SLACK))
        if [ "$rc_big" -gt "$rc_lim" ]; then
            test_result_record FAIL "$rc_tag largest slice NAL is $rc_big bytes, limit $9 plus $SLICE_BYTES_SLACK header slack = $rc_lim"
            rc_ok=0
        fi
        if [ "$rc_fmin" -gt "$rc_lim" ] && [ "$rc_smin" -lt 2 ]; then
            test_result_record FAIL "$rc_tag a frame of $rc_fmin bytes has a single slice although the limit is $9 bytes"
            rc_ok=0
        fi
    fi
    if [ -n "$FFMPEG" ]; then
        if ! ver_decode_check "$FFMPEG" "$rc_bit" "$rc_codec" "$OUT_DIR/$rc_tag.decode.log"; then
            log_file_tail_with_label "DECODE-$rc_tag" "$OUT_DIR/$rc_tag.decode.log" 20
            test_result_record FAIL "$rc_tag FFmpeg reports decode errors for the encoded stream"
            rc_ok=0
        fi
    else
        log_info "$rc_tag FFmpeg is not installed, the decode-clean check is not run"
    fi
    if [ -n "$rc_mark" ]; then
        rc_k=0
        ver_kernel_window "$rc_mark" "$OUT_DIR/$rc_tag.kernel.log" || rc_k=$?
        if [ "$rc_k" -eq 1 ]; then
            test_result_record FAIL "$rc_tag codec stack logged kernel faults during the encode, first: $VER_KFAULT"
            rc_ok=0
        fi
    fi
    if [ "$rc_ok" -eq 1 ]; then
        if [ "$rc_mode" = mb ]; then
            test_result_record PASS "$rc_tag $rc_codec ${rc_w}x${rc_h} MaxMB=$9: $rc_smin..$rc_smax slices on all $rc_nf frames, expected $8"
        else
            if [ "$8" = 1 ]; then
                test_result_record PASS "$rc_tag $rc_codec ${rc_w}x${rc_h} MaxBytes=$9: single slice per frame on all $rc_nf frames, as the driver applies no slicing at this size"
            else
                test_result_record PASS "$rc_tag $rc_codec ${rc_w}x${rc_h} MaxBytes=$9: largest slice $rc_big bytes <= $rc_lim, $rc_smin..$rc_smax slices per frame"
            fi
        fi
    fi
}

NODE_MB=$(ver_find_node "$(ver_cid slice-mode)" "$(ver_cid slice-mb)" | awk '{ print $1 }')
NODE_BY=$(ver_find_node "$(ver_cid slice-mode)" "$(ver_cid slice-bytes)" | awk '{ print $1 }')
log_info "Encoder node with slice mode+max MB control: ${NODE_MB:-none}; with slice mode+max bytes control: ${NODE_BY:-none}"
if [ -z "$NODE_MB" ] && [ -z "$NODE_BY" ]; then
    test_result_finish SKIP "No /dev/video encoder node answers VIDIOC_QUERYCTRL for V4L2_CID_MPEG_VIDEO_MULTI_SLICE_MODE with MAX_MB (0x9909dc) or MAX_BYTES (0x9909db), the active codec stack does not expose multi-slice"
fi

for entry in $PROFILES; do
    ecodec=${entry%%:*}
    eprof=${entry#*:}
    case " $CODECS " in
        *" $ecodec "*) ;;
        *) continue ;;
    esac
    for res in $RESOLUTIONS; do
        w=${res%x*}
        h=${res#*x}
        mbs=$(ver_mbs "$w" "$h")
        nmb=$(((mbs + SLICES_TARGET - 1) / SLICES_TARGET))
        if [ -n "$NODE_MB" ] && ! ver_ctrl_in_range "$NODE_MB" "$(ver_cid slice-mb)" "$nmb"; then
            test_result_record SKIP "${ecodec}_${eprof}_${res}_mb MaxMacroBlocksPerSlice=$nmb is outside the driver range $VER_RANGE on $NODE_MB"
        elif [ -n "$NODE_MB" ]; then
            ver_slice_expect "$ecodec" "$w" "$h" mb "$nmb"
            exp=$VER_SLICE_EXP
            log_info "[EXPECT-${ecodec}_${eprof}_${res}_mb] MaxMacroBlocksPerSlice=$nmb: $exp slices per frame ($VER_SLICE_RULE)"
            run_case "${ecodec}_${eprof}_${res}_mb" "$ecodec" "$eprof" "$w" "$h" mb "$NODE_MB" "$exp" "$nmb"
        else
            test_result_record SKIP "${ecodec}_${eprof}_${res}_mb no node exposes MAX_MB multi-slice"
        fi
        if [ -n "$NODE_BY" ] && ! ver_ctrl_in_range "$NODE_BY" "$(ver_cid slice-bytes)" "$SLICE_BYTES"; then
            test_result_record SKIP "${ecodec}_${eprof}_${res}_bytes MaxBytesPerSlice=$SLICE_BYTES is outside the driver range $VER_RANGE on $NODE_BY"
        elif [ -n "$NODE_BY" ]; then
            ver_slice_expect "$ecodec" "$w" "$h" bytes
            log_info "[EXPECT-${ecodec}_${eprof}_${res}_bytes] MaxBytesPerSlice=$SLICE_BYTES: $VER_SLICE_RULE"
            run_case "${ecodec}_${eprof}_${res}_bytes" "$ecodec" "$eprof" "$w" "$h" bytes "$NODE_BY" "$VER_SLICE_EXP" "$SLICE_BYTES"
        else
            test_result_record SKIP "${ecodec}_${eprof}_${res}_bytes no node exposes MAX_BYTES multi-slice"
        fi
    done
done
rm -f "$OUT_DIR"/in_*.yuv
if [ "$TEST_RESULT_PASS_COUNT" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "No multi-slice case ran: ${TEST_RESULT_FIRST_SKIP:-no codec/profile selected}"
fi
test_result_finish
