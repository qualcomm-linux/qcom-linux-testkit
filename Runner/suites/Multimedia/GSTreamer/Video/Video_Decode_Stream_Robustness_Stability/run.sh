#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeated V4L2 decode of clean and byte-damaged streams for N iterations or a
# duration: verdicts hold every pass, no leftover process, no growth of codec
# device handles or kernel memory.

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

TESTNAME="Video_Decode_Stream_Robustness_Stability"
RES_FILE="$PWD/$TESTNAME.res"
RESULTS_DIR="$PWD/results/$TESTNAME"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

CODECS="${VIDEO_CODECS:-h264,h265,vp9}"
ITERATIONS="${VIDEO_ITERATIONS:-10}"
DURATION="${VIDEO_DURATION:-0}"
FRAMES="${VIDEO_FRAMES:-60}"
FPS="${VIDEO_FRAMERATE:-30}"
ROW_TIMEOUT="${VIDEO_ROW_TIMEOUT:-60}"
DECODER_ARGS="${VIDEO_DECODER_ARGS:-auto}"
KEEP_WORK="${VIDEO_KEEP_WORK:-0}"
GST_DBG="${VIDEO_GST_DEBUG:-2}"
FAULT_MODULE_RE="${VIDEO_FAULT_MODULE_RE:-qcom-iris|iris_|qcom-venus|venus_core|venus|v4l2|vb2_|videobuf2|video-codec}"
# Leak gate on kernel-held memory, judged on the trend over the iterations
# (system_resource_trend_growth). The default is the limit the BWMON stability
# suite uses for the same counter, not a value measured for video decode, so it
# is a parameter and the per-iteration series is always printed.
MAX_KERNEL_GROWTH_KB="${VIDEO_MAX_KERNEL_GROWTH_KB:-32768}"
MAX_FD_GROWTH="${VIDEO_MAX_FD_GROWTH:-0}"
CLIP_PATH="${VIDEO_CLIP_PATH:-}"
CASES=""
SEEK_COUNT=0
SEEK_SEED=1
SEEK_HELPER="$TOOLS/video_stream_client.py"
WORK_DIR=""
CLIPS=""

usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --iterations N       passes over the clip set, 0 for no limit (VIDEO_ITERATIONS)" \
        "  --duration SECONDS   stop starting passes after this time, 0 for no limit (VIDEO_DURATION)" \
        "                       at least one of the two limits must be set" \
        "  --codecs LIST        h264,h265,vp9 subset (VIDEO_CODECS)" \
        "  --frames N           frames per clip (VIDEO_FRAMES)" \
        "  --framerate N        clip rate (VIDEO_FRAMERATE)" \
        "  --timeout SECONDS    per-pipeline bound (VIDEO_ROW_TIMEOUT)" \
        "  --max-kernel-growth-kb N  trend limit of kernel-held memory (VIDEO_MAX_KERNEL_GROWTH_KB)" \
        "  --max-fd-growth N    allowed growth of /dev/video* and /dev/media* handles (VIDEO_MAX_FD_GROWTH)" \
        "  --decoder-args ARGS  auto, none or properties (VIDEO_DECODER_ARGS)" \
        "  --clip-path PATH     lab clips (file, directory or tar archive): their VP9 stream stands" \
        "                       in for the VP9 clips when the image has no VP9 encoder (VIDEO_CLIP_PATH)" \
        "  --keep-work 0|1      keep generated clips (VIDEO_KEEP_WORK)" \
        "  -h, --help"
}

need_value() {
    if [ "$2" -lt 2 ]; then
        usage
        test_result_finish FAIL "option $1 needs a value"
    fi
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --iterations) need_value "$1" "$#"; ITERATIONS="$2"; shift 2 ;;
            --duration) need_value "$1" "$#"; DURATION="$2"; shift 2 ;;
            --codecs) need_value "$1" "$#"; CODECS="$2"; shift 2 ;;
            --frames) need_value "$1" "$#"; FRAMES="$2"; shift 2 ;;
            --framerate) need_value "$1" "$#"; FPS="$2"; shift 2 ;;
            --timeout) need_value "$1" "$#"; ROW_TIMEOUT="$2"; shift 2 ;;
            --max-kernel-growth-kb) need_value "$1" "$#"; MAX_KERNEL_GROWTH_KB="$2"; shift 2 ;;
            --max-fd-growth) need_value "$1" "$#"; MAX_FD_GROWTH="$2"; shift 2 ;;
            --decoder-args) need_value "$1" "$#"; DECODER_ARGS="$2"; shift 2 ;;
            --keep-work) need_value "$1" "$#"; KEEP_WORK="$2"; shift 2 ;;
            --clip-path) need_value "$1" "$#"; CLIP_PATH="$2"; shift 2 ;;
            -h|--help) usage; exit 0 ;;
            *) usage; test_result_finish FAIL "unknown option: $1" ;;
        esac
    done
    for pa_num in "$ITERATIONS" "$DURATION" "$FRAMES" "$FPS" "$ROW_TIMEOUT" "$MAX_KERNEL_GROWTH_KB" "$MAX_FD_GROWTH"; do
        if ! is_unsigned_number "$pa_num"; then
            usage
            test_result_finish FAIL "numeric option has invalid value: '$pa_num'"
        fi
    done
    if [ "$ITERATIONS" -eq 0 ] && [ "$DURATION" -eq 0 ]; then
        usage
        test_result_finish FAIL "no limit: set --iterations or --duration"
    fi
    if [ "$FRAMES" -eq 0 ] || [ "$FPS" -eq 0 ] || [ "$ROW_TIMEOUT" -eq 0 ]; then
        usage
        test_result_finish FAIL "frames, framerate and timeout must be above 0"
    fi
}

