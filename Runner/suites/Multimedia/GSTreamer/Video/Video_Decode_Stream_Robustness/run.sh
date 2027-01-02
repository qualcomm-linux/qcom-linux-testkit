#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Video decode stream robustness: non-standard containers, sizes, timestamps and
# damaged streams through the V4L2 hardware decoders (gst-launch-1.0).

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
. "$TOOLS/lib_gstreamer.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video_robustness.sh"
if [ -f "$TOOLS/lib_video.sh" ]; then
    # shellcheck disable=SC1091
    . "$TOOLS/lib_video.sh"
fi

TESTNAME="Video_Decode_Stream_Robustness"
RES_FILE="$PWD/$TESTNAME.res"
# shellcheck disable=SC2034 # used by lib_video_robustness.sh (vdsr_setup, kernel_check)
RESULTS_DIR="$PWD/results/$TESTNAME"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

CLIP_PATH="${VIDEO_CLIP_PATH:-}"
CODECS="${VIDEO_CODECS:-h264,h265,vp9}"
CASES="${VIDEO_CASES:-}"
FRAMES="${VIDEO_FRAMES:-60}"
FPS="${VIDEO_FRAMERATE:-30}"
ROW_TIMEOUT="${VIDEO_ROW_TIMEOUT:-60}"
SEEK_COUNT="${VIDEO_SEEK_COUNT:-10}"
SEEK_SEED="${VIDEO_SEEK_SEED:-1955}"
DECODER_ARGS="${VIDEO_DECODER_ARGS:-auto}"
KEEP_WORK="${VIDEO_KEEP_WORK:-0}"
GST_DBG="${VIDEO_GST_DEBUG:-2}"
WORK_DIR=""
SEEK_HELPER="$TOOLS/video_stream_client.py"
FAULT_MODULE_RE="${VIDEO_FAULT_MODULE_RE:-qcom-iris|iris_|qcom-venus|venus_core|venus|v4l2|vb2_|videobuf2|video-codec}"
ROW_COUNT=0

# usage
# Print the supported options and their environment defaults. Returns 0.
usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --clip-path PATH      lab clips: file, directory or tar archive such as the" \
        "                        video_clips_iris.tar.gz clip pack (VIDEO_CLIP_PATH)" \
        "  --codecs LIST         h264,h265,vp9 subset (VIDEO_CODECS)" \
        "  --cases LIST          comma list of row-name substrings (VIDEO_CASES)" \
        "  --frames N            frames per generated clip (VIDEO_FRAMES)" \
        "  --framerate N         generated clip rate (VIDEO_FRAMERATE)" \
        "  --timeout SECONDS     per-pipeline bound (VIDEO_ROW_TIMEOUT)" \
        "  --seek-count N        flush seeks per seek row, 0 disables (VIDEO_SEEK_COUNT)" \
        "  --seek-seed N         seed of the random seek positions (VIDEO_SEEK_SEED)" \
        "  --decoder-args ARGS   extra decoder properties, auto or none (VIDEO_DECODER_ARGS)" \
        "  --keep-work 0|1       keep generated clips (VIDEO_KEEP_WORK)" \
        "  --gst-debug LEVEL     GST_DEBUG level (VIDEO_GST_DEBUG)" \
        "  -h, --help"
}

# need_value <option> <remaining-arg-count>
# Fail the run with a published result when an option lacks its value.
need_value() {
    if [ "$2" -lt 2 ]; then
        usage
        test_result_finish FAIL "option $1 needs a value"
    fi
}

# parse_args [OPTIONS...]
# Apply CLI overrides; an unknown option or bad number publishes FAIL.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --clip-path) need_value "$1" "$#"; CLIP_PATH="$2"; shift 2 ;;
            --codecs) need_value "$1" "$#"; CODECS="$2"; shift 2 ;;
            --cases) need_value "$1" "$#"; CASES="$2"; shift 2 ;;
            --frames) need_value "$1" "$#"; FRAMES="$2"; shift 2 ;;
            --framerate) need_value "$1" "$#"; FPS="$2"; shift 2 ;;
            --timeout) need_value "$1" "$#"; ROW_TIMEOUT="$2"; shift 2 ;;
            --seek-count) need_value "$1" "$#"; SEEK_COUNT="$2"; shift 2 ;;
            --seek-seed) need_value "$1" "$#"; SEEK_SEED="$2"; shift 2 ;;
            --decoder-args) need_value "$1" "$#"; DECODER_ARGS="$2"; shift 2 ;;
            --keep-work) need_value "$1" "$#"; KEEP_WORK="$2"; shift 2 ;;
            --gst-debug) need_value "$1" "$#"; GST_DBG="$2"; shift 2 ;;
            -h|--help) usage; exit 0 ;;
            *)
                usage
                test_result_finish FAIL "unknown option: $1"
                ;;
        esac
    done
    for pa_num in "$FRAMES" "$FPS" "$ROW_TIMEOUT"; do
        if ! is_unsigned_number "$pa_num" || [ "$pa_num" = 0 ]; then
            usage
            test_result_finish FAIL "numeric option has invalid value: '$pa_num' (must be > 0)"
        fi
    done
    for pa_num in "$SEEK_COUNT" "$SEEK_SEED"; do
        if ! is_unsigned_number "$pa_num"; then
            usage
            test_result_finish FAIL "numeric option has invalid value: '$pa_num'"
        fi
    done
}

