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

TESTNAME="Video_V4L2_Encode_Error_Resilience_Stability"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

APP=""
APP_DIR=""
CODECS="avc hevc"
RESOLUTIONS="320x240 1280x720"
FRAMES="30"
TIMEOUT="120"
SLICES_TARGET="4"
ITERATIONS="20"
DURATION="0"

usage() {
    cat <<EOF
Usage: $0 [options]
Repeat multi-slice encodes and check function and resource health on every iteration.
  --app <path>  iris_v4l2_test binary, otherwise the installed one
  --app-dir <dir>  Directory with a staged iris_v4l2_test, used when none is installed
  --codecs <list>  Space separated avc and/or hevc (default: $CODECS)
  --resolutions <list>  WxH list, for example "320x240 640x480 1280x720 1920x1080" (default: $RESOLUTIONS)
  --frames <n>  Frames per encode (default: $FRAMES)
  --timeout <s>  Per-encode deadline in seconds (default: $TIMEOUT)
  --slices-target <n>  Slices per frame, sets MaxMacroBlocksPerSlice=ceil(MBs/n) (default: $SLICES_TARGET)
  --iterations <n>  Encode iterations (default: $ITERATIONS)
  --duration <s>  Stop after this many seconds even if iterations remain, 0 = off (default: $DURATION)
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
            --slices-target) SLICES_TARGET="$2" ;;
            --iterations) ITERATIONS="$2" ;;
            --duration) DURATION="$2" ;;
            *) test_result_finish FAIL "Unknown option=$1" ;;
        esac
        shift 2
    done
}

parse_args "$@"

if ! printf '%s\n' "$SLICES_TARGET" | grep -Eq '^[2-9]$|^[1-9][0-9]$'; then
    test_result_finish FAIL "--slices-target must be 2..99, got $SLICES_TARGET"
fi
if ! printf '%s\n' "$ITERATIONS" | grep -Eq '^[1-9][0-9]{0,4}$' || ! printf '%s\n' "$DURATION" | grep -Eq '^[0-9]{1,6}$'; then
    test_result_finish FAIL "--iterations must be a positive number and --duration a number of seconds"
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

NODE=$(ver_find_node "$(ver_cid slice-mode)" "$(ver_cid slice-mb)" | awk '{ print $1 }')
log_info "Encoder node with slice mode+max MB control: ${NODE:-none}"
if [ -z "$NODE" ]; then
    test_result_finish SKIP "No /dev/video encoder node answers VIDIOC_QUERYCTRL for V4L2_CID_MPEG_VIDEO_MULTI_SLICE_MODE (0x9909dd) and MAX_MB (0x9909dc), the active codec stack does not expose multi-slice"
fi
# nth_word <n> <word>...: the nth (0-based, wrapping) word.
nth_word() {
    nw_n=$1
    shift
    nw_cnt=$#
    nw_i=$((nw_n % nw_cnt))
    shift "$nw_i"
    printf '%s\n' "$1"
}
profile_of() {
    case "$1" in
        avc) echo HIGH ;;
        *) echo MAIN ;;
    esac
}
slice_param() {
    sp_mbs=$(ver_mbs "$1" "$2")
    echo $(((sp_mbs + SLICES_TARGET - 1) / SLICES_TARGET))
}

for sv_codec in $CODECS; do
    for sv_res in $RESOLUTIONS; do
        sv_mbp=$(slice_param "${sv_res%x*}" "${sv_res#*x}")
        if ! ver_ctrl_in_range "$NODE" "$(ver_cid slice-mb)" "$sv_mbp"; then
            test_result_finish SKIP "$sv_codec $sv_res MaxMacroBlocksPerSlice=$sv_mbp is outside the driver range $VER_RANGE on $NODE"
        fi
    done
done