cleanup() {
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ] && [ "$KEEP_WORK" != 1 ]; then
        rm -rf "$WORK_DIR"
    fi
    gstreamer_reset_element_cache >/dev/null 2>&1 || true
    return 0
}

on_signal() {
    test_result_finalize FAIL "interrupted by signal"
    exit 1
}

# clip_list_add <row> <class> <codec> <container> <file>
clip_list_add() {
    CLIPS="$CLIPS
$1 $2 $3 $4 $5"
}

parse_args "$@"
# shellcheck disable=SC2034 # consumed by test_result_finalize
TEST_RESULT_CLEANUP=cleanup
trap on_signal HUP INT TERM
export SEEK_HELPER FAULT_MODULE_RE DECODER_ARGS GST_DBG CASES SEEK_COUNT SEEK_SEED
vdsr_setup "$CLIP_PATH"
# Seed the wall clock before the first test step so the console timestamps
# can be correlated; durations stay on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"
log_info "selection: codecs=$CODECS iterations=$ITERATIONS duration=${DURATION}s frames=$FRAMES timeout=${ROW_TIMEOUT}s kernel_limit=${MAX_KERNEL_GROWTH_KB}kB fd_growth=$MAX_FD_GROWTH clip_path=${CLIP_PATH:-none}"
vdsr_init

for st_codec in h264 h265 vp9; do
    codec_enabled "$st_codec" || continue
    if vdsr_clip_for "stab_good_$st_codec" "$st_codec" clean none; then
        clip_list_add "stab_good_$st_codec" "$CLIP_CLASS" "$st_codec" "$CLIP_CONT" "$CLIP_FILE"
    fi
    if vdsr_clip_for "stab_bad_$st_codec" "$st_codec" survive damage; then
        clip_list_add "stab_bad_$st_codec" survive "$st_codec" "$CLIP_CONT" "$CLIP_FILE"
    fi
done
printf '%s\n' "$CLIPS" | sed '/^$/d' >"$WORK_DIR/clips.list"
if [ ! -s "$WORK_DIR/clips.list" ]; then
    # The kernel-fault gate still runs, so a codec fault that stopped every
    # clip generation is printed and counted.
    kernel_check
    test_result_finish_skip_unless_failed "no clip could be generated for codecs=$CODECS"
fi
log_info "clip set:"
while IFS= read -r st_l; do
    log_info "  $st_l"
done <"$WORK_DIR/clips.list"

SERIES="$RESULTS_DIR/resources.series"
: >"$SERIES"
st_start=$(get_monotonic_seconds)
st_iter=0
st_fd_base=""
st_proc_base=""
st_failed=0
for st_p in /proc/[0-9]*; do
    printf '%s\n' "${st_p#/proc/}"
done >"$WORK_DIR/pids.base"
if [ ! -s "$WORK_DIR/pids.base" ]; then
    test_result_finish FAIL "no process listed under /proc for the baseline ($WORK_DIR/pids.base empty): the codec handle growth cannot be judged"