# cleanup
# Remove generated clips unless kept; used as the result cleanup hook.
cleanup() {
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ] && [ "$KEEP_WORK" != 1 ]; then
        rm -rf "$WORK_DIR"
    fi
    if command -v gstreamer_reset_element_cache >/dev/null 2>&1; then
        gstreamer_reset_element_cache >/dev/null 2>&1 || true
    fi
    return 0
}

on_signal() {
    test_result_finalize FAIL "interrupted by signal"
    exit 1
}

# run_generated
# Generated rows: one set per codec whose decoder exists.
run_generated() {
    for rg_codec in h264 h265 vp9; do
        codec_enabled "$rg_codec" || continue
        case "$rg_codec" in
            vp9) rg_cont=webm; rg_dem="matroskademux webmmux"; rg_vfr_cont=webm ;;
            *) rg_cont=ts; rg_dem="tsdemux mpegtsmux"; rg_vfr_cont=mp4 ;;
        esac
        rg_pn=""
        case "$rg_codec" in
            h264) rg_pn=h264parse ;;
            h265) rg_pn=h265parse ;;
        esac
        rg_need="$rg_dem queue videoconvert videotestsrc identity fakesink $rg_pn"
        case "$rg_codec" in
            h265|h264) run_row "ts_$rg_codec" clean "$rg_codec" ts 352x288 0 0 0 none 1 "$rg_need" ;;
            vp9)
                # Video only: without a VP9 encoder the VP9 stream of the lab
                # clips stands in for this row (vr_ref_prepare).
                run_row "webm_vp9" clean vp9 webm 352x288 0 0 0 none 1 "$rg_need"
                run_row "webm_vp9_vorbis" clean vp9 webm 352x288 0 0 1 none 1 \
                    "$rg_need vorbisenc vorbisdec audiotestsrc audioconvert"
                ;;
        esac
        if [ "$rg_codec" != vp9 ]; then
            run_row "mp4_editlist_$rg_codec" clean "$rg_codec" mp4 352x288 0 500000000 0 none 1 \
                "qtdemux qtmux queue videoconvert videotestsrc identity fakesink $rg_pn"
        fi
        for rg_size in 352x576 1024x768 322x242; do
            run_row "size_${rg_codec}_$rg_size" clean "$rg_codec" "$rg_cont" "$rg_size" 0 0 0 none 0 "$rg_need"
        done
        if [ "$rg_codec" = vp9 ]; then
            rg_vn="$rg_need"
        else
            rg_vn="qtdemux qtmux queue videoconvert videotestsrc identity fakesink $rg_pn"
        fi
        run_row "vfr_$rg_codec" clean "$rg_codec" "$rg_vfr_cont" 352x288 1 0 0 none 0 "$rg_vn"
        if [ "$rg_codec" != vp9 ]; then
            run_row "noparams_$rg_codec" survive "$rg_codec" es 352x288 0 0 0 cut 0 \
                "$rg_pn videoconvert videotestsrc fakesink identity"
        fi
        run_row "trunc_$rg_codec" eos "$rg_codec" "$rg_cont" 352x288 0 0 0 trunc 0 "$rg_need"
        run_row "damaged_$rg_codec" survive "$rg_codec" "$rg_cont" 352x288 0 0 0 damage 0 "$rg_need"
    done
}