fd_count() {
    fc_n=0
    for fc_f in "/proc/$$/fd"/*; do
        if [ -e "$fc_f" ] || [ -L "$fc_f" ]; then
            fc_n=$((fc_n + 1))
        fi
    done
    echo "$fc_n"
}
proc_count() {
    pc_n=0
    for pc_f in /proc/[0-9]*; do
        if [ -d "$pc_f" ]; then
            pc_n=$((pc_n + 1))
        fi
    done
    echo "$pc_n"
}
meminfo_kb() { awk -v k="$1:" '$1 == k { print $2 }' /proc/meminfo; }

DEVICE_BEFORE=$(video_codec_device 2>/dev/null || true)
mark=$(kernel_log_mark) || test_result_finish SKIP "Stability validation requires a readable kernel log"
FD0=$(fd_count)
PROC0=$(proc_count)
MEM0=$(meminfo_kb MemAvailable)
SLAB0=$(meminfo_kb Slab)
log_info "Baseline: fds=$FD0 processes=$PROC0 MemAvailable=${MEM0}kB Slab=${SLAB0}kB codec-device=${DEVICE_BEFORE:-unknown}"
T0=$(ver_uptime_cs)
i=0
printf '%s\n' "iter codec resolution elapsed_cs fds procs MemAvailable_kB Slab_kB result"
while [ "$i" -lt "$ITERATIONS" ]; do
    if [ "$DURATION" -gt 0 ] && [ "$i" -gt 0 ] && [ $((($(ver_uptime_cs) - T0) / 100)) -ge "$DURATION" ]; then
        log_info "DURATION=${DURATION}s reached after $i iterations"
        break
    fi
    # shellcheck disable=SC2086 # Word lists.
    codec=$(nth_word "$i" $CODECS)
    # shellcheck disable=SC2086 # Word lists.
    res=$(nth_word "$i" $RESOLUTIONS)
    w=${res%x*}
    h=${res#*x}
    rc=0
    ver_slice_encode "it${i}_${codec}_${res}" "$codec" "$(profile_of "$codec")" "$w" "$h" "$FRAMES" "$NODE" "$(slice_param "$w" "$h")" || rc=$?
    printf '%s\n' "$i $codec $res ${VER_ELAPSED_CS:-0} $(fd_count) $(proc_count) $(meminfo_kb MemAvailable) $(meminfo_kb Slab) rc=$rc"
    if [ "$rc" -eq 3 ]; then
        test_result_record SKIP "iteration $i: iris_v4l2_test does not accept the slice controls ($VER_NAME_SLICE_MODE/$VER_NAME_SLICE_MB), see README"
        test_result_finish SKIP "$TEST_RESULT_FIRST_SKIP"
    elif [ "$rc" -ne 0 ]; then
        test_result_record FAIL "first failing iteration $i ($codec $res): $VER_WHY"
        break
    fi
    i=$((i + 1))
done
DONE_ITERS=$i
FD1=$(fd_count)
PROC1=$(proc_count)
MEM1=$(meminfo_kb MemAvailable)
SLAB1=$(meminfo_kb Slab)
log_info "End: iterations=$DONE_ITERS fds=$FD1 (start $FD0) processes=$PROC1 (start $PROC0) MemAvailable=${MEM1}kB (start ${MEM0}kB) Slab=${SLAB1}kB (start ${SLAB0}kB), memory is informational (system-wide counters)"
if [ "$FD1" -gt "$FD0" ]; then
    test_result_record FAIL "open file descriptors of the runner grew from $FD0 to $FD1 over $DONE_ITERS iterations"
fi
if [ "$PROC1" -gt $((PROC0 + 5)) ]; then
    test_result_record FAIL "process count grew from $PROC0 to $PROC1 over $DONE_ITERS iterations, iris_v4l2_test processes are leaking"
fi
if [ -n "$DEVICE_BEFORE" ]; then
    DEVICE_AFTER=$(video_codec_device 2>/dev/null || true)
    if [ "$DEVICE_AFTER" != "$DEVICE_BEFORE" ]; then
        test_result_record FAIL "codec device $DEVICE_BEFORE is no longer the bound unique codec device after the run (now ${DEVICE_AFTER:-none})"
    fi
fi
kstat=0
ver_kernel_window "$mark" "$OUT_DIR/kernel-run.log" || kstat=$?
if [ "$kstat" -eq 1 ]; then
    test_result_record FAIL "codec stack logged kernel faults during the $DONE_ITERS iterations, first: $VER_KFAULT"
elif [ "$kstat" -eq 2 ]; then
    test_result_record FAIL "kernel log became unreadable during the run, cannot claim a clean window"
fi
rm -f "${OUT_DIR:?}"/in_*.yuv
if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_record PASS "$DONE_ITERS encode iterations: every AVC stream had the exact slice count and every HEVC stream a constant per-frame count within the model bound (exact HEVC count is asserted only by MultiSlice_Validation), fds $FD0->$FD1, processes $PROC0->$PROC1, codec device bound, no kernel fault"
fi
test_result_finish
