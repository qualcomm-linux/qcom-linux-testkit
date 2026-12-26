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

TESTNAME="Video_V4L2_Encode_Rotate_Flip_Stability"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

APP=""
APP_DIR=""
CODECS="avc hevc"
RESOLUTIONS="1280x720"
FRAMES="12"
ITERATIONS="8"
TIMEOUT="180"
MIN_PSNR="25"
CYCLE="0:0:0 90:0:0 180:0:0 270:0:0 0:1:0 0:0:1 90:1:1"

usage() {
    cat <<EOT
Usage: $0 [options]
Repeat encode sessions cycling through rotate/flip settings, check geometry and kernel log every iteration, PSNR on the first and last, and that no process, file descriptor or encoder node state is left behind.
  --app <path>  iris_v4l2_test binary
  --app-dir <dir>  Staged iris_v4l2_test directory
  --codecs <list>  avc and/or hevc (default: $CODECS)
  --resolutions <list>  WxH list (default: $RESOLUTIONS)
  --frames <n>  Frames per encode (default: $FRAMES)
  --iterations <n>  Encodes per codec and resolution (default: $ITERATIONS)
  --cycle <list>  rotate:hflip:vflip entries cycled (default: $CYCLE)
  --timeout <s>  Per-encode deadline (default: $TIMEOUT)
  --min-psnr <dB>  PSNR goal (default: $MIN_PSNR)
EOT
}

set_option() {
    case "$1" in
        --app) APP="$2" ;;
        --app-dir) APP_DIR="$2" ;;
        --codecs) CODECS="$2" ;;
        --resolutions) RESOLUTIONS="$2" ;;
        --frames) FRAMES="$2" ;;
        --iterations) ITERATIONS="$2" ;;
        --cycle) CYCLE="$2" ;;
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
if ! bu_why=$(vrf_check_num --iterations "$ITERATIONS" '^[1-9][0-9]{0,3}$'); then
    test_result_finish FAIL "$bu_why"
fi
for ft in $CYCLE; do
    if ! printf '%s\n' "$ft" | grep -Eq '^(0|90|180|270):[01]:[01]$'; then
        test_result_finish FAIL "--cycle entry $ft is not rotate:hflip:vflip"
    fi
done
bring_up

# health_snapshot <file>: fds of this shell, encoder processes and memory.
health_snapshot() {
    {
        echo "fds=$(find /proc/$$/fd -type l 2>/dev/null | wc -l)"
        # by process name: -f would also match this run.sh when --app names the binary
        echo "encoders=$(pgrep -x iris_v4l2_test 2>/dev/null | wc -l)"
        echo "memavail_kb=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)"
        echo "slab_kb=$(awk '/^Slab:/ { print $2 }' /proc/meminfo)"
    } >"$1"
}

ncycle=$(echo "$CYCLE" | wc -w)
for codec in $CODECS; do
    for res in $RESOLUTIONS; do
        w=${res%x*}
        h=${res#*x}
        health_snapshot "$OUT_DIR/health.start"
        it=1
        bad=0
        while [ "$it" -le "$ITERATIONS" ]; do
            ft=$(echo "$CYCLE" | awk -v i="$(((it - 1) % ncycle + 1))" '{ print $i }')
            rot=${ft%%:*}
            rest=${ft#*:}
            px=0
            if [ "$it" -eq 1 ] || [ "$it" -eq "$ITERATIONS" ]; then px=1; fi
            tag="${codec}_${res}_it${it}_r${rot}_h${rest%:*}_v${rest#*:}"
            vrf_case "$tag" "$codec" "$(profile_of "$codec")" "$w" "$h" "$FRAMES" "$rot" "${rest%:*}" "${rest#*:}" "$px" || true
            log_info "iteration $it/$ITERATIONS $tag verdict=$(vrf_vfield "$tag" 1) reason=$(vrf_vfield "$tag" 2)"
            if [ "$(vrf_vfield "$tag" 1)" != PASS ]; then
                vrf_record "$tag"
                bad=1
                break
            fi
            rm -f "${OUT_DIR:?}/$tag.bit" "${OUT_DIR:?}/$tag.nv12"
            it=$((it + 1))
        done
        health_snapshot "$OUT_DIR/health.end"
        log_file_with_label "HEALTH-start" "$OUT_DIR/health.start" 10
        log_file_with_label "HEALTH-end" "$OUT_DIR/health.end" 10
        if [ "$bad" -eq 1 ]; then
            continue
        fi
        fds0=$(vrf_stat "$OUT_DIR/health.start" fds)
        fds1=$(vrf_stat "$OUT_DIR/health.end" fds)
        enc1=$(vrf_stat "$OUT_DIR/health.end" encoders)
        if [ "$fds1" -gt "$fds0" ]; then
            test_result_record FAIL "${codec}_${res} open file descriptors grew from $fds0 to $fds1 over $ITERATIONS iterations"
        elif [ "$enc1" -ne 0 ]; then
            test_result_record FAIL "${codec}_${res} $enc1 iris_v4l2_test process(es) left running after $ITERATIONS iterations"
        else
            test_result_record PASS "${codec}_${res} $ITERATIONS iterations over [$CYCLE] passed, fds $fds0 -> $fds1, no leftover encoder process, memavail_kb $(vrf_stat "$OUT_DIR/health.start" memavail_kb) -> $(vrf_stat "$OUT_DIR/health.end" memavail_kb), slab_kb $(vrf_stat "$OUT_DIR/health.start" slab_kb) -> $(vrf_stat "$OUT_DIR/health.end" slab_kb) (reported, not gated)"
        fi
    done
done
find "$OUT_DIR" -name 'in_*.yuv' -exec rm -f {} + 2>/dev/null
if [ "$TEST_RESULT_PASS_COUNT" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "No iteration ran: ${TEST_RESULT_FIRST_SKIP:-nothing selected}"
fi
test_result_finish
