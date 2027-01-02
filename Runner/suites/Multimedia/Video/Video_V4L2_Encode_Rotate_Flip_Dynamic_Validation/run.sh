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
. "$TOOLS/lib_video_rf.sh"

TESTNAME="Video_V4L2_Encode_Rotate_Flip_Dynamic_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

APP=""
APP_DIR=""
CODECS="avc hevc"
RESOLUTIONS="1280x720"
FRAMES="24"
FLIP_FRAME="10"
TIMEOUT="180"
MIN_PSNR="25"
SETTLE="4"

usage() {
    cat <<EOT
Usage: $0 [options]
Switch HFlip (then VFlip) on mid-stream with a dynamic control at frame --flip-frame and verify in the decoded frames (FFmpeg, or the hardware decoder without it) that frames before it match the unflipped input and frames from flip-frame+settle match the flipped input.
  --app <path>  iris_v4l2_test binary
  --app-dir <dir>  Staged iris_v4l2_test directory
  --codecs <list>  avc and/or hevc (default: $CODECS)
  --resolutions <list>  WxH list (default: $RESOLUTIONS)
  --frames <n>  Frames per encode (default: $FRAMES)
  --flip-frame <n>  Frame number the flip is applied at (default: $FLIP_FRAME)
  --settle <n>  Frames the firmware may take to apply it (default: $SETTLE)
  --timeout <s>  Per-encode deadline (default: $TIMEOUT)
EOT
}

set_option() {
    case "$1" in
        --app) APP="$2" ;;
        --app-dir) APP_DIR="$2" ;;
        --codecs) CODECS="$2" ;;
        --resolutions) RESOLUTIONS="$2" ;;
        --frames) FRAMES="$2" ;;
        --flip-frame) FLIP_FRAME="$2" ;;
        --settle) SETTLE="$2" ;;
        --timeout) TIMEOUT="$2" ;;
        *) test_result_finish FAIL "Unknown option=$1" ;;
    esac
}

on_signal() {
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
            --*) test_result_finish FAIL "Missing value for $1 before option=$2" ;;
        esac
        set_option "$1" "$2"
        shift 2
    done
}

# Common bring-up: validates, finds the tool and the encoder node, makes OUT_DIR.
bring_up() {
    for bu_c in $CODECS; do
        case "$bu_c" in
            avc|hevc) ;;
            *) test_result_finish FAIL "--codecs entry $bu_c is not avc or hevc" ;;
        esac
    done
    for bu_r in $RESOLUTIONS; do
        if ! printf '%s\n' "$bu_r" | grep -Eq '^[1-9][0-9]{2,4}x[1-9][0-9]{2,4}$'; then
            test_result_finish FAIL "--resolutions entry $bu_r is not WxH"
        fi
    done
    if ! bu_why=$(vrf_check_num --frames "$FRAMES" '^[1-9][0-9]{0,3}$'); then
        test_result_finish FAIL "$bu_why"
    fi
    if ! bu_why=$(vrf_check_num --timeout "$TIMEOUT" '^[1-9][0-9]{0,3}$'); then
        test_result_finish FAIL "$bu_why"
    fi
    if ! bu_why=$(vrf_check_num --min-psnr "$MIN_PSNR" '^[0-9]+([.][0-9]+)?$'); then
        test_result_finish FAIL "$bu_why"
    fi
    if ! vrf_prepare "$APP" "$APP_DIR"; then
        test_result_finish SKIP "$VRF_WHY, provide --app or --app-dir"
    fi
    VRF_NODE=$(vrf_find_node | awk '{ print $1 }')
    log_info "Encoder node exposing V4L2_CID_ROTATE/HFLIP/VFLIP: ${VRF_NODE:-none}"
    if [ -z "$VRF_NODE" ]; then
        if vrf_no_node_verdict; then
            test_result_finish SKIP "$VRF_WHY"
        fi
        test_result_finish FAIL "$VRF_WHY"
    fi
    OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
        test_result_finish FAIL "Cannot create results under CWD=$PWD"
    log_info "Test=$TESTNAME kernel=$(uname -r) arch=$(uname -m) app=$VRF_APP node=$VRF_NODE decoder=[$VRF_DECODER] artifacts=$OUT_DIR"
}

