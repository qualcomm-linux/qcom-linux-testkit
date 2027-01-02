#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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

TESTNAME="Video_V4L2_Encode_Param_Matrix_KPI"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

CODEC="h264"
# auto: the first of high, main, baseline (H.264) or main (HEVC) the
# encoder's profile menu offers.
PROFILE=auto
RES="640x480"
RC="cbr"
FRAMES=60
FPS=auto
# Where the workload codec and size came from: default or cli.
CFG_SRC=default
BPP_MILLI=100
CBR_TOL=10
VBR_OVER=20
MIN_PSNR=25
DEVICE=""
TIMEOUT=120
SAMPLES=5
MIN_FPS=0
OUT_DIR="$PWD/results/$TESTNAME"
# shellcheck disable=SC2034
VENC_OUT="$OUT_DIR"
# shellcheck disable=SC2034
VENC_HELPER="$TOOLS/video_enc_probe.py"

usage() {
    cat <<EOF2
Usage: $0 [options]
Encode frame rate KPI of a generated clip on the V4L2 m2m encoder: one warm-up, SAMPLES measured encodes, median/min/max fps reported. MIN_FPS is an optional goal.
  --codec <h264|hevc>   (default $CODEC)
  --profile <name>      baseline|main|high|main10, default auto: the first of
                        high, main, baseline the encoder's profile menu offers
  --res <WxH>           (default $RES)
  --rc <cbr|vbr>        (default $RC)
  --frames <n>          frames per encode (default $FRAMES)
  --fps <n>             frame rate, default auto: the rate the encoder reports
                        (VIDIOC_G_PARM); a rate the encoder offers at --res
                        (VIDIOC_ENUM_FRAMEINTERVALS) is set on the encode handle
  --bpp-milli <n>       target bits per pixel x1000, at least 1 (default $BPP_MILLI)
  --cbr-tol <pct>, --vbr-over <pct>, --min-psnr <dB>, --device <node>, --timeout <s>
  --samples <n>        measured encodes after one warm-up (default $SAMPLES)
  --min-fps <n>        optional goal on the median, 0 = report only (default $MIN_FPS)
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
            --codec) CODEC="$2" CFG_SRC=cli ;;
            --profile) PROFILE="$2" ;;
            --res) RES="$2" CFG_SRC=cli ;;
            --rc) RC="$2" ;;
            --frames) FRAMES="$2" ;;
            --fps) FPS="$2" ;;
            --bpp-milli) BPP_MILLI="$2" ;;
            --cbr-tol) CBR_TOL="$2" ;;
            --vbr-over) VBR_OVER="$2" ;;
            --min-psnr) MIN_PSNR="$2" ;;
            --device) DEVICE="$2" ;;
            --timeout) TIMEOUT="$2" ;;
            --samples) SAMPLES="$2" ;;
            --min-fps) MIN_FPS="$2" ;;
            *) test_result_finish FAIL "Unknown option=$1" ;;
        esac
        shift 2
    done
    for pa_n in "$FRAMES" "$BPP_MILLI" "$CBR_TOL" "$VBR_OVER" "$MIN_PSNR" "$TIMEOUT" "$SAMPLES" "$MIN_FPS"; do
        if ! venc_is_uint "$pa_n"; then
            test_result_finish FAIL "Numeric option has non-integer value=$pa_n"
        fi
    done
    if [ "$BPP_MILLI" -lt 1 ]; then
        test_result_finish FAIL "--bpp-milli must be >= 1, got $BPP_MILLI"
    fi
    if [ "$FPS" != auto ] && { ! venc_is_uint "$FPS" || [ "$FPS" -lt 1 ]; }; then
        test_result_finish FAIL "--fps must be auto or a number >= 1, got $FPS"
    fi
    if [ "$FRAMES" -lt 2 ]; then
        test_result_finish FAIL "--frames must be >= 2"
    fi
    if [ "$SAMPLES" -lt 1 ]; then
        test_result_finish FAIL "--samples must be >= 1"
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
    test_result_finish SKIP "v4l2-ctl is not installed, the m2m encode path needs it"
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
if [ "$PROFILE" = auto ]; then
    fcc=H264
    [ "$CODEC" = hevc ] && fcc=HEVC
    node=$DEVICE
    [ -n "$node" ] || node=$(venc_find_encoder "$fcc" NV12) ||
        test_result_finish SKIP "No V4L2 encoder node lists $fcc capture with NV12 output"
    offered=$(venc_auto_profiles "$CODEC" "$node")
    PROFILE=""
    for want in high main baseline; do
        case " $offered " in *" $want "*) PROFILE=$want; break ;; esac
    done
    [ -n "$PROFILE" ] || test_result_finish SKIP "$node offers none of the high, main and baseline profiles for $CODEC (profile menu: ${offered:-none})"
    echo "[CONFIG] profile=$PROFILE source=detected (first of high, main, baseline in the profile menu of $node: $offered)"
