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

TESTNAME="Video_V4L2_Encode_IntraRefresh_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

APP=""
APP_DIR=""
CODECS="avc hevc"
RESOLUTIONS="320x240 1280x720"
FRAMES="30"
TIMEOUT="120"
PROFILES="avc:BASELINE hevc:MAIN"
IR_TYPES="auto"
IR_PERIOD="8"
MIN_PSNR="25"
TAIL_FROM=4

usage() {
    cat <<EOF
Usage: $0 [options]
Validate intra refresh (cyclic and random) of the V4L2 encoder: no IDR after frame 0 and convergence after a mid-stream join.
  --app <path>  iris_v4l2_test binary, otherwise the installed one
  --app-dir <dir>  Directory with a staged iris_v4l2_test, used when none is installed
  --codecs <list>  Space separated avc and/or hevc (default: $CODECS)
  --resolutions <list>  WxH list, for example "320x240 640x480 1280x720 1920x1080" (default: $RESOLUTIONS)
  --frames <n>  Frames per encode (default: $FRAMES)
  --timeout <s>  Per-encode deadline in seconds (default: $TIMEOUT)
  --profiles <list>  codec:profile entries (default: $PROFILES)
  --ir-types <list>  CYCLIC and/or RANDOM, auto = every type the encoder control menu offers (default: $IR_TYPES)
  --ir-period <n>  IntraRefreshPeriod (default: $IR_PERIOD)
  --min-psnr <dB>  Convergence goal, luma PSNR after the join (default: $MIN_PSNR)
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
            --ir-types) IR_TYPES="$2" ;;
            --ir-period) IR_PERIOD="$2" ;;
            --min-psnr) MIN_PSNR="$2" ;;
            *) test_result_finish FAIL "Unknown option=$1" ;;
        esac
        shift 2
    done
}

parse_args "$@"

for vt in $IR_TYPES; do
    case "$vt" in
        CYCLIC|RANDOM) ;;
        auto) [ "$IR_TYPES" = auto ] || test_result_finish FAIL "--ir-types auto cannot be combined with other entries" ;;
        *) test_result_finish FAIL "--ir-types entry $vt is not CYCLIC, RANDOM or auto" ;;
    esac
done
if ! printf '%s\n' "$IR_PERIOD" | grep -Eq '^[1-9][0-9]{0,2}$'; then
    test_result_finish FAIL "--ir-period must be a positive number, got $IR_PERIOD"
fi
if ! printf '%s\n' "$MIN_PSNR" | grep -Eq '^[0-9]+(\.[0-9]+)?$'; then
    test_result_finish FAIL "--min-psnr must be a number in dB, got $MIN_PSNR"
fi
if ! printf '%s\n' "$FRAMES" | grep -Eq '^[1-9][0-9]{0,3}$' || [ "$FRAMES" -lt 12 ]; then
    test_result_finish FAIL "--frames must be 12..9999, got $FRAMES"
fi
if [ "$FRAMES" -lt $((IR_PERIOD * 2 + 8)) ]; then
    test_result_finish FAIL "--frames $FRAMES is too short for --ir-period $IR_PERIOD, need at least $((IR_PERIOD * 2 + 8))"
fi
# Every frame from join+period to the end must have converged, not only the last few.
PSNR_FRAMES=$((FRAMES - TAIL_FROM - IR_PERIOD))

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