profile_of() {
    if [ "$1" = avc ]; then echo HIGH; else echo MAIN; fi
}

parse_args "$@"
if ! vrf_check_num --flip-frame "$FLIP_FRAME" '^[1-9][0-9]{0,3}$' >/dev/null ||
   ! vrf_check_num --settle "$SETTLE" '^[0-9]{1,2}$' >/dev/null; then
    test_result_finish FAIL "--flip-frame and --settle must be numbers, got $FLIP_FRAME and $SETTLE"
fi
bring_up
if [ "$((FLIP_FRAME + SETTLE + 3))" -gt "$FRAMES" ]; then
    test_result_finish FAIL "--frames $FRAMES is too short for flip-frame $FLIP_FRAME and settle $SETTLE, need at least $((FLIP_FRAME + SETTLE + 3))"
fi

# dyn_case <codec> <w> <h> <control-name> <hf> <vf>
dyn_case() {
    dc_tag="$1_$2x$3_dyn_$5$6"
    dc_in=$(vrf_input "$2" "$3" "$FRAMES") || {
        test_result_record FAIL "$dc_tag cannot generate the input"
        return
    }
    dc_bit="$OUT_DIR/$dc_tag.bit"
    rm -f "$dc_bit"
    vrf_write_cfg "$OUT_DIR/$dc_tag.json" "$1" "$(profile_of "$1")" "$2" "$3" "$FRAMES" "$dc_in" "$dc_bit" 0 0 0 "$4" "$FLIP_FRAME"
    dc_mark=$(kernel_log_mark) || dc_mark=""
    dc_rc=0
    log_info "[run] $VRF_APP --config $OUT_DIR/$dc_tag.json --loglevel 15 (timeout ${TIMEOUT}s, log $OUT_DIR/$dc_tag.log)"
    vrf_encode "$OUT_DIR/$dc_tag.json" "$OUT_DIR/$dc_tag.log" || dc_rc=$?
    if [ "$dc_rc" -eq 3 ]; then
        log_file_tail_with_label "ENC-$dc_tag" "$OUT_DIR/$dc_tag.log" 15
        test_result_record SKIP "$dc_tag iris_v4l2_test does not accept a dynamic $4 control with Fnum, see README"
        return
    fi
    if [ "$dc_rc" -ne 0 ]; then
        log_file_tail_with_label "ENC-$dc_tag" "$OUT_DIR/$dc_tag.log" 30
        vrf_fail_kernel_lines "$dc_mark" "$dc_tag"
        test_result_record FAIL "$dc_tag encode with dynamic $4 at frame $FLIP_FRAME failed on $VRF_NODE${VRF_KLINE_FIRST:+, first codec kernel error: $VRF_KLINE_FIRST} (see $OUT_DIR/$dc_tag.log)"
        return
    fi
    # The tool can exit 0 without a failure marker and still leave no
    # stream, so the bitstream is checked before the decode is blamed.
    if [ ! -s "$dc_bit" ] || ! "$VRF_PY" "$VRF_CLIENT" sps "$dc_bit" "$1" >"$OUT_DIR/$dc_tag.sps" 2>&1; then
        log_file_with_label "SPS-$dc_tag" "$OUT_DIR/$dc_tag.sps" 10
        log_file_tail_with_label "ENC-$dc_tag" "$OUT_DIR/$dc_tag.log" 40
        vrf_fail_kernel_lines "$dc_mark" "$dc_tag"
        test_result_record FAIL "$dc_tag encode with dynamic $4 at frame $FLIP_FRAME left $dc_bit missing, empty ($(wc -c 2>/dev/null <"$dc_bit" || echo 0) bytes) or without a parsable $1 SPS${VRF_KLINE_FIRST:+, first codec kernel error: $VRF_KLINE_FIRST}"
        return
    fi
    log_file_with_label "SPS-$dc_tag" "$OUT_DIR/$dc_tag.sps" 10
    dc_dec="$OUT_DIR/$dc_tag.nv12"
    if ! vrf_decode "$1" "$dc_bit" "$2" "$3" "$FRAMES" "$dc_dec"; then
        log_file_tail_with_label "DECODE-$dc_tag" "$dc_dec.decode.log" 30
        vrf_fail_kernel_lines "$dc_mark" "$dc_tag"
        test_result_record FAIL "$dc_tag $VRF_DECODER could not decode the stream${VRF_KLINE_FIRST:+, first codec kernel error: $VRF_KLINE_FIRST} (see $dc_dec.decode.log)"
        return
    fi
    dc_fr=0
    "$VRF_PY" "$VRF_CLIENT" flipmatch "$dc_in" "$dc_dec" "$2" "$3" "$5" "$6" "$FLIP_FRAME" "$FRAMES" "$MIN_PSNR" >"$OUT_DIR/$dc_tag.flip" 2>&1 || dc_fr=$?
    log_file_with_label "FLIP-$dc_tag" "$OUT_DIR/$dc_tag.flip" 40
    dc_first=$(vrf_stat "$OUT_DIR/$dc_tag.flip" first_flip_frame)
    dc_bad=$(vrf_stat "$OUT_DIR/$dc_tag.flip" bad_count)
    if [ "$dc_fr" -ne 0 ]; then
        test_result_record FAIL "$dc_tag decoded output has no comparable frames"
    elif [ "${dc_bad:-0}" -gt 0 ]; then
        test_result_record FAIL "$dc_tag $dc_bad frames below PSNR floor $MIN_PSNR dB (frames before $FLIP_FRAME against the unflipped input, later ones against the better of flipped and unflipped), bad frames: $(vrf_stat "$OUT_DIR/$dc_tag.flip" bad_frames)"
    elif [ -z "$dc_first" ]; then
        test_result_record FAIL "$dc_tag dynamic $4 at frame $FLIP_FRAME ignored: the last frame still matches the unflipped input"
    elif [ "$dc_first" -lt "$FLIP_FRAME" ]; then
        test_result_record FAIL "$dc_tag output is flipped from frame $dc_first, before the requested frame $FLIP_FRAME"
    elif [ "$dc_first" -gt "$((FLIP_FRAME + SETTLE))" ]; then
        test_result_record FAIL "$dc_tag output is flipped only from frame $dc_first, later than frame $FLIP_FRAME plus settle $SETTLE"
    else
        dc_k=0
        if [ -n "$dc_mark" ]; then
            vrf_kernel_faults "$dc_mark" "$OUT_DIR/$dc_tag.kernel.log" "$dc_tag" || dc_k=$?
        else
            log_info "[KSCAN-$dc_tag] no kernel log mark, the codec fault scan did not run"
            dc_k=1
        fi
        if [ "$dc_k" -eq 0 ]; then
            test_result_record FAIL "$dc_tag codec stack logged kernel faults, first: $VRF_KFAULT_FIRST"
        else
            test_result_record PASS "$dc_tag dynamic $4 requested at frame $FLIP_FRAME, output flipped from frame $dc_first (settle $SETTLE)"
        fi
    fi
}

for codec in $CODECS; do
    for res in $RESOLUTIONS; do
        dyn_case "$codec" "${res%x*}" "${res#*x}" "$VRF_NAME_HFLIP" 1 0
        dyn_case "$codec" "${res%x*}" "${res#*x}" "$VRF_NAME_VFLIP" 0 1
    done
done
find "$OUT_DIR" \( -name '*.nv12' -o -name 'in_*.yuv' \) -exec rm -f {} + 2>/dev/null
if [ "$TEST_RESULT_PASS_COUNT" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "No dynamic flip case ran: ${TEST_RESULT_FIRST_SKIP:-nothing selected}"
fi
test_result_finish
