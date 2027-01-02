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
WORKERS="auto"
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
  --workers <n>  Overlapping sessions: auto (default) detects the encoder capacity on the
                 DUT per codec and resolution, or 2..64 as an operator override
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
if [ "$WORKERS" != auto ] && { ! printf '%s\n' "$WORKERS" | grep -Eq '^[1-9][0-9]?$' || [ "$WORKERS" -lt 2 ] || [ "$WORKERS" -gt 64 ]; }; then
    test_result_finish FAIL "--workers must be auto or 2..64, got $WORKERS"
fi
for ft in $MIX; do
    if ! printf '%s\n' "$ft" | grep -Eq '^(0|90|180|270):[01]:[01]$'; then
        test_result_finish FAIL "--mix entry $ft is not rotate:hflip:vflip"
    fi
done
bring_up

# The session count is a DUT capacity. With auto the instance capacity of the
# encoder node is detected once (opens until the driver refuses), then per
# codec and resolution the number of sessions configured like the encode that
# the driver holds at once (session_cap); --workers N overrides both.
OPEN_CAP=""
OPEN_CAP_SOURCE=""
if [ "$WORKERS" = auto ]; then
    if ! video_m2m_open_cap "$VRF_NODE" "$OUT_DIR/opencap.log"; then
        log_file_with_label OPENCAP "$OUT_DIR/opencap.log" 20
        test_result_finish FAIL "Cannot detect the encoder instance capacity of $VRF_NODE: $VIDEO_OPEN_CAP_SOURCE"
    fi
    OPEN_CAP=$VIDEO_OPEN_CAP
    OPEN_CAP_SOURCE=$VIDEO_OPEN_CAP_SOURCE
fi

# session_cap <codec> <width> <height>
# Set CELL_WORKERS, CELL_SOURCE and CELL_STATE (run, skip or fail) for one
# codec and resolution. A load refusal (ENOMEM/ENOSPC at REQBUFS/STREAMON)
# after N held sessions gives N workers; a probe that cannot hold its first
# session, or any other errno, is a failure below capacity.
session_cap() {
    CELL_STATE=run
    if [ "$WORKERS" != auto ]; then
        CELL_WORKERS=$WORKERS
        CELL_SOURCE="cli --workers"
        return 0
    fi
    sc_log="$OUT_DIR/sesscap_${1}_${2}x${3}.log"
    sc_mark=$(kernel_log_mark) || sc_mark=""
    log_info "[run] $VRF_PY $VRF_CLIENT sessions $VRF_NODE $1 $2 $3 $OPEN_CAP (log $sc_log)"
    # streamed line by line to the console while the probe runs
    : >"$sc_log"
    "$VRF_PY" -u "$VRF_CLIENT" sessions "$VRF_NODE" "$1" "$2" "$3" "$OPEN_CAP" 2>&1 |
        while IFS= read -r sc_out || [ -n "$sc_out" ]; do
            printf '%s\n' "$sc_out" >>"$sc_log"
            log_info "[SESSCAP] $sc_out"
        done
    sc_line=$(grep '^SESSCAP ' "$sc_log" | tail -n 1)
    sc_n=$(printf '%s\n' "$sc_line" | sed -n 's/.* accepted=\([0-9]*\).*/\1/p')
    sc_n=${sc_n:-0}
    sc_why=$(printf '%s\n' "$sc_line" | sed -n 's/.*\(stage=[^ ]* errno=[^ ]*\).*/\1/p')
    CELL_WORKERS=$sc_n
    case "$sc_line" in
        "SESSCAP status=all "*)
            CELL_SOURCE="detected instance capacity, $OPEN_CAP_SOURCE; the driver held all $sc_n configured sessions of ${2}x${3} $1"
            ;;
        "SESSCAP status=refused "*)
            CELL_SOURCE="detected, configured session $((sc_n + 1)) of ${2}x${3} $1 refused for load at $sc_why (instance capacity: $OPEN_CAP_SOURCE)"
            if [ "$sc_n" -lt 1 ]; then
                CELL_STATE=fail
            fi
            ;;
        *)
            CELL_SOURCE="the configured-session probe failed after $sc_n held sessions: ${sc_line:-no SESSCAP line} (instance capacity: $OPEN_CAP_SOURCE)"
            CELL_STATE=fail
            ;;
    esac
    # Whatever the probe status, fewer than two held sessions cannot overlap
    # (an instance capacity of 1, or one configured session of this size).
    if [ "$CELL_STATE" = run ] && [ "$CELL_WORKERS" -lt 2 ]; then
        CELL_STATE=skip
    fi
    # The probe closed its sessions; a driver can count a started session
    # until its firmware close completes, so the workers start only once the
    # node offers that many instances again (bounded).
    if [ "$CELL_STATE" = run ] && [ "$WORKERS" = auto ] &&
        ! video_m2m_wait_open_cap "$VRF_NODE" "$CELL_WORKERS" 15 "$OUT_DIR/reopen_${1}_${2}x${3}.log"; then
        CELL_SOURCE="$CELL_SOURCE; 15 s after the probe closed its sessions the driver still accepted only $VIDEO_OPEN_CAP of $CELL_WORKERS opens ($VIDEO_OPEN_CAP_SOURCE): closed sessions stay counted"
        CELL_STATE=fail
    fi
    if [ "$CELL_STATE" = fail ] && [ -n "$sc_mark" ]; then
        kernel_log_since "$sc_mark" "$OUT_DIR/sesscap_${1}_${2}x${3}.kernel.log" || true
        grep -E 'iris|venus|vidc|v4l2|vb2' "$OUT_DIR/sesscap_${1}_${2}x${3}.kernel.log" 2>/dev/null |
            tail -n 20 >"$OUT_DIR/sesscap_${1}_${2}x${3}.kernel.codec" || true
        log_file_with_label SESSCAP-KERNEL "$OUT_DIR/sesscap_${1}_${2}x${3}.kernel.codec" 20
    fi
}