else
    echo "[CONFIG] profile=$PROFILE source=cli (SKIP when the profile menu does not offer it)"
fi
# The bitrate conformance is the assertion of Video_V4L2_Encode_Param_Matrix;
# this suite prints the bitrate of every encode without judging it.
# shellcheck disable=SC2034  # Read by venc_row.
VENC_CHECK_BITRATE=0
echo "[CONFIG] codec=$CODEC res=$RES source=$CFG_SRC (a codec no encoder node lists or a size outside ENUM_FRAMESIZES SKIPs)"
if [ "$FPS" = auto ]; then
    echo "[CONFIG] fps=auto source=detected (the rate the encoder reports, VIDIOC_G_PARM)"
else
    echo "[CONFIG] fps=$FPS source=cli (checked against VIDIOC_ENUM_FRAMEINTERVALS at $RES, set on the encode handle by video_enc_probe.py encode)"
fi
echo "[ENV] codec=$CODEC profile=$PROFILE res=$RES rc=$RC frames=$FRAMES fps=$FPS"

scan_dmesg_errors "$OUT_DIR/dmesg_before" 'iris|venus|vpu' 'not a crash|non-fatal' || true
# Probe first: an unsupported row is a SKIP, not a stability or KPI result.
VENC_STATUS=FAIL
VENC_MSG="probe produced no verdict"
venc_row "$CODEC" "$PROFILE" "$RES" "$RC"
if [ "$VENC_STATUS" = SKIP ]; then
    test_result_finish SKIP "$VENC_MSG"
fi
if [ "$VENC_STATUS" != PASS ]; then
    test_result_finish FAIL "First encode failed: $VENC_MSG"
fi
echo "[WARMUP] $VENC_MSG fps_x100=$VENC_FPS_X100"

CSV="$OUT_DIR/kpi.csv"
echo "sample,elapsed_cs,fps_x100" >"$CSV"
echo "[TABLE] sample elapsed_cs fps"
n=1
while [ "$n" -le "$SAMPLES" ]; do
    VENC_STATUS=FAIL
    VENC_MSG="sample produced no verdict"
    venc_row "$CODEC" "$PROFILE" "$RES" "$RC"
    if [ "$VENC_STATUS" != PASS ]; then
        test_result_finish FAIL "Invalid measurement, sample $n encode failed: $VENC_MSG"
    fi
    echo "$n,$VENC_ELAPSED_CS,$VENC_FPS_X100" >>"$CSV"
    echo "[TABLE] $n $VENC_ELAPSED_CS $((VENC_FPS_X100 / 100)).$(printf '%02d' $((VENC_FPS_X100 % 100)))"
    n=$((n + 1))
done
scan_dmesg_errors "$OUT_DIR/dmesg_after" 'iris|venus|vpu' 'not a crash|non-fatal' || true
echo "[DMESG] access=${DMESG_ACCESS_STATUS:-unknown}"
if venc_dmesg_new "$OUT_DIR/dmesg_before" "$OUT_DIR/dmesg_after" "$OUT_DIR/dmesg_new.log"; then
    test_result_finish FAIL "New kernel errors from the video codec driver during the measured encodes: $VENC_DMESG_FIRST"
fi
sorted=$(cut -d, -f3 "$CSV" | tail -n +2 | sort -n)
min=$(printf '%s\n' "$sorted" | head -n 1)
max=$(printf '%s\n' "$sorted" | tail -n 1)
mid=$(( (SAMPLES + 1) / 2 ))
median=$(printf '%s\n' "$sorted" | sed -n "${mid}p")
fmt() { printf '%d.%02d' $(($1 / 100)) $(($1 % 100)); }
echo "[KPI] workload=$CODEC/$PROFILE/$RES/$RC frames=$FRAMES warmup=1 samples=$SAMPLES unit=fps (frames over ${VENC_CLIENT:-v4l2-ctl} wall time incl. setup)"
echo "[KPI] median=$(fmt "$median") min=$(fmt "$min") max=$(fmt "$max") encoder_rate=${VENC_ROW_FPS:-unknown} fps (${VENC_FPS_SOURCE:-not read}) client=${VENC_CLIENT:-v4l2-ctl}"
{
    echo "metric,unit,median,min,max"
    echo "encode_fps,fps,$(fmt "$median"),$(fmt "$min"),$(fmt "$max")"
} >"$OUT_DIR/kpi_summary.csv"
if [ "$MIN_FPS" -gt 0 ]; then
    if [ "$median" -lt $((MIN_FPS * 100)) ]; then
        test_result_finish FAIL "Median encode rate $(fmt "$median") fps is below the supplied goal $MIN_FPS fps"
    fi
fi
test_result_finish PASS "Encode rate median $(fmt "$median") fps (min $(fmt "$min"), max $(fmt "$max")) over $SAMPLES samples"
