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

TESTNAME="Video_V4L2_Encode_LTR_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

APP=""
APP_DIR=""
CODECS="avc hevc"
RESOLUTIONS="320x240 1280x720"
FRAMES="30"
TIMEOUT="120"
PROFILES="avc:HIGH hevc:MAIN"
LTR_COUNTS="auto"
MARK_FRAMES="2 10"
USE_FRAMES="6 14"

usage() {
    cat <<EOF
Usage: $0 [options]
Validate long-term reference (LTR) encoding of the V4L2 encoder from SPS and slice header syntax.
  --app <path>  iris_v4l2_test binary, otherwise the installed one
  --app-dir <dir>  Directory with a staged iris_v4l2_test, used when none is installed
  --codecs <list>  Space separated avc and/or hevc (default: $CODECS)
  --resolutions <list>  WxH list, for example "320x240 640x480 1280x720 1920x1080" (default: $RESOLUTIONS)
  --frames <n>  Frames per encode (default: $FRAMES)
  --timeout <s>  Per-encode deadline in seconds (default: $TIMEOUT)
  --profiles <list>  codec:profile entries (default: $PROFILES)
  --ltr-counts <list>  LTRCount values, auto = 1 up to the queried V4L2_CID_MPEG_VIDEO_LTR_COUNT maximum (default: $LTR_COUNTS)
  --mark-frames <list>  Frames marked long-term (default: $MARK_FRAMES)
  --use-frames <list>  Frames that reference the LTR (default: $USE_FRAMES)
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
            --ltr-counts) LTR_COUNTS="$2" ;;
            --mark-frames) MARK_FRAMES="$2" ;;
            --use-frames) USE_FRAMES="$2" ;;
            *) test_result_finish FAIL "Unknown option=$1" ;;
        esac
        shift 2
    done
}

parse_args "$@"

for vl in $LTR_COUNTS; do
    case "$vl" in
        auto) [ "$LTR_COUNTS" = auto ] || test_result_finish FAIL "--ltr-counts auto cannot be combined with other entries" ;;
        [1-9]) ;;
        *) test_result_finish FAIL "--ltr-counts entry $vl is not a count from 1 to 9 or auto" ;;
    esac
done
for vf in $MARK_FRAMES $USE_FRAMES; do
    if ! printf '%s\n' "$vf" | grep -Eq '^[0-9]{1,4}$' || [ "$vf" -ge "$FRAMES" ]; then
        test_result_finish FAIL "schedule frame $vf is not a frame number below --frames $FRAMES"
    fi
done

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

