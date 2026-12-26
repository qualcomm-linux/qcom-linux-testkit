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

TESTNAME="Video_V4L2_Encode_Rotate_Flip_Concurrency"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

APP=""
APP_DIR=""
CODECS="avc hevc"
RESOLUTIONS="1280x720"
FRAMES="20"
WORKERS="3"
TIMEOUT="300"
MIN_PSNR="25"
# per-worker rotate:hflip:vflip, assigned round robin, the first is the unrotated reference
MIX="0:0:0 90:0:0 180:1:0 270:0:1"

usage() {
    cat <<EOT
Usage: $0 [options]
Run --workers encoder sessions at the same time with different rotate/flip settings (an unrotated one among them) and verify each output's geometry, PSNR against its own transformed input, and a clean kernel log.
  --app <path>  iris_v4l2_test binary
  --app-dir <dir>  Staged iris_v4l2_test directory
  --codecs <list>  avc and/or hevc (default: $CODECS)
  --resolutions <list>  WxH list (default: $RESOLUTIONS)
  --frames <n>  Frames per encode (default: $FRAMES)
  --workers <n>  Overlapping sessions, 2..8 (default: $WORKERS)
  --mix <list>  rotate:hflip:vflip entries assigned round robin (default: $MIX)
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
        --workers) WORKERS="$2" ;;
        --mix) MIX="$2" ;;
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
if ! printf '%s\n' "$WORKERS" | grep -Eq '^[2-8]$'; then
    test_result_finish FAIL "--workers must be 2..8, got $WORKERS"
fi
for ft in $MIX; do
    if ! printf '%s\n' "$ft" | grep -Eq '^(0|90|180|270):[01]:[01]$'; then
        test_result_finish FAIL "--mix entry $ft is not rotate:hflip:vflip"
    fi
done
bring_up

mix_at() {
    ma_i=$(($1 % $(echo "$MIX" | wc -w) + 1))
    echo "$MIX" | awk -v i="$ma_i" '{ print $i }'
}

for codec in $CODECS; do
    for res in $RESOLUTIONS; do
        w=${res%x*}
        h=${res#*x}
        # one shared input, generated before the sessions start
        if ! vrf_input "$w" "$h" "$FRAMES" >/dev/null; then
            test_result_record FAIL "${codec}_${res} cannot generate the input"
            continue
        fi
        # learn the rotate=90 direction once and sequentially, so the overlapping
        # 90 and 270 workers are both checked against one convention
        case " $MIX " in
        *" 90:"* | *" 270:"*)
            pin="${codec}_${res}_pin_r90"
            vrf_case "$pin" "$codec" "$(profile_of "$codec")" "$w" "$h" "$FRAMES" 90 0 0 1 >"$OUT_DIR/$pin.out" 2>&1
            log_file_with_label "PIN-$pin" "$OUT_DIR/$pin.out" 20
            vrf_record "$pin"
            ;;
        esac
        PIDS=""
        i=0
        while [ "$i" -lt "$WORKERS" ]; do
            ft=$(mix_at "$i")
            rot=${ft%%:*}
            rest=${ft#*:}
            tag="${codec}_${res}_w${i}_r${rot}_h${rest%:*}_v${rest#*:}"
            log_info "start worker $i: $tag"
            (
                vrf_case "$tag" "$codec" "$(profile_of "$codec")" "$w" "$h" "$FRAMES" "$rot" "${rest%:*}" "${rest#*:}" 1 >"$OUT_DIR/$tag.out" 2>&1
            ) &
            PIDS="$PIDS $!"
            i=$((i + 1))
        done
        # each worker is waited for individually, a missing status is a failure
        i=0
        for pid in $PIDS; do
            wrc=0
            wait "$pid" || wrc=$?
            ft=$(mix_at "$i")
            rot=${ft%%:*}
            rest=${ft#*:}
            tag="${codec}_${res}_w${i}_r${rot}_h${rest%:*}_v${rest#*:}"
            log_file_with_label "WORKER-$tag" "$OUT_DIR/$tag.out" 40
            vrf_record "$tag"
            log_info "worker $i pid=$pid exit=$wrc verdict=$(vrf_vfield "$tag" 1)"
            i=$((i + 1))
        done
        # sessions did not share state: every worker's own transform was verified above
    done
done
find "$OUT_DIR" \( -name '*.nv12' -o -name 'in_*.yuv' \) -exec rm -f {} + 2>/dev/null
if [ "$TEST_RESULT_PASS_COUNT" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish SKIP "No concurrent case ran: ${TEST_RESULT_FIRST_SKIP:-nothing selected}"
fi
test_result_finish