# run_case <tag> <codec> <profile> <w> <h> <type> <node>
run_case() {
    rc_tag=$1
    rc_codec=$2
    rc_w=$4
    rc_h=$5
    if ! rc_in=$(ver_input "$OUT_DIR" "$rc_w" "$rc_h" "$FRAMES"); then
        test_result_record FAIL "$rc_tag cannot generate the ${rc_w}x${rc_h} input"
        return
    fi
    {
        ver_ctrl_json "$VER_NAME_IR_TYPE" String "$6"
        ver_ctrl_json "$VER_NAME_IR_PERIOD" Int "$IR_PERIOD"
    } >"$OUT_DIR/$rc_tag.ctrl"
    ver_prepare_case "$rc_tag" "$rc_codec" "$3" "$rc_w" "$rc_h" "$FRAMES" "$GOP" "$7" "$rc_in" "$OUT_DIR/$rc_tag.ctrl"
    rc_bit=$VER_BIT
    rc_mark=$(kernel_log_mark) || rc_mark=""
    rc_enc=0
    ver_encode "$OUT_DIR/$rc_tag.json" "$OUT_DIR/$rc_tag.log" "$TIMEOUT" || rc_enc=$?
    case "$rc_enc" in
        0) ;;
        3)
            log_file_tail_with_label "ENC-$rc_tag" "$OUT_DIR/$rc_tag.log" 15
            test_result_record SKIP "$rc_tag iris_v4l2_test does not accept the intra refresh controls ($VER_NAME_IR_TYPE/$VER_NAME_IR_PERIOD), see README to map the tool names"
            return
            ;;
        *)
            log_file_tail_with_label "ENC-$rc_tag" "$OUT_DIR/$rc_tag.log" 30
            test_result_record FAIL "$rc_tag encode failed with IntraRefreshType=$6 period=$IR_PERIOD on $7 (first tool error $VER_APP_ERR, log $OUT_DIR/$rc_tag.log)"
            return
            ;;
    esac
    if [ ! -s "$rc_bit" ] ||
       ! ver_stream_stats "$rc_bit" "$rc_codec" "$OUT_DIR/$rc_tag.stats" "$TAIL_FROM" "$OUT_DIR/$rc_tag.tail.bit"; then
        log_file_tail_with_label "ENC-$rc_tag" "$OUT_DIR/$rc_tag.log" 30
        log_file_with_label "STATS-$rc_tag" "$OUT_DIR/$rc_tag.stats" 20
        test_result_record FAIL "$rc_tag output $rc_bit is missing, empty or not an Annex B $rc_codec stream"
        return
    fi
    log_file_with_label "STATS-$rc_tag" "$OUT_DIR/$rc_tag.stats" 20
    rc_ok=1
    rc_nf=$(ver_stat "$OUT_DIR/$rc_tag.stats" frames)
    rc_idr=$(ver_stat "$OUT_DIR/$rc_tag.stats" idr_frames)
    if [ "$rc_nf" != "$FRAMES" ]; then
        test_result_record FAIL "$rc_tag stream holds $rc_nf frames, expected $FRAMES"
        rc_ok=0
    fi
    # GOPSize is $GOP frames, longer than the clip: the only IDR allowed is frame 0.
    if [ "$rc_idr" != 0 ]; then
        test_result_record FAIL "$rc_tag IDR frames at indices [$rc_idr] with IntraRefreshType=$6 and a $GOP frame GOP, only frame 0 may be IDR"
        rc_ok=0
    fi
    if [ -n "$FFMPEG" ]; then
        if ! ver_decode_check "$FFMPEG" "$rc_bit" "$rc_codec" "$OUT_DIR/$rc_tag.decode.log"; then
            log_file_tail_with_label "DECODE-$rc_tag" "$OUT_DIR/$rc_tag.decode.log" 20
            test_result_record FAIL "$rc_tag FFmpeg reports decode errors for the full stream"
            rc_ok=0
        fi
        # Join mid-stream at frame $TAIL_FROM with only the parameter sets: the
        # refresh must converge to the source within one period.
        rm -f "$OUT_DIR/$rc_tag.tail.nv12"
        log_info "[RUN] $FFMPEG -nostdin -hide_banner -v error -y -flags output_corrupt -flags2 showall -f $([ "$rc_codec" = avc ] && echo h264 || echo hevc) -i $OUT_DIR/$rc_tag.tail.bit -pix_fmt nv12 -f rawvideo $OUT_DIR/$rc_tag.tail.nv12"
        if "$FFMPEG" -nostdin -hide_banner -v error -y -flags output_corrupt -flags2 showall \
            -f "$([ "$rc_codec" = avc ] && echo h264 || echo hevc)" -i "$OUT_DIR/$rc_tag.tail.bit" \
            -pix_fmt nv12 -f rawvideo "$OUT_DIR/$rc_tag.tail.nv12" >"$OUT_DIR/$rc_tag.tail.log" 2>&1 &&
           [ -s "$OUT_DIR/$rc_tag.tail.nv12" ]; then
            rc_ps=0
            log_info "[RUN] $VER_PY $VER_CLIENT psnr $rc_in $OUT_DIR/$rc_tag.tail.nv12 $rc_w $rc_h $PSNR_FRAMES"
            "$VER_PY" "$VER_CLIENT" psnr "$rc_in" "$OUT_DIR/$rc_tag.tail.nv12" "$rc_w" "$rc_h" "$PSNR_FRAMES" \
                >"$OUT_DIR/$rc_tag.psnr" 2>&1 || rc_ps=$?
            log_file_with_label "PSNR-$rc_tag" "$OUT_DIR/$rc_tag.psnr" 12
            rc_min=$(ver_stat "$OUT_DIR/$rc_tag.psnr" psnr_min)
            if [ "$rc_ps" -ne 0 ] || [ -z "$rc_min" ]; then
                test_result_record FAIL "$rc_tag mid-stream decode produced no comparable frames (see $OUT_DIR/$rc_tag.psnr)"
                rc_ok=0
            elif ! awk -v v="$rc_min" -v m="$MIN_PSNR" 'BEGIN { exit !(v + 0 >= m + 0) }'; then
                test_result_record FAIL "$rc_tag decode joined at frame $TAIL_FROM has luma PSNR min=$rc_min dB over the $PSNR_FRAMES frames from join+period to the end, below $MIN_PSNR dB, the refresh of period $IR_PERIOD did not converge"
                rc_ok=0
            else
                log_info "$rc_tag mid-stream join at frame $TAIL_FROM: PSNR min=$rc_min dB >= $MIN_PSNR over the $PSNR_FRAMES frames from join+period to the end"
            fi
        else
            log_file_tail_with_label "TAIL-$rc_tag" "$OUT_DIR/$rc_tag.tail.log" 20
            test_result_record FAIL "$rc_tag FFmpeg produced no frame when decoding from frame $TAIL_FROM, a refresh stream must be decodable from a mid-stream start"
            rc_ok=0
        fi
    else
        log_info "$rc_tag FFmpeg is not installed, decode-clean and convergence checks are not run"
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
        test_result_record PASS "$rc_tag $rc_codec ${rc_w}x${rc_h} IntraRefresh $6 period=$IR_PERIOD: $rc_nf frames, IDR only at frame 0${FFMPEG:+, converged within $MIN_PSNR dB after a mid-stream join}"
    fi
}