mix_at() {
    ma_i=$(($1 % $(echo "$MIX" | wc -w) + 1))
    echo "$MIX" | awk -v i="$ma_i" '{ print $i }'
}

CONCURRENT_CELLS=0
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
        session_cap "$codec" "$w" "$h"
        log_info "[config] ${codec}_${res} workers=$CELL_WORKERS source=$CELL_SOURCE"
        case "$CELL_STATE" in
            fail)
                test_result_record FAIL "${codec}_${res}: the encoder refused a configured session below its capacity ($CELL_SOURCE), see $OUT_DIR/sesscap_${codec}_${res}.log"
                continue
                ;;
            skip)
                test_result_record SKIP "${codec}_${res}: the encoder holds only $CELL_WORKERS session(s) of this size at once ($CELL_SOURCE), no concurrent sessions are offered"
                continue
                ;;
        esac
        PIDS=""
        i=0
        while [ "$i" -lt "$CELL_WORKERS" ]; do
            ft=$(mix_at "$i")
            rot=${ft%%:*}
            rest=${ft#*:}
            tag="${codec}_${res}_w${i}_r${rot}_h${rest%:*}_v${rest#*:}"
            log_info "start worker $i: $tag"
            (
                vrf_case "$tag" "$codec" "$(profile_of "$codec")" "$w" "$h" "$FRAMES" "$rot" "${rest%:*}" "${rest#*:}" 2 >"$OUT_DIR/$tag.out" 2>&1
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
            log_info "worker $i pid=$pid exit=$wrc encode verdict=$(vrf_vfield "$tag" 1)"
            i=$((i + 1))
        done
        # The pixel checks decode on the same codec, so they run after every
        # overlapping encode ended: the workers held only encoder sessions.
        i=0
        judged=0
        while [ "$i" -lt "$CELL_WORKERS" ]; do
            ft=$(mix_at "$i")
            rot=${ft%%:*}
            rest=${ft#*:}
            tag="${codec}_${res}_w${i}_r${rot}_h${rest%:*}_v${rest#*:}"
            vrf_case_pixels "$tag" "$codec" "$w" "$h" "$FRAMES" "$rot" "${rest%:*}" "${rest#*:}" || true
            # as vrf_record: anything but SKIP (a missing verdict too) is judged
            case "$(vrf_vfield "$tag" 1)" in
                SKIP) ;;
                *) judged=$((judged + 1)) ;;
            esac
            vrf_record "$tag"
            i=$((i + 1))
        done
        # a cell counts only when at least two overlapping encodes were judged
        if [ "$judged" -ge 2 ]; then
            CONCURRENT_CELLS=$((CONCURRENT_CELLS + 1))
        else
            log_info "${codec}_${res}: only $judged of $CELL_WORKERS overlapping encodes were judged (the others SKIPped), the cell is not a concurrency result"
        fi
        # sessions did not share state: every worker's own transform was verified above
    done
done
find "$OUT_DIR" \( -name '*.nv12' -o -name 'in_*.yuv' \) -exec rm -f {} + 2>/dev/null
# The sequential rotate=90 pins are evidence, not the concurrency result: a
# run in which no cell overlapped two sessions never ends PASS.
if [ "$CONCURRENT_CELLS" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No cell ran overlapping sessions: ${TEST_RESULT_FIRST_SKIP:-nothing selected}"
fi
test_result_finish