# run_case <tag> <codec> <profile> <w> <h> <ltr-count> <node>
run_case() {
    rc_tag=$1
    rc_codec=$2
    rc_w=$4
    rc_h=$5
    rc_count=$6
    if ! rc_in=$(ver_input "$OUT_DIR" "$rc_w" "$rc_h" "$FRAMES"); then
        test_result_record FAIL "$rc_tag cannot generate the ${rc_w}x${rc_h} input"
        return
    fi
    ver_ctrl_json "$VER_NAME_LTR_COUNT" Int "$rc_count" >"$OUT_DIR/$rc_tag.ctrl"
    # Schedule: LTRIndex marks the frame as long-term at MARK_FRAMES (index
    # cycles over the LTR count), UseLTR makes the frame reference the LTR set
    # at USE_FRAMES.
    : >"$OUT_DIR/$rc_tag.dyn"
    rc_i=0
    rc_marks=0
    for mf in $MARK_FRAMES; do
        printf '                    {"Id": "%s", "Vtype": "Int", "Value": %s, "Fnum": %s},\n' \
            "$VER_NAME_LTR_INDEX" $((rc_i % rc_count)) "$mf" >>"$OUT_DIR/$rc_tag.dyn"
        rc_i=$((rc_i + 1))
        rc_marks=$((rc_marks + 1))
    done
    rc_uses=0
    for uf in $USE_FRAMES; do
        printf '                    {"Id": "%s", "Vtype": "Int", "Value": 1, "Fnum": %s},\n' \
            "$VER_NAME_USE_LTR" "$uf" >>"$OUT_DIR/$rc_tag.dyn"
        rc_uses=$((rc_uses + 1))
    done
    ver_prepare_case "$rc_tag" "$rc_codec" "$3" "$rc_w" "$rc_h" "$FRAMES" "$GOP" "$7" "$rc_in" "$OUT_DIR/$rc_tag.ctrl" "$OUT_DIR/$rc_tag.dyn"
    rc_bit=$VER_BIT
    rc_mark=$(kernel_log_mark) || rc_mark=""
    rc_enc=0
    ver_encode "$OUT_DIR/$rc_tag.json" "$OUT_DIR/$rc_tag.log" "$TIMEOUT" || rc_enc=$?
    case "$rc_enc" in
        0) ;;
        3)
            log_file_tail_with_label "ENC-$rc_tag" "$OUT_DIR/$rc_tag.log" 15
            test_result_record SKIP "$rc_tag iris_v4l2_test does not accept the LTR controls ($VER_NAME_LTR_COUNT/$VER_NAME_LTR_INDEX/$VER_NAME_USE_LTR), see README to map the tool names"
            return
            ;;
        *)
            log_file_tail_with_label "ENC-$rc_tag" "$OUT_DIR/$rc_tag.log" 30
            test_result_record FAIL "$rc_tag encode failed with LTRCount=$rc_count mark=[$MARK_FRAMES] use=[$USE_FRAMES] on $7 (first tool error $VER_APP_ERR, log $OUT_DIR/$rc_tag.log)"
            return
            ;;
    esac
    if [ ! -s "$rc_bit" ] || ! ver_stream_stats "$rc_bit" "$rc_codec" "$OUT_DIR/$rc_tag.stats"; then
        log_file_tail_with_label "ENC-$rc_tag" "$OUT_DIR/$rc_tag.log" 30
        log_file_with_label "STATS-$rc_tag" "$OUT_DIR/$rc_tag.stats" 20
        test_result_record FAIL "$rc_tag output $rc_bit is missing, empty or not an Annex B $rc_codec stream"
        return
    fi
    log_file_with_label "STATS-$rc_tag" "$OUT_DIR/$rc_tag.stats" 20
    rc_ok=1
    rc_nf=$(ver_stat "$OUT_DIR/$rc_tag.stats" frames)
    if [ "$rc_nf" != "$FRAMES" ]; then
        test_result_record FAIL "$rc_tag stream holds $rc_nf frames, expected $FRAMES"
        rc_ok=0
    fi
    if ! ver_ltr_syntax "$rc_bit" "$rc_codec" "$OUT_DIR/$rc_tag.ltr"; then
        log_file_with_label "LTR-$rc_tag" "$OUT_DIR/$rc_tag.ltr" 20
        test_result_record FAIL "$rc_tag SPS, PPS or slice headers of $rc_bit cannot be parsed, see $OUT_DIR/$rc_tag.ltr"
        return
    fi
    rc_refs=$(ver_stat "$OUT_DIR/$rc_tag.ltr" ref_capacity)
    rc_ltu=$(ver_stat "$OUT_DIR/$rc_tag.ltr" lt_uses)
    if [ "$rc_codec" = avc ]; then
        rc_ltm=$(ver_stat "$OUT_DIR/$rc_tag.ltr" lt_marks)
        rc_need=$rc_count
    else
        rc_ltm=$(ver_stat "$OUT_DIR/$rc_tag.ltr" lt_present)
        rc_need=$((rc_count + 1))
    fi
    rc_dec="decode not checked (FFmpeg not installed)"
    if [ -n "$FFMPEG" ]; then
        if ver_decode_check "$FFMPEG" "$rc_bit" "$rc_codec" "$OUT_DIR/$rc_tag.decode.log"; then
            rc_dec="FFmpeg decodes cleanly"
        else
            log_file_tail_with_label "DECODE-$rc_tag" "$OUT_DIR/$rc_tag.decode.log" 20
            test_result_record FAIL "$rc_tag FFmpeg reports decode errors for the encoded stream"
            rc_ok=0
        fi
    fi
    log_info "$rc_tag headers: reference capacity=${rc_refs:-none} (need >= $rc_need) long-term marking syntax=$rc_ltm (scheduled marks $rc_marks) long-term use syntax=$rc_ltu (scheduled uses $rc_uses)"
    if [ -z "$rc_refs" ] || [ "$rc_refs" -lt "$rc_need" ]; then
        test_result_record FAIL "$rc_tag SPS reference capacity ${rc_refs:-missing} cannot hold LTRCount=$rc_count (need >= $rc_need), see $OUT_DIR/$rc_tag.ltr"
        rc_ok=0
    fi
    if [ "$rc_codec" = avc ] && [ "$rc_ltm" -lt "$rc_marks" ]; then
        test_result_record FAIL "$rc_tag slice headers carry $rc_ltm long-term marking operations, $rc_marks scheduled at frames [$MARK_FRAMES]"
        rc_ok=0
    elif [ "$rc_codec" = hevc ] && [ "$rc_ltm" -lt 1 ]; then
        test_result_record FAIL "$rc_tag SPS does not set long_term_ref_pics_present_flag although LTRCount=$rc_count"
        rc_ok=0
    fi
    if [ "$rc_ltu" -lt "$rc_uses" ]; then
        test_result_record FAIL "$rc_tag slice headers reference long-term pictures $rc_ltu times, $rc_uses uses scheduled at frames [$USE_FRAMES]"
        rc_ok=0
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
        test_result_record PASS "$rc_tag $rc_codec ${rc_w}x${rc_h} LTRCount=$rc_count: reference capacity $rc_refs, marking=$rc_ltm, use=$rc_ltu, $rc_dec"
    fi
}