NODE=$(ver_find_node "$(ver_cid ir-type)" "$(ver_cid ir-period)" | awk '{ print $1 }')
log_info "Encoder node with intra refresh type+period controls: ${NODE:-none}"
if [ -z "$NODE" ]; then
    test_result_finish SKIP "No /dev/video encoder node answers VIDIOC_QUERYCTRL for V4L2_CID_MPEG_VIDEO_INTRA_REFRESH_PERIOD_TYPE (0x9909ed) and _PERIOD (0x9909ec), the active codec stack does not expose intra refresh"
fi

# The types to run come from the control menu: V4L2_CID_MPEG_VIDEO_INTRA_REFRESH_PERIOD_TYPE
# items 0 RANDOM and 1 CYCLIC. Some iris tables offer RANDOM only.
IR_OFFERED=""
ver_ctrl_menu "$NODE" "$(ver_cid ir-type)" >"$OUT_DIR/ir_type.menu" || true
log_file_with_label "IR-TYPE-MENU $NODE" "$OUT_DIR/ir_type.menu" 8
while read -r mi_idx mi_name; do
    case "$mi_idx" in
        0) IR_OFFERED="$IR_OFFERED RANDOM" ;;
        1) IR_OFFERED="$IR_OFFERED CYCLIC" ;;
        *) log_info "IR type menu item $mi_idx ($mi_name) has no suite mapping, not run" ;;
    esac
done <"$OUT_DIR/ir_type.menu"
IR_OFFERED=${IR_OFFERED# }
log_info "Intra refresh types offered by $NODE: ${IR_OFFERED:-none} (requested: $IR_TYPES)"
if [ -z "$IR_OFFERED" ]; then
    test_result_finish FAIL "$NODE answers VIDIOC_QUERYCTRL for the intra refresh type (0x9909ed) but VIDIOC_QUERYMENU lists no item, see IR-TYPE-MENU above"
fi
if [ "$IR_TYPES" = auto ]; then
    IR_TYPES=$IR_OFFERED
fi
RUN_TYPES=""
for vt in $IR_TYPES; do
    case " $IR_OFFERED " in
        *" $vt "*) RUN_TYPES="$RUN_TYPES $vt" ;;
        *) test_result_record SKIP "IntraRefreshType $vt is not offered by the $NODE control menu (offered: $IR_OFFERED), not run" ;;
    esac
done

for entry in $PROFILES; do
    ecodec=${entry%%:*}
    eprof=${entry#*:}
    case " $CODECS " in
        *" $ecodec "*) ;;
        *) continue ;;
    esac
    for res in $RESOLUTIONS; do
        for irt in $RUN_TYPES; do
            run_case "${ecodec}_${eprof}_${res}_${irt}" "$ecodec" "$eprof" "${res%x*}" "${res#*x}" "$irt" "$NODE"
        done
    done
done
rm -f "$OUT_DIR"/in_*.yuv
if [ "$TEST_RESULT_PASS_COUNT" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "No intra refresh case ran: ${TEST_RESULT_FIRST_SKIP:-no codec/profile selected}"
fi
test_result_finish
