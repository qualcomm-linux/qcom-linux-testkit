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

TESTNAME="Video_V4L2_Encode_Rotate_Flip_KPI"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

APP=""
APP_DIR=""
CODECS="avc hevc"
RESOLUTIONS="1920x1080"
FRAMES="60"
SAMPLES="3"
TIMEOUT="300"
MIN_PSNR="25"
MIN_FPS=""
MIN_RATIO=""

usage() {
    cat <<EOT
Usage: $0 [options]
Measure encoder throughput (frames per second of tool wall time) unrotated and with rotate 90, after one warm-up encode, and report median/min/max in results/$TESTNAME/*.csv.
  --app <path>  iris_v4l2_test binary
  --app-dir <dir>  Staged iris_v4l2_test directory
  --codecs <list>  avc and/or hevc (default: $CODECS)
  --resolutions <list>  WxH list (default: $RESOLUTIONS)
  --frames <n>  Frames per encode (default: $FRAMES)
  --samples <n>  Timed samples per setting (default: $SAMPLES)
  --min-fps <fps>  Optional goal for the median of each setting (default: none)
  --min-ratio <r>  Optional goal for median rotated fps / unrotated fps, e.g. 0.8 (default: none)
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
        --samples) SAMPLES="$2" ;;
        --min-fps) MIN_FPS="$2" ;;
        --min-ratio) MIN_RATIO="$2" ;;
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
if ! bu_why=$(vrf_check_num --samples "$SAMPLES" '^[1-9][0-9]?$'); then
    test_result_finish FAIL "$bu_why"
fi
for kv in "$MIN_FPS" "$MIN_RATIO"; do
    if [ -n "$kv" ] && ! printf '%s\n' "$kv" | grep -Eq '^[0-9]+([.][0-9]+)?$'; then
        test_result_finish FAIL "--min-fps and --min-ratio must be numbers, got '$kv'"
    fi
done
bring_up

# stats <file>: "median min max" of one number per line.
stats() {
    sort -n "$1" | awk '{ v[NR] = $1 } END { if (NR == 0) exit 1; m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2; printf "%.2f %.2f %.2f\n", m, v[1], v[NR] }'
}

CSV="$OUT_DIR/kpi.csv"
echo "codec,resolution,rotate,median_fps,min_fps,max_fps,samples" >"$CSV"
for codec in $CODECS; do
    for res in $RESOLUTIONS; do
        w=${res%x*}
        h=${res#*x}
        med0=""
        for rot in 0 90; do
            setting="${codec}_${res}_r${rot}"
            warm="${setting}_warm"
            vrf_case "$warm" "$codec" "$(profile_of "$codec")" "$w" "$h" "$FRAMES" "$rot" 0 0 0 || true
            if [ "$(vrf_vfield "$warm" 1)" != PASS ]; then
                vrf_record "$warm"
                continue
            fi
            : >"$OUT_DIR/$setting.fps"
            s=1
            ok=1
            while [ "$s" -le "$SAMPLES" ]; do
                st="${setting}_s$s"
                vrf_case "$st" "$codec" "$(profile_of "$codec")" "$w" "$h" "$FRAMES" "$rot" 0 0 0 || true
                if [ "$(vrf_vfield "$st" 1)" != PASS ]; then
                    vrf_record "$st"
                    ok=0
                    break
                fi
                cs=$(vrf_vfield "$st" 3)
                fps=$(awk -v n="$FRAMES" -v c="$cs" 'BEGIN { if (c < 1) c = 1; printf "%.2f\n", n * 100 / c }')
                log_info "KPI sample $setting #$s: $FRAMES frames in $cs cs = $fps fps"
                echo "$fps" >>"$OUT_DIR/$setting.fps"
                s=$((s + 1))
            done
            if [ "$ok" -eq 0 ]; then
                continue
            fi
            read -r med mn mx <<EOT
$(stats "$OUT_DIR/$setting.fps")
EOT
            echo "$codec,$res,$rot,$med,$mn,$mx,$SAMPLES" >>"$CSV"
            log_info "KPI $setting ${w}x${h}: median=$med min=$mn max=$mx fps over $SAMPLES samples, build=$(uname -r)"
            if [ "$rot" -eq 0 ]; then med0=$med; fi
            if [ -n "$MIN_FPS" ] && ! awk -v v="$med" -v m="$MIN_FPS" 'BEGIN { exit !(v + 0 >= m + 0) }'; then
                test_result_record FAIL "$setting median $med fps is below the goal $MIN_FPS fps"
            else
                test_result_record PASS "$setting median=$med min=$mn max=$mx fps over $SAMPLES geometry-verified samples (pixels not compared)"
            fi
            if [ "$rot" -eq 90 ] && [ -n "$MIN_RATIO" ]; then
                if [ -z "$med0" ]; then
                    test_result_record FAIL "${codec}_${res} --min-ratio $MIN_RATIO requested but the unrotated baseline measurement is missing, ratio not evaluated"
                elif awk -v a="$med" -v b="$med0" -v m="$MIN_RATIO" 'BEGIN { exit !(b > 0 && a / b >= m + 0) }'; then
                    test_result_record PASS "${codec}_${res} rotated/unrotated median ratio $med/$med0 >= $MIN_RATIO"
                else
                    test_result_record FAIL "${codec}_${res} rotated/unrotated median ratio $med/$med0 is below $MIN_RATIO"
                fi
            fi
        done
    done
done
log_file_with_label "KPI-TABLE" "$CSV" 40
cp "$CSV" "$PWD/results/$TESTNAME/kpi.csv" 2>/dev/null || true
find "$OUT_DIR" \( -name '*.bit' -o -name 'in_*.yuv' \) -exec rm -f {} + 2>/dev/null
if [ "$TEST_RESULT_PASS_COUNT" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "No KPI sample completed: ${TEST_RESULT_FIRST_SKIP:-nothing selected}"
fi
test_result_finish