NODE=$(ver_find_node "$(ver_cid ltr-count)" "$(ver_cid ltr-index)" "$(ver_cid use-ltr)" | awk '{ print $1 }')
log_info "Encoder node with LTR count+index+use controls: ${NODE:-none}"
if [ -z "$NODE" ]; then
    test_result_finish SKIP "No /dev/video encoder node answers VIDIOC_QUERYCTRL for V4L2_CID_MPEG_VIDEO_LTR_COUNT (0x9909e8), FRAME_LTR_INDEX (0x9909e9) and USE_LTR_FRAMES (0x9909ea), the active codec stack does not expose LTR"
fi

# The counts to run come from the queried range of V4L2_CID_MPEG_VIDEO_LTR_COUNT:
# 2 on HFI gen2 tables, 4 on gen1.
LTR_RANGE=$(ver_ctrl_range "$NODE" "$(ver_cid ltr-count)") || LTR_RANGE=""
LTR_MIN=${LTR_RANGE% *}
LTR_MAX=${LTR_RANGE#* }
log_info "LTR count range of $NODE: ${LTR_RANGE:-unknown} (min max), requested: $LTR_COUNTS"
if [ -z "$LTR_RANGE" ] || [ "$LTR_MAX" -lt 1 ]; then
    test_result_finish FAIL "$NODE exposes V4L2_CID_MPEG_VIDEO_LTR_COUNT (0x9909e8) without a usable range (${LTR_RANGE:-unreadable}), expected a maximum of at least 1"
fi
if [ "$LTR_COUNTS" = auto ]; then
    LTR_COUNTS=""
    lc=1
    [ "$LTR_MIN" -gt 1 ] && lc=$LTR_MIN
    while [ "$lc" -le "$LTR_MAX" ]; do
        LTR_COUNTS="$LTR_COUNTS $lc"
        lc=$((lc + 1))
    done
fi
RUN_COUNTS=""
for vl in $LTR_COUNTS; do
    if [ "$vl" -lt "$LTR_MIN" ] || [ "$vl" -gt "$LTR_MAX" ]; then
        test_result_record SKIP "LTRCount $vl is outside the $NODE control range $LTR_MIN..$LTR_MAX, not run"
        continue
    fi
    RUN_COUNTS="$RUN_COUNTS $vl"
done

for entry in $PROFILES; do
    ecodec=${entry%%:*}
    eprof=${entry#*:}
    case " $CODECS " in
        *" $ecodec "*) ;;
        *) continue ;;
    esac
    for res in $RESOLUTIONS; do
        for cnt in $RUN_COUNTS; do
            run_case "${ecodec}_${eprof}_${res}_ltr${cnt}" "$ecodec" "$eprof" "${res%x*}" "${res#*x}" "$cnt" "$NODE"
        done
    done
done
rm -f "$OUT_DIR"/in_*.yuv
if [ "$TEST_RESULT_PASS_COUNT" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "No LTR case ran: ${TEST_RESULT_FIRST_SKIP:-no codec/profile selected}"
fi
test_result_finish
