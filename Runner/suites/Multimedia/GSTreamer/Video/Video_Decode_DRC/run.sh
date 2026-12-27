#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Functional validation of dynamic resolution change (DRC) in the V4L2 hardware
# video decoders through GStreamer for H.264, HEVC and VP9: ordered caps
# transitions, frames after every change and the total frame count.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_gstreamer.sh"
# shellcheck disable=SC1090,SC1091
[ -f "$TOOLS/lib_video.sh" ] && . "$TOOLS/lib_video.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_video_drc.sh"

TESTNAME="Video_Decode_DRC"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CODECS="h264,h265,vp9"
SEQUENCES="all"
FRAMES=30
STACK="auto"
CLIP_PATH=""
TIMEOUT=180
BUDGET=1500

usage() {
    cat <<EOF
Usage: $0 [--codecs LIST] [--sequences LIST|all] [--frames N] [--stack S]
          [--clip-path PATH] [--timeout SEC] [--budget SEC] [--help]

  --codecs      Comma list of h264,h265,vp9 (default $CODECS).
  --sequences   Space or comma list of DRC sequences, or all (default all):
                $VDRC_SEQUENCES
  --frames      Frames per segment of a built H.264/HEVC stream (default $FRAMES).
  --stack       upstream, downstream or auto (default $STACK).
  --clip-path   VP9 resize clips (file or directory, *resiz*.webm|ivf).
  --timeout     Bound of one encode or decode run in seconds (default $TIMEOUT).
  --budget      Total seconds after which no new case is started; the cases
                left are recorded as SKIP with their names (default $BUDGET).
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --codecs|--sequences|--frames|--stack|--clip-path|--timeout|--budget)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --codecs) CODECS=$2 ;;
                    --sequences) SEQUENCES=$2 ;;
                    --frames) FRAMES=$2 ;;
                    --stack) STACK=$2 ;;
                    --clip-path) CLIP_PATH=$2 ;;
                    --timeout) TIMEOUT=$2 ;;
                    --budget) BUDGET=$2 ;;
                esac
                shift 2
                ;;
            --help|-h)
                usage
                test_result_finish SKIP "usage requested"
                ;;
            *) return 1 ;;
        esac
    done
    vdrc_positive_int "$FRAMES" || return 1
    vdrc_positive_int "$TIMEOUT" || return 1
    vdrc_positive_int "$BUDGET" || return 1
    case "$STACK" in upstream|downstream|auto) ;; *) return 1 ;; esac
    for pa_c in $(printf '%s' "$CODECS" | tr ',' ' '); do
        vdrc_codec_valid "$pa_c" || return 1
    done
    if [ "$SEQUENCES" = all ]; then
        SEQUENCES="$VDRC_SEQUENCES"
    fi
    SEQUENCES=$(printf '%s' "$SEQUENCES" | tr ',' ' ')
    for pa_s in $SEQUENCES; do
        vdrc_sequence_sizes "$pa_s" >/dev/null || return 1
    done
    return 0
}

on_signal() {
    vdrc_load_stop
    test_result_finish FAIL "$TESTNAME interrupted by signal"
}
trap on_signal HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $*"
fi

if ! check_dependencies "$GSTBIN" "$GSTINSPECT" awk grep sed; then
    test_result_finish SKIP "missing GStreamer or shell tools"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
vdrc_evidence_init "$OUT_DIR"
STACK=$(vdrc_detect_stack "$STACK")
log_info "Test: $TESTNAME stack=$STACK evidence=$OUT_DIR"
vdrc_kernel_begin

log_info "codecs=$CODECS frames=$FRAMES timeout=${TIMEOUT}s sequences: $SEQUENCES"
STREAM_DIR="$OUT_DIR/streams"
mkdir -p "$STREAM_DIR"
ran=0
T_START=$(get_monotonic_seconds)

for codec in $(printf '%s' "$CODECS" | tr ',' ' '); do
    if [ "$codec" = vp9 ]; then
        continue
    fi
    for seq in $SEQUENCES; do
        if [ $(($(get_monotonic_seconds) - T_START)) -ge "$BUDGET" ]; then
            test_result_record SKIP "$codec $seq: time budget of ${BUDGET}s used up, case not started (raise --budget or select fewer --sequences)"
            continue
        fi
        log_info "=== $codec $seq ($(vdrc_sequence_sizes "$seq")) ==="
        if vdrc_case "$codec" "$seq" "$FRAMES" "$STREAM_DIR" true "" "$TIMEOUT" "$STACK"; then
            ran=$((ran + 1))
        fi
        test_result_record "$VDRC_STATUS" "$codec $seq: $VDRC_MSG"
    done
done

case ",$CODECS," in
    *,vp9,*)
        vdrc_codec_ready vp9
        rc=$?
        if [ "$rc" -eq 2 ]; then
            test_result_record FAIL "vp9: $VDRC_REASON"
        elif [ "$rc" -eq 1 ]; then
            test_result_record SKIP "vp9: $VDRC_REASON"
        else
            clips=$(vdrc_find_vp9_clips "$CLIP_PATH")
            if [ -z "$clips" ]; then
                test_result_record SKIP "vp9: no resize clip (*resiz*.webm|ivf) under VIDEO_CLIP_PATH='$CLIP_PATH'"
            fi
            for clip in $clips; do
                base=$(basename "$clip")
                log_info "=== vp9 $base ==="
                ref=""
                if has_element vp9dec; then
                    front=$(vdrc_front vp9 "$clip")
                    vdrc_run_decode "$front" vp9dec "" fakesink false "$OUT_DIR/ref_$base.log" "$TIMEOUT"
                    vdrc_table "$OUT_DIR/ref_$base.log" >"$OUT_DIR/ref_$base.tbl"
                    ref="$OUT_DIR/ref_$base.tbl"
                else
                    log_info "no vp9dec software decoder: frame counts are not cross-checked for $base"
                fi
                front=$(vdrc_front vp9 "$clip")
                vdrc_run_decode "$front" "$VDRC_DEC" "$(gstreamer_v4l2_decoder_args "$STACK")" "$(vdrc_sink_element)" true "$OUT_DIR/vp9_$base.log" "$TIMEOUT"
                rc=$?
                if vdrc_analyze "$OUT_DIR/vp9_$base.log" "$rc" "" 0 "$ref"; then
                    ran=$((ran + 1))
                    test_result_record PASS "vp9 $base: $VDRC_MSG"
                else
                    tail -n 15 "$OUT_DIR/vp9_$base.log" | cut -c 1-300
                    test_result_record FAIL "vp9 $base: $VDRC_MSG"
                fi
            done
        fi
        ;;
esac

vdrc_kernel_scan "$OUT_DIR"
if [ "$ran" -eq 0 ] && [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
    test_result_finish SKIP "no DRC case could run: ${TEST_RESULT_FIRST_SKIP:-nothing selected}"
fi
test_result_finish
