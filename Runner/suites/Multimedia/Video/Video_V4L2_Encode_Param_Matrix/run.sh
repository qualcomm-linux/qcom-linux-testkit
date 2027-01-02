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
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video_encode.sh"

TESTNAME="Video_V4L2_Encode_Param_Matrix"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# auto: from the encoder node (ENUM_FMT, the profile menus, ENUM_FRAMESIZES
# and VIDIOC_G_PARM); a list or number overrides the detection.
CODECS=auto
H264_PROFILES=auto
HEVC_PROFILES=auto
RESOLUTIONS=auto
# The size ladder auto takes, each size kept only when the encoder offers it.
RES_LADDER="320x240 640x480 1280x720 1920x1080"
RATE_CONTROLS="cbr vbr"
FRAMES=60
FPS=auto
# Where the rate-control list came from (the other dimensions say auto or cli).
RC_SRC=default
BPP_MILLI=100
CBR_TOL=10
VBR_OVER=20
MIN_PSNR=25
DEVICE=""
TIMEOUT=120
OUT_DIR="$PWD/results/$TESTNAME"
# shellcheck disable=SC2034
VENC_OUT="$OUT_DIR"
VENC_HELPER="$TOOLS/video_enc_probe.py"

usage() {
    cat <<EOF2
Usage: $0 [options]
Encoder parameter conformance through v4l2-ctl on the V4L2 m2m encoder, with
generated NV12/P010 input. Checks frame count, SPS profile and bit depth,
bitrate and decode-back PSNR (when ffmpeg exists) for each matrix row.
  --codecs <list>        h264 hevc, default auto: the codecs the encoder lists
  --h264-profiles <list> baseline main high, default auto: the h264_profile menu
  --hevc-profiles <list> main main10, default auto: the hevc_profile menu
  --resolutions <list>   WxH list, default auto: $RES_LADDER, each kept when
                         ENUM_FRAMESIZES of the encoder offers it
  --rc <list>            cbr vbr (default "$RATE_CONTROLS")
  --frames <n>           frames per encode (default $FRAMES)
  --fps <list>           frame rates, default auto: the rate the encoder
                         reports (VIDIOC_G_PARM); a list of rates adds a row
                         per rate, each set on the encode handle when the
                         encoder offers it (VIDIOC_ENUM_FRAMEINTERVALS)
  --bpp-milli <n>        target bits per pixel x1000 (default $BPP_MILLI)
  --cbr-tol <pct>        CBR bitrate tolerance (default $CBR_TOL)
  --vbr-over <pct>       VBR allowed overshoot (default $VBR_OVER)
  --min-psnr <dB>        decode-back PSNR floor (default $MIN_PSNR)
  --device <node>        encoder node, default auto-detected
  --timeout <s>          per-encode timeout (default $TIMEOUT)
EOF2
}

# shellcheck disable=SC2034
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$1" in
            --codecs) CODECS="$2" ;;
            --h264-profiles) H264_PROFILES="$2" ;;
            --hevc-profiles) HEVC_PROFILES="$2" ;;
            --resolutions) RESOLUTIONS="$2" ;;
            --rc) RATE_CONTROLS="$2" RC_SRC=cli ;;
            --frames) FRAMES="$2" ;;
            --fps) FPS=$(printf '%s' "$2" | tr ',' ' ' | awk '{$1 = $1; print}') ;;
            --bpp-milli) BPP_MILLI="$2" ;;
            --cbr-tol) CBR_TOL="$2" ;;
            --vbr-over) VBR_OVER="$2" ;;
            --min-psnr) MIN_PSNR="$2" ;;
            --device) DEVICE="$2" ;;
            --timeout) TIMEOUT="$2" ;;
            *) test_result_finish FAIL "Unknown option=$1" ;;
        esac
        shift 2
    done
    for pa_n in "$FRAMES" "$BPP_MILLI" "$CBR_TOL" "$VBR_OVER" "$MIN_PSNR" "$TIMEOUT"; do
        if ! venc_is_uint "$pa_n"; then
            test_result_finish FAIL "Numeric option has non-integer value=$pa_n"
        fi
    done
    if [ "$FPS" != auto ]; then
        for pa_f in $FPS; do
            if ! venc_is_uint "$pa_f" || [ "$pa_f" -lt 1 ]; then
                test_result_finish FAIL "--fps must be auto or a list of rates >= 1, got $FPS"
            fi
        done
        [ -n "$FPS" ] || test_result_finish FAIL "--fps must be auto or a list of rates >= 1, got an empty list"
    fi
    if [ "$BPP_MILLI" -lt 1 ]; then
        test_result_finish FAIL "--bpp-milli must be >= 1, got $BPP_MILLI"
    fi
    if [ "$FRAMES" -lt 2 ]; then
        test_result_finish FAIL "--frames must be >= 2"
    fi
}

cleanup() {
    rm -f "$OUT_DIR"/work.* 2>/dev/null || true
}

on_signal() {
    cleanup
    test_result_finish FAIL "interrupted by signal"
}
trap cleanup EXIT
trap on_signal HUP INT TERM

parse_args "$@"

if ! command -v v4l2-ctl >/dev/null 2>&1; then
    test_result_finish SKIP "v4l2-ctl is not installed, the m2m encode path needs it (iris_v4l2_test path is not used by this suite)"
fi
if ! command -v python3 >/dev/null 2>&1 || [ ! -r "$VENC_HELPER" ]; then
    test_result_finish SKIP "python3 or $VENC_HELPER is missing, needed to generate input and parse the bitstream"
fi
mkdir -p "$OUT_DIR" || test_result_finish FAIL "Cannot create $OUT_DIR"
# Seed the wall clock (RTC, then the kernel build time) and give time
# synchronization a bounded chance, so console and kernel-log timestamps are
# real; durations stay on the monotonic clock.
ensure_reasonable_clock || :
wait_for_time_sync || log_warn "System clock is not synchronized; durations are still measured monotonically"