fi
st_gst_pre=$(count_pipeline_procs)
log_info "baseline before iteration 1: pipeline processes (gst-launch-1.0, video_stream_client.py)=$st_gst_pre, existing processes excluded from the handle count=$(wc -l <"$WORK_DIR/pids.base")"
while :; do
    if [ "$ITERATIONS" -gt 0 ] && [ "$st_iter" -ge "$ITERATIONS" ]; then
        break
    fi
    if [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - st_start)) -ge "$DURATION" ] && [ "$st_iter" -gt 0 ]; then
        break
    fi
    st_iter=$((st_iter + 1))
    log_info "---- iteration $st_iter ----"
    st_fail_before="$TEST_RESULT_FAIL_COUNT"
    while IFS=' ' read -r st_row st_class st_codec st_cont st_file; do
        st_name="$st_row.i$st_iter"
        play_exec "$st_name" "$st_codec" "$st_cont" "$st_file" 0
        ROW_COUNT=$((ROW_COUNT + 1))
        play_judge "$st_name" "$st_class" "$PR_RC"
    done <"$WORK_DIR/clips.list"
    st_gst=$(count_pipeline_procs)
    if ! st_fds=$(vr_codec_handles "$WORK_DIR/pids.base"); then
        test_result_record FAIL "iteration $st_iter: the process baseline $WORK_DIR/pids.base is empty or unreadable, so the codec handle growth cannot be judged"
        st_fds=0
    fi
    printf '%s %s\n' "$st_iter" "$(system_resource_snapshot)" >>"$SERIES"
    log_info "iteration $st_iter health: pipeline processes=$st_gst codec_dev_handles=$st_fds snapshot: $(system_resource_snapshot)"
    if [ "$st_gst" -gt "$st_gst_pre" ]; then
        test_result_record FAIL "iteration $st_iter: $st_gst pipeline process(es) (gst-launch-1.0, video_stream_client.py) running, $st_gst_pre before the run: left over after the pipelines ended"
    fi
    if [ "$st_iter" -eq 1 ]; then
        st_fd_base="$st_fds"
        st_proc_base="$st_gst"
    elif [ "$st_fds" -gt $((st_fd_base + MAX_FD_GROWTH)) ]; then
        test_result_record FAIL "iteration $st_iter: codec device handles grew $st_fd_base -> $st_fds (allowed +$MAX_FD_GROWTH)"
    fi
    if [ "$TEST_RESULT_FAIL_COUNT" -gt "$st_fail_before" ]; then
        st_failed=1
        test_result_record FAIL "first failing iteration: $st_iter (evidence: $RESULTS_DIR/*.i$st_iter.log)"
        break
    fi
done
log_info "iterations completed: $st_iter, pipelines run: $ROW_COUNT, elapsed $(($(get_monotonic_seconds) - st_start))s"

# Decoder elements must still be registered after the run (gst-inspect loads
# the factory from the registry; it does not open the codec node). The element
# cache holds the start-of-run answers, so drop it and probe again (bounded by
# GST_PROBE_TIMEOUT).
gstreamer_reset_element_cache || log_warn "element cache not reset: the decoder re-probe may answer from the cache"
for st_codec in h264 h265 vp9; do
    codec_enabled "$st_codec" || continue
    grep -q " $st_codec " "$WORK_DIR/clips.list" || continue
    if [ -z "$(decoder_for "$st_codec")" ]; then
        vr_decoder_missing "after_${st_iter}_iterations_$st_codec" "$st_codec"
    else
        log_info "decoder element for $st_codec still registered after $st_iter iterations (re-probed)"
    fi
done

if [ "$st_iter" -ge 4 ]; then
    st_win="$RESULTS_DIR/resources-window.series"
    awk '$1 > 1' "$SERIES" >"$st_win"
    log_info "kernel_kb per iteration (iteration 1 is warm-up): $(sed 's/ .*kernel_kb=\([-0-9]*\).*/ \1/' "$st_win" | tr '\n' ';')"
    st_trend=$(system_resource_trend_growth kernel_kb "$st_win" "$MAX_KERNEL_GROWTH_KB" iteration)
    case $? in
        0) test_result_record PASS "kernel-held memory shows no steady growth: $st_trend, not both above +$MAX_KERNEL_GROWTH_KB kB" ;;
        1) test_result_record FAIL "kernel-held memory grew steadily over $st_iter iterations: $st_trend, both above +$MAX_KERNEL_GROWTH_KB kB, see $st_win" ;;
        *) log_info "kernel-held memory trend not judged: fewer than 2 readable increments in $st_win" ;;
    esac
else
    log_info "fewer than 4 iterations: memory trend not judged"
fi

if [ "$st_failed" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_record PASS "$st_iter iterations of $ROW_COUNT pipelines: every verdict held, no leftover pipeline process, codec device handles stable at $st_fd_base, baseline processes $st_proc_base"
fi
# The kernel-fault gate runs before the no-PASS exit, so the kernel lines that
# explain a run where every pipeline FAILed are printed and counted.
kc_pass_before="$TEST_RESULT_PASS_COUNT"
kernel_check
if [ "$kc_pass_before" -eq 0 ]; then
    test_result_finish_skip_unless_failed "no pipeline ran"
fi
test_result_finish
