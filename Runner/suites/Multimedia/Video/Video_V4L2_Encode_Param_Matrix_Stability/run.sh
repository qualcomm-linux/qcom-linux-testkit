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

TESTNAME="Video_V4L2_Encode_Param_Matrix_Stability"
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
ITERATIONS=10
MEM_DROP_KB=0
OUT_DIR="$PWD/results/$TESTNAME"
# shellcheck disable=SC2034
VENC_OUT="$OUT_DIR"
# shellcheck disable=SC2034
VENC_HELPER="$TOOLS/video_enc_probe.py"

usage() {
    cat <<EOF2
Usage: $0 [options]
Repeat one conformant encode ITERATIONS times; every iteration must pass the matrix checks, with stable harness file descriptors, no encode process of this test (v4l2-ctl, or video_enc_probe.py for a requested rate) left holding the encoder node, MemAvailable change reported (FAIL above MEM_DROP_KB when set) and no new codec kernel errors.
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
  --iterations <n>      encodes to run (default $ITERATIONS)
  --mem-drop-kb <n>    FAIL when MemAvailable drops more than n kB, 0 reports only (default $MEM_DROP_KB)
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
            --iterations) ITERATIONS="$2" ;;
            --mem-drop-kb) MEM_DROP_KB="$2" ;;
            *) test_result_finish FAIL "Unknown option=$1" ;;
        esac
        shift 2
    done
    for pa_n in "$FRAMES" "$BPP_MILLI" "$CBR_TOL" "$VBR_OVER" "$MIN_PSNR" "$TIMEOUT" "$ITERATIONS" "$MEM_DROP_KB"; do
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
    if [ "$ITERATIONS" -lt 1 ]; then
        test_result_finish FAIL "--iterations must be >= 1"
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
# v4l2-ctl processes that predate this test (another client) are not our instances.
{
    pgrep -x v4l2-ctl
    pgrep -f video_enc_probe.py
} >"$OUT_DIR/v4l2ctl_before.txt" 2>/dev/null || true
echo "[BASE] encode client processes (v4l2-ctl, video_enc_probe.py) before the warm-up: $(tr '\n' ' ' <"$OUT_DIR/v4l2ctl_before.txt")"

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

# count_fds: open descriptors of this shell into FDN.
count_fds() {
    FDN=0
    for cf_f in "/proc/$$"/fd/*; do
        if [ -e "$cf_f" ]; then FDN=$((FDN + 1)); fi
    done
}

# leaked_holders: encode client processes of this test (v4l2-ctl, or
# video_enc_probe.py for a requested rate; absent before the warm-up) that
# still hold the encoder node, into LEAKED. Other clients of the node (media
# services) are not this test's instances.
leaked_holders() {
    LEAKED=""
    venc_node_holders "$VENC_DEV" >"$OUT_DIR/holders_now.txt"
    while read -r lh_pid lh_comm; do
        case "$lh_comm" in
            v4l2-ctl) ;;
            python3*)
                tr '\0' ' ' <"/proc/$lh_pid/cmdline" 2>/dev/null | grep -q 'video_enc_probe.py encode' || continue ;;
            *) continue ;;
        esac
        if grep -qxF "$lh_pid" "$OUT_DIR/v4l2ctl_before.txt" 2>/dev/null; then continue; fi
        LEAKED="$LEAKED $lh_pid:$lh_comm"
    done <"$OUT_DIR/holders_now.txt"
}
# kmemleak_new: unreferenced codec objects reported by kmemleak (debug build).
kmemleak_new() {
    KML=0
    km=/sys/kernel/debug/kmemleak
    if [ -w "$km" ]; then
        echo scan >"$km" 2>/dev/null || true
        KML=$(grep -c 'iris\|venus' "$km" 2>/dev/null || true)
        KML=${KML:-0}
    fi
}
ITER=1
kmemleak_new
kml0=$KML
count_fds
fd0=$FDN
mem0=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)
venc_node_holders "$VENC_DEV" >"$OUT_DIR/holders_base.txt"
echo "[BASE] harness_shell_fds=$fd0 MemAvailable_kB=$mem0 kmemleak_codec_entries=$kml0 (kmemleak needs the debug build)"
echo "[BASE] holders of $VENC_DEV before the loop (pid comm, first 20):"
head -n 20 "$OUT_DIR/holders_base.txt"
echo "[TABLE] iter status fps_x100 shell_fds leaked_holders MemAvailable_kB"
while [ "$ITER" -le "$ITERATIONS" ]; do
    VENC_STATUS=FAIL
    VENC_MSG="iteration produced no verdict"
    venc_row "$CODEC" "$PROFILE" "$RES" "$RC"
    count_fds
    fdn=$FDN
    leaked_holders
    memn=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)
    leaked_list=$(printf '%s' "${LEAKED# }" | tr ' ' ',')
    echo "[TABLE] $ITER $VENC_STATUS $VENC_FPS_X100 $fdn ${leaked_list:-none} $memn"
    if [ "$VENC_STATUS" != PASS ]; then
        test_result_record FAIL "iteration $ITER/$ITERATIONS: $VENC_MSG"
        break
    fi
    if [ "$fdn" -gt "$fd0" ]; then
        test_result_record FAIL "iteration $ITER: harness shell file descriptors grew from $fd0 to $fdn"
        break
    fi
    if [ -n "$LEAKED" ]; then
        echo "[EVIDENCE] holders of $VENC_DEV after iteration $ITER (pid comm):"
        head -n 40 "$OUT_DIR/holders_now.txt"
        test_result_record FAIL "iteration $ITER: encode process(es)$LEAKED still hold $VENC_DEV open after the encode returned (instance not released)"
        break
    fi
    ITER=$((ITER + 1))
done
done_iter=$((ITER - 1))
memn=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)
drop=$((mem0 - memn))
echo "[SUMMARY] completed=$done_iter/$ITERATIONS MemAvailable_drop_kB=$drop limit_kB=$MEM_DROP_KB"
if [ "$MEM_DROP_KB" -gt 0 ] && [ "$drop" -gt "$MEM_DROP_KB" ]; then
    test_result_record FAIL "MemAvailable dropped $drop kB over $ITERATIONS encodes, limit $MEM_DROP_KB kB"
fi
kmemleak_new
echo "[KMEMLEAK] codec entries before=$kml0 after=$KML"
if [ "$KML" -gt "$kml0" ]; then
    test_result_record FAIL "kmemleak reports $((KML - kml0)) new unreferenced iris/venus object(s) after $done_iter encodes"
fi
scan_dmesg_errors "$OUT_DIR/dmesg_after" 'iris|venus|vpu' 'not a crash|non-fatal' || true
echo "[DMESG] access=${DMESG_ACCESS_STATUS:-unknown}"
if venc_dmesg_new "$OUT_DIR/dmesg_before" "$OUT_DIR/dmesg_after" "$OUT_DIR/dmesg_new.log"; then
    test_result_record FAIL "New kernel errors from the video codec driver during $done_iter encodes: $VENC_DMESG_FIRST"
fi
if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_record PASS "$done_iter encodes of $CODEC/$PROFILE/$RES/$RC at ${VENC_ROW_FPS:-unknown} fps all conformant, no leaked node holders or shell fds"
fi
test_result_finish