run_one() {
    VENC_STATUS=FAIL
    VENC_MSG="row produced no verdict"
    venc_row "$1" "$2" "$3" "$4" "$5"
    test_result_record "$VENC_STATUS" "$VENC_MSG"
}

# Each auto value is derived from the encoder node and printed with its source.
if [ "$CODECS" = auto ]; then
    CODECS=$(venc_auto_codecs)
    echo "[CONFIG] codecs=${CODECS:-none} source=detected (encoder nodes listing them on capture with NV12 output)"
    [ -n "$CODECS" ] || test_result_finish SKIP "No V4L2 encoder node lists H264 or HEVC capture with NV12 output, load the iris or venus driver"
else
    echo "[CONFIG] codecs=$CODECS source=cli (rows of a codec no encoder node lists SKIP)"
fi
for codec in h264 hevc; do
    case " $CODECS " in *" $codec "*) ;; *) continue ;; esac
    fcc=H264
    [ "$codec" = hevc ] && fcc=HEVC
    node=$DEVICE
    [ -n "$node" ] || node=$(venc_find_encoder "$fcc" NV12) || node=""
    if [ "$codec" = h264 ] && [ "$H264_PROFILES" = auto ]; then
        H264_PROFILES=$( [ -n "$node" ] && venc_auto_profiles h264 "$node")
        echo "[CONFIG] h264_profiles=${H264_PROFILES:-none} source=detected (h264_profile menu of ${node:-no node})"
    elif [ "$codec" = h264 ]; then
        echo "[CONFIG] h264_profiles=$H264_PROFILES source=cli (rows of a profile the menu does not offer SKIP)"
    fi
    if [ "$codec" = hevc ] && [ "$HEVC_PROFILES" = auto ]; then
        HEVC_PROFILES=$( [ -n "$node" ] && venc_auto_profiles hevc "$node")
        echo "[CONFIG] hevc_profiles=${HEVC_PROFILES:-none} source=detected (hevc_profile menu of ${node:-no node}, main with the driver default when it has none)"
    elif [ "$codec" = hevc ]; then
        echo "[CONFIG] hevc_profiles=$HEVC_PROFILES source=cli (rows of a profile the menu does not offer SKIP)"
    fi
done
RES_AUTO=0
if [ "$RESOLUTIONS" = auto ]; then
    RES_AUTO=1
    RESOLUTIONS=$RES_LADDER
    echo "[CONFIG] resolutions=$RESOLUTIONS source=detected (the ladder, each size kept only when ENUM_FRAMESIZES of the encoder offers it)"
else
    echo "[CONFIG] resolutions=$RESOLUTIONS source=cli (a size outside ENUM_FRAMESIZES SKIPs with the offered range)"
fi
echo "[CONFIG] rc=$RATE_CONTROLS source=$RC_SRC"
if [ "$FPS" = auto ]; then
    echo "[CONFIG] fps=auto source=detected (each row runs at the rate the encoder reports, VIDIOC_G_PARM)"
else
    echo "[CONFIG] fps=$FPS source=cli (each rate checked against VIDIOC_ENUM_FRAMEINTERVALS at the row size, set on the encode handle by video_enc_probe.py encode)"
fi
echo "[ENV] codecs=$CODECS h264_profiles=$H264_PROFILES hevc_profiles=$HEVC_PROFILES resolutions=$RESOLUTIONS (auto=$RES_AUTO, sizes outside ENUM_FRAMESIZES are left out) rc=$RATE_CONTROLS frames=$FRAMES fps=$FPS bpp_milli=$BPP_MILLI"
scan_dmesg_errors "$OUT_DIR/dmesg_before" 'iris|venus|vpu|v4l2' 'not a crash|non-fatal' || true

for codec in $CODECS; do
    case "$codec" in
        h264) profs="$H264_PROFILES" ;;
        hevc) profs="$HEVC_PROFILES" ;;
        *) test_result_record FAIL "unsupported codec $codec"; continue ;;
    esac
    for prof in $profs; do
        for res in $RESOLUTIONS; do
            if [ "$RES_AUTO" -eq 1 ]; then
                fcc=H264
                [ "$codec" = hevc ] && fcc=HEVC
                node=$DEVICE
                [ -n "$node" ] || node=$(venc_find_encoder "$fcc" NV12) || node=""
                if [ -n "$node" ] && ! venc_size_offered "$node" "$fcc" "$res"; then
                    echo "[CONFIG] $codec/$prof/$res left out: $node does not offer it for $fcc (ENUM_FRAMESIZES ${VENC_SIZES:-none listed})"
                    continue
                fi
            fi
            for rc in $RATE_CONTROLS; do
                for fps in $FPS; do
                    case "$rc" in
                        cbr|vbr) run_one "$codec" "$prof" "$res" "$rc" "$fps" ;;
                        *) test_result_record FAIL "unsupported rate control $rc" ;;
                    esac
                done
            done
        done
    done
done

scan_dmesg_errors "$OUT_DIR/dmesg_after" 'iris|venus|vpu' 'not a crash|non-fatal' || true
echo "[DMESG] access=${DMESG_ACCESS_STATUS:-unknown}"
if venc_dmesg_new "$OUT_DIR/dmesg_before" "$OUT_DIR/dmesg_after" "$OUT_DIR/dmesg_new.log"; then
    test_result_record FAIL "New kernel errors from the video codec driver during the matrix: $VENC_DMESG_FIRST"
fi

if [ "$TEST_RESULT_PASS_COUNT" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No matrix row could run, see the per-row SKIP reasons"
fi
test_result_finish
