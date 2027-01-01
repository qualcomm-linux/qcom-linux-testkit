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

TESTNAME="Video_V4L2_Encode_Error_Resilience_KPI"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

APP=""
APP_DIR=""
CODECS="avc hevc"
RESOLUTIONS="320x240 1280x720"
FRAMES="30"
TIMEOUT="120"
SLICES_TARGET="4"
SAMPLES="5"
MIN_FPS=""

usage() {
    cat <<EOF
Usage: $0 [options]
Measure multi-slice encode throughput with warm-up and median/min/max over several samples.
  --app <path>  iris_v4l2_test binary, otherwise the installed one
  --app-dir <dir>  Directory with a staged iris_v4l2_test, used when none is installed
  --codecs <list>  Space separated avc and/or hevc (default: $CODECS)
  --resolutions <list>  WxH list, for example "320x240 640x480 1280x720 1920x1080" (default: $RESOLUTIONS)
  --frames <n>  Frames per encode (default: $FRAMES)
  --timeout <s>  Per-encode deadline in seconds (default: $TIMEOUT)
  --slices-target <n>  Slices per frame, sets MaxMacroBlocksPerSlice=ceil(MBs/n) (default: $SLICES_TARGET)
  --samples <n>  Reported samples per case after one warm-up (default: $SAMPLES)
  --min-fps <fps>  Optional goal for the median, unset = no goal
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
            --samples) SAMPLES="$2" ;;
            --min-fps) MIN_FPS="$2" ;;
            *) test_result_finish FAIL "Unknown option=$1" ;;
        esac
        shift 2
    done
}

parse_args "$@"

if ! printf '%s\n' "$SLICES_TARGET" | grep -Eq '^[2-9]$|^[1-9][0-9]$'; then
    test_result_finish FAIL "--slices-target must be 2..99, got $SLICES_TARGET"
fi
if ! printf '%s\n' "$SAMPLES" | grep -Eq '^[1-9][0-9]?$'; then
    test_result_finish FAIL "--samples must be 1..99, got $SAMPLES"
fi
if [ -n "$MIN_FPS" ] && ! printf '%s\n' "$MIN_FPS" | grep -Eq '^[0-9]+(\.[0-9]+)?$'; then
    test_result_finish FAIL "--min-fps must be a number, got $MIN_FPS"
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

KPI_CSV="$OUT_DIR/kpi.csv"
printf '%s\n' "codec,resolution,sample,frames,elapsed_s,fps" >"$KPI_CSV"
mark=$(kernel_log_mark) || test_result_finish SKIP "KPI validation requires a readable kernel log"
RESULTS_TABLE="$OUT_DIR/kpi-summary.txt"
printf '%s\n' "codec resolution samples fps_min fps_median fps_max slices_check" >"$RESULTS_TABLE"
for codec in $CODECS; do
    for res in $RESOLUTIONS; do
        w=${res%x*}
        h=${res#*x}
        mbp=$(slice_param "$w" "$h")
        if ! ver_ctrl_in_range "$NODE" "$(ver_cid slice-mb)" "$mbp"; then
            test_result_record SKIP "$codec $res MaxMacroBlocksPerSlice=$mbp is outside the driver range $VER_RANGE on $NODE"
            continue
        fi
        prof=$(profile_of "$codec")
        s=0
        : >"$OUT_DIR/fps-$codec-$res.txt"
        failed=0
        # Sample 0 is the warm-up and is not reported.
        while [ "$s" -le "$SAMPLES" ]; do
            rc=0
            ver_slice_encode "kpi_${codec}_${res}_$s" "$codec" "$prof" "$w" "$h" "$FRAMES" "$NODE" "$mbp" || rc=$?
            if [ "$rc" -eq 3 ]; then
                test_result_finish SKIP "iris_v4l2_test does not accept the slice controls ($VER_NAME_SLICE_MODE/$VER_NAME_SLICE_MB), see README"
            elif [ "$rc" -ne 0 ]; then
                test_result_record FAIL "$codec $res sample $s invalid: $VER_WHY"
                failed=1
                break
            fi
            fps=$(awk -v f="$FRAMES" -v c="$VER_ELAPSED_CS" 'BEGIN { if (c < 1) c = 1; printf "%.2f", f * 100 / c }')
            note=""
            if [ "$s" -eq 0 ]; then
                note=" (warm-up, not reported)"
            fi
            log_info "$codec $res sample $s: $FRAMES frames in ${VER_ELAPSED_CS}cs = $fps fps$note"
            if [ "$s" -gt 0 ]; then
                printf '%s\n' "$fps" >>"$OUT_DIR/fps-$codec-$res.txt"
                printf '%s\n' "$codec,$res,$s,$FRAMES,$(awk -v c="$VER_ELAPSED_CS" 'BEGIN { printf "%.2f", c / 100 }'),$fps" >>"$KPI_CSV"
            fi
            s=$((s + 1))
        done
        if [ "$failed" -ne 0 ]; then
            continue
        fi
        sort -n "$OUT_DIR/fps-$codec-$res.txt" >"$OUT_DIR/fps-sorted.txt"
        n=$(wc -l <"$OUT_DIR/fps-sorted.txt" | tr -d ' ')
        fmin=$(head -n 1 "$OUT_DIR/fps-sorted.txt")
        fmax=$(tail -n 1 "$OUT_DIR/fps-sorted.txt")
        fmed=$(awk '{ v[NR] = $1 } END { if (NR % 2) print v[(NR + 1) / 2]; else printf "%.2f\n", (v[NR / 2] + v[NR / 2 + 1]) / 2 }' "$OUT_DIR/fps-sorted.txt")
        printf '%s\n' "$codec $res $n $fmin $fmed $fmax avc-exact,hevc-consistent" >>"$RESULTS_TABLE"
        if [ -n "$MIN_FPS" ] && ! awk -v v="$fmed" -v m="$MIN_FPS" 'BEGIN { exit !(v + 0 >= m + 0) }'; then
            test_result_record FAIL "$codec $res median $fmed fps is below the supplied goal MIN_FPS=$MIN_FPS (min $fmin, max $fmax over $n samples)"
        else
            test_result_record PASS "$codec $res multi-slice encode: median $fmed fps (min $fmin, max $fmax, $n samples, $FRAMES frames each, slices: avc exact, hevc per-frame consistency and model bound only)"
        fi
    done
done
log_info "KPI summary (fps = frames / wall time of iris_v4l2_test including open and close; workload AVC High / HEVC Main CBR 4 Mbps with MAX_MB slices):"
cat "$RESULTS_TABLE"
log_info "KPI samples: $KPI_CSV"
if mkdir -p "$PWD/results"; then
    cp "$KPI_CSV" "$PWD/results/$TESTNAME.csv"
    cp "$RESULTS_TABLE" "$PWD/results/$TESTNAME-summary.txt"
fi
kstat=0
ver_kernel_window "$mark" "$OUT_DIR/kernel-run.log" || kstat=$?
if [ "$kstat" -eq 1 ]; then
    test_result_record FAIL "codec stack logged kernel faults during the measurement, first: $VER_KFAULT"
elif [ "$kstat" -eq 2 ]; then
    test_result_record FAIL "kernel log became unreadable, the measurement window cannot be claimed clean"
fi
rm -f "${OUT_DIR:?}"/in_*.yuv
test_result_finish