# run_lab_clips
# Decode every clip of CLIP_PATH (a file, a directory or a tar archive that
# vdsr_setup extracted). Names containing damage/corrupt/broken/noparam are
# judged as survive, trunc as eos, the rest as clean. A file that is not a
# known clip container is logged with the reason and gets no result.
run_lab_clips() {
    [ -n "$CLIP_PATH" ] || return 0
    rl_list=$(vr_clip_list)
    log_info "lab clips of $CLIP_PATH:"
    printf '%s\n' "$rl_list" | while IFS= read -r rl_l; do
        [ -n "$rl_l" ] && log_info "  $rl_l"
    done
    printf '%s\n' "$rl_list" >"$WORK_DIR/lab.list"
    while IFS= read -r rl_f; do
        [ -n "$rl_f" ] || continue
        rl_base=$(basename "$rl_f")
        rl_cont=""
        case "$rl_base" in
            *.ts|*.mts|*.m2ts) rl_cont=ts ;;
            *.mp4|*.mov|*.m4v) rl_cont=mp4 ;;
            *.webm|*.mkv) rl_cont=webm ;;
            *.h264|*.264|*.h265|*.265|*.hevc) rl_cont=es ;;
            *.ivf) rl_cont=ivf ;;
            *)
                log_info "lab file $rl_f skipped: not a clip container (ts, mp4, webm/mkv, ivf or an H.264/H.265 byte-stream)"
                continue
                ;;
        esac
        rl_row="lab_$(printf '%s' "${rl_base%.*}" | tr -c 'A-Za-z0-9_' '_')"
        want_case "$rl_row" || continue
        ROW_COUNT=$((ROW_COUNT + 1))
        rl_codec=$(vr_media_codec "$rl_f")
        if [ "$rl_cont" = es ]; then
            case "$rl_base" in
                *265*|*hevc*) rl_codec=h265 ;;
                *) rl_codec=h264 ;;
            esac
        fi
        if [ -z "$rl_codec" ]; then
            test_result_record SKIP "$rl_row: codec of $rl_base could not be determined (no VP90 IVF header, gst-discoverer-1.0 missing or unsupported)"
            continue
        fi
        if [ -z "$(decoder_for "$rl_codec")" ]; then
            vr_decoder_missing "$rl_row" "$rl_codec"
            continue
        fi
        case "$rl_cont" in
            ts) rl_need="tsdemux queue" ;;
            mp4) rl_need="qtdemux queue" ;;
            webm) rl_need="matroskademux queue" ;;
            ivf) rl_need="ivfparse" ;;
            *) rl_need="queue" ;;
        esac
        # shellcheck disable=SC2086
        if ! rl_miss=$(missing_elements $rl_need identity fakesink); then
            test_result_record SKIP "$rl_row: missing GStreamer element(s): $rl_miss"
            continue
        fi
        rl_class=cleanlab
        case "$rl_base" in
            *damag*|*corrupt*|*broken*|*noparam*) rl_class=survive ;;
            *trunc*) rl_class=eos ;;
        esac
        log_info "==== row $rl_row ($rl_codec/$rl_cont class=$rl_class) ===="
        if play_row "$rl_row" "$rl_class" "$rl_codec" "$rl_cont" "$rl_f" 0 &&
           [ "$rl_class" = cleanlab ] && [ "$rl_cont" != es ] && [ "$rl_cont" != ivf ]; then
            seek_row "$rl_row" "$rl_codec" "$rl_cont" "$rl_f" 0 lab
        fi
    done <"$WORK_DIR/lab.list"
}

parse_args "$@"
# shellcheck disable=SC2034 # consumed by test_result_finalize
TEST_RESULT_CLEANUP=cleanup
trap on_signal HUP INT TERM
vdsr_setup "$CLIP_PATH"
# Seed the wall clock before the first test step so the console timestamps
# can be correlated; durations stay on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

log_info "selection: codecs=$CODECS cases=${CASES:-all} frames=$FRAMES fps=$FPS timeout=${ROW_TIMEOUT}s seek_count=$SEEK_COUNT seed=$SEEK_SEED clip_path=${CLIP_PATH:-none}"
export SEEK_HELPER FAULT_MODULE_RE DECODER_ARGS GST_DBG
vdsr_init

run_generated
run_lab_clips

log_info "rows executed: $ROW_COUNT"
if [ "$ROW_COUNT" -eq 0 ]; then
    test_result_finish SKIP "no row selected or runnable (codecs=$CODECS cases=${CASES:-all})"
fi
# The kernel-fault gate runs before the no-PASS exit, so the kernel lines that
# explain a run where every row FAILed are printed and counted.
kc_pass_before="$TEST_RESULT_PASS_COUNT"
kernel_check
if [ "$kc_pass_before" -eq 0 ]; then
    test_result_finish_skip_unless_failed "no row decoded a stream ($TEST_RESULT_SKIP_COUNT skipped)"
fi
test_result_finish
