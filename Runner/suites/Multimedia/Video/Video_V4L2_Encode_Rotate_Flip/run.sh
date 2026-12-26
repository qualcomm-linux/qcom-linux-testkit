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

TESTNAME="Video_V4L2_Encode_Rotate_Flip"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

APP=""
APP_DIR=""
CODECS="avc hevc"
RESOLUTIONS="1280x720 720x1280 1920x1080"
TRANSFORMS="0:0:0 90:0:0 180:0:0 270:0:0 0:1:0 0:0:1 0:1:1 90:1:0 270:0:1"
FRAMES="10"
TIMEOUT="180"
MIN_PSNR="25"

usage() {
    cat <<EOT
Usage: $0 [options]
Encode with V4L2 rotation and flip controls and verify the output geometry (SPS size, swapped for 90/270) and the luma PSNR of the stream decoded by FFmpeg (or the hardware decoder without it) against the input transformed on the host.
  --app <path>  iris_v4l2_test binary, otherwise the installed one
  --app-dir <dir>  Directory with a staged iris_v4l2_test, used when none is installed
  --codecs <list>  avc and/or hevc (default: $CODECS)
  --resolutions <list>  WxH list, e.g. "1280x720 720x1280 1920x1080 3840x2160 4096x480" (default: $RESOLUTIONS)
  --transforms <list>  rotate:hflip:vflip entries (default: $TRANSFORMS)
  --frames <n>  Frames per encode (default: $FRAMES)
  --timeout <s>  Per-encode deadline (default: $TIMEOUT)
  --min-psnr <dB>  Luma PSNR goal against the transformed input (default: $MIN_PSNR)
EOT
}

set_option() {
    case "$1" in
        --app) APP="$2" ;;
        --app-dir) APP_DIR="$2" ;;
        --codecs) CODECS="$2" ;;
        --resolutions) RESOLUTIONS="$2" ;;
        --transforms) TRANSFORMS="$2" ;;
        --frames) FRAMES="$2" ;;
        --timeout) TIMEOUT="$2" ;;
        --min-psnr) MIN_PSNR="$2" ;;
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
        test_result_finish SKIP "No /dev/video encoder node answers VIDIOC_QUERYCTRL for ROTATE (0x980922), HFLIP (0x980914) and VFLIP (0x980915), the active codec stack does not expose them"
    fi
    OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
        test_result_finish FAIL "Cannot create results under CWD=$PWD"
    log_info "Test=$TESTNAME kernel=$(uname -r) arch=$(uname -m) app=$VRF_APP node=$VRF_NODE decoder=[$VRF_DECODER] artifacts=$OUT_DIR"
}

profile_of() {
    if [ "$1" = avc ]; then echo HIGH; else echo MAIN; fi
}

parse_args "$@"
for ft in $TRANSFORMS; do
    if ! printf '%s\n' "$ft" | grep -Eq '^(0|90|180|270):[01]:[01]$'; then
        test_result_finish FAIL "--transforms entry $ft is not rotate:hflip:vflip with rotate 0, 90, 180 or 270"
    fi
done
bring_up

DIRS="$OUT_DIR/dirs.txt"
: >"$DIRS"
for codec in $CODECS; do
    for res in $RESOLUTIONS; do
        w=${res%x*}
        h=${res#*x}
        for ft in $TRANSFORMS; do
            rot=${ft%%:*}
            rest=${ft#*:}
            hf=${rest%:*}
            vf=${rest#*:}
            tag="${codec}_${res}_r${rot}_h${hf}_v${vf}"
            vrf_case "$tag" "$codec" "$(profile_of "$codec")" "$w" "$h" "$FRAMES" "$rot" "$hf" "$vf" 1 || true
            vrf_record "$tag"
            if [ "$hf" -eq 0 ] && [ "$vf" -eq 0 ] && { [ "$rot" -eq 90 ] || [ "$rot" -eq 270 ]; }; then
                echo "$codec $res $rot $(vrf_vfield "$tag" 5)" >>"$DIRS"
            fi
        done
        # psnr_dir is the physical turn (cw/ccw) of each case: 90 and 270 must differ.
        d90=$(awk -v c="$codec" -v r="$res" '$1 == c && $2 == r && $3 == 90 { print $4 }' "$DIRS")
        d270=$(awk -v c="$codec" -v r="$res" '$1 == c && $2 == r && $3 == 270 { print $4 }' "$DIRS")
        if [ -n "$d90" ] && [ -n "$d270" ]; then
            if [ "$d90" = "$d270" ]; then
                test_result_record FAIL "${codec}_${res} rotate 90 and rotate 270 both turn the picture $d90, they must turn opposite ways"
            else
                test_result_record PASS "${codec}_${res} rotate 90=$d90 and rotate 270=$d270 are opposite turns"
            fi
        fi
    done
done
find "$OUT_DIR" -name '*.nv12' -exec rm -f {} + 2>/dev/null
find "$OUT_DIR" -name 'in_*.yuv' -exec rm -f {} + 2>/dev/null
if [ "$TEST_RESULT_PASS_COUNT" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "No rotate/flip case ran: ${TEST_RESULT_FIRST_SKIP:-nothing selected}"
fi
test_result_finish
