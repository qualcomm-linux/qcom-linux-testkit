#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Video_Decode_Playback_Matrix_Stability: repeated realtime V4L2 decode of one
# matrix row. Every iteration must decode the exact frame count through the
# v4l2 decoder with no dropped frame; process and memory health is reported.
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
. "$TOOLS/lib_video_decode_matrix.sh"
if [ -f "$TOOLS/lib_video.sh" ]; then
    # shellcheck disable=SC1091
    . "$TOOLS/lib_video.sh"
fi

TESTNAME="Video_Decode_Playback_Matrix_Stability"
RES_FILE="${RES_FILE:-$SCRIPT_DIR/$TESTNAME.res}"
OUT_BASE="${OUT_BASE:-$SCRIPT_DIR/results}"
CODEC="${VIDEO_CODEC:-h264}"
WXH="${VIDEO_WXH:-1280x720}"
FPS="${VIDEO_FPS:-30}"
FRAMES="${VIDEO_FRAMES:-90}"
CONT="${VIDEO_CONTAINER:-mp4}"
ITERATIONS="${ITERATIONS:-20}"
DURATION="${DURATION:-0}"
STACK="${VIDEO_STACK:-auto}"
MAX_MEM_DROP_KB="${MAX_MEM_DROP_KB:-}"
MAX_SLAB_GROWTH_KB="${MAX_SLAB_GROWTH_KB:-}"
MAX_FD_GROWTH="${MAX_FD_GROWTH:-}"
CLIP_FILE="${VIDEO_CLIP_FILE:-}"
REQUIRE="${REQUIRE:-0}"
VDM_MARGIN="${VIDEO_TIMEOUT_MARGIN:-40}"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

usage() {
    echo "Usage: $0 [--codec h264|h265] [--wxh WxH] [--fps F] [--frames N] [--container mp4|mkv]"
    echo "          [--iterations N] [--duration SEC] [--stack S] [--max-mem-drop-kb KB] [--max-slab-growth-kb KB]"
    echo "          [--max-fd-growth N] [--clip-file FILE] [--require 0|1]"
    echo "  --duration SEC  when > 0, keep iterating until SEC seconds elapsed (ITERATIONS is ignored); 0 = run ITERATIONS"
    echo "  --clip-file FILE  decode this clip instead of generating one with the V4L2 encoder; --codec/--wxh/--fps/--frames must describe it"
}
need_value() {
    [ "$1" -ge 2 ] || test_result_finish FAIL "$2 needs a value"
}
while [ $# -gt 0 ]; do
    case "$1" in
        --codec) need_value $# "$1"; CODEC="$2"; shift 2 ;;
        --wxh) need_value $# "$1"; WXH="$2"; shift 2 ;;
        --fps) need_value $# "$1"; FPS="$2"; shift 2 ;;
        --frames) need_value $# "$1"; FRAMES="$2"; shift 2 ;;
        --container) need_value $# "$1"; CONT="$2"; shift 2 ;;
        --iterations) need_value $# "$1"; ITERATIONS="$2"; shift 2 ;;
        --duration) need_value $# "$1"; DURATION="$2"; shift 2 ;;
        --stack) need_value $# "$1"; STACK="$2"; shift 2 ;;
        --max-mem-drop-kb) need_value $# "$1"; MAX_MEM_DROP_KB="$2"; shift 2 ;;
        --max-slab-growth-kb) need_value $# "$1"; MAX_SLAB_GROWTH_KB="$2"; shift 2 ;;
        --max-fd-growth) need_value $# "$1"; MAX_FD_GROWTH="$2"; shift 2 ;;
        --clip-file) need_value $# "$1"; CLIP_FILE="$2"; shift 2 ;;
        --require) need_value $# "$1"; REQUIRE="$2"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "help requested, no test run" ;;
        *) usage; test_result_finish FAIL "unknown option: $1" ;;
    esac
done
case "$CODEC" in h264|h265) ;; *) test_result_finish FAIL "--codec must be h264 or h265, got '$CODEC'" ;; esac
case "$WXH" in [0-9]*x[0-9]*) ;; *) test_result_finish FAIL "--wxh must be WxH, got '$WXH'" ;; esac
case "$CONT" in mp4|mkv) ;; *) test_result_finish FAIL "--container must be mp4 or mkv, got '$CONT'" ;; esac
case "$FRAMES$ITERATIONS$DURATION$VDM_MARGIN" in ''|*[!0-9]*) test_result_finish FAIL "--frames, --iterations, --duration and the timeout margin must be numeric" ;; esac
case "$FRAMES" in 0) test_result_finish FAIL "--frames must be positive" ;; esac
case "$ITERATIONS" in 0) test_result_finish FAIL "--iterations must be positive" ;; esac
case "$MAX_MEM_DROP_KB" in *[!0-9]*) test_result_finish FAIL "--max-mem-drop-kb must be numeric, got '$MAX_MEM_DROP_KB'" ;; esac
case "$MAX_SLAB_GROWTH_KB$MAX_FD_GROWTH" in *[!0-9]*) test_result_finish FAIL "--max-slab-growth-kb and --max-fd-growth must be numeric" ;; esac
case "$REQUIRE" in 0|1) ;; *) test_result_finish FAIL "--require must be 0 or 1, got '$REQUIRE'" ;; esac
if ! vdm_fps_frac "$FPS" >/dev/null 2>&1; then
    test_result_finish FAIL "--fps is not a valid frame rate: '$FPS'"
fi
export VDM_MARGIN

cleanup() {
    pkill -P "$$" -x gst-launch-1.0 >/dev/null 2>&1 || true
    return 0
}
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

OUT_DIR=$(test_create_run_directory "$OUT_BASE/$TESTNAME") ||
    test_result_finish FAIL "cannot create evidence directory under $OUT_BASE"
log_info "Selection: codec=$CODEC wxh=$WXH fps=$FPS frames=$FRAMES container=$CONT iterations=$ITERATIONS duration=${DURATION}s stack=$STACK max_mem_drop_kb=${MAX_MEM_DROP_KB:-report-only} max_slab_growth_kb=${MAX_SLAB_GROWTH_KB:-report-only} max_fd_growth=${MAX_FD_GROWTH:-report-only} clip_file=${CLIP_FILE:-generated} require=$REQUIRE evidence=$OUT_DIR"

for dep in "$GSTBIN" "$GSTINSPECT" awk grep sed tr; do
    if ! command -v "$dep" >/dev/null 2>&1; then
        test_result_finish_unavailable "$REQUIRE" "required command not found: $dep"
    fi
done
if ! gstreamer_timeout_supported; then
    test_result_finish FAIL "no usable timeout(1) with -s/-k: refusing to run gst-launch unbounded"
fi
GST_CODEC_DMESG_DIR="$OUT_DIR/dmesg"
GST_CODEC_MODULE_RE="qcom-iris[^:]*|qcom-venus[^:]*|venus_core[^:]*|[^ ]*video-codec|venus[^:]*|vcodec[^:]*|v4l2[^:]*"
export GST_CODEC_DMESG_DIR GST_CODEC_MODULE_RE
export GST_DEBUG_NO_COLOR=1
export GST_DEBUG=2

scan_dmesg_errors "$OUT_DIR/dmesg_before" "$GST_CODEC_MODULE_RE" "dummy regulator|supply [^ ]+ not found" >/dev/null 2>&1
cp "${DMESG_ERRORS:-/dev/null}" "$OUT_DIR/dmesg_errors_before.log" 2>/dev/null || : >"$OUT_DIR/dmesg_errors_before.log"

vdm_setup "$OUT_DIR" "$STACK" || test_result_finish FAIL "cannot prepare $OUT_DIR/clips"
ROWID="stab_${CODEC}_${WXH}_${FPS}"
ROWID=$(printf '%s' "$ROWID" | tr -c 'A-Za-z0-9_\n' '_')
if [ -n "$CLIP_FILE" ]; then
    CONT=$(vdm_container_of_file "$CLIP_FILE") ||
        test_result_finish FAIL "--clip-file extension of '$CLIP_FILE' is not mp4, mkv or webm"
fi
vdm_prepare_row "$ROWID" "$CODEC" "$WXH" "$FPS" "$FRAMES" "$CONT" 0 - "$CLIP_FILE" ""
prep_rc=$?
if [ "$prep_rc" -eq 1 ]; then
    test_result_finish_unavailable "$REQUIRE" "$VDM_REASON"
elif [ "$prep_rc" -ne 0 ]; then
    test_result_finish FAIL "$VDM_REASON"
fi
CLIP=$VDM_FILE
# Clip generation may log encoder errors: judge only errors logged from here on.
scan_dmesg_errors "$OUT_DIR/dmesg_before2" "$GST_CODEC_MODULE_RE" "dummy regulator|supply [^ ]+ not found" >/dev/null 2>&1
cp "${DMESG_ERRORS:-/dev/null}" "$OUT_DIR/dmesg_errors_before.log" 2>/dev/null || : >"$OUT_DIR/dmesg_errors_before.log"

mem_avail_kb() {
    awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null
}
slab_kb() {
    awk '/^Slab:/ {print $2}' /proc/meminfo 2>/dev/null
}
fd_count() {
    fc_n=0
    for fc_f in "/proc/$$"/fd/*; do
        if [ -e "$fc_f" ]; then
            fc_n=$((fc_n + 1))
        fi
    done
    echo "$fc_n"
}
gst_procs() {
    pgrep -x gst-launch-1.0 2>/dev/null | wc -l | tr -d ' '
}

TABLE="$OUT_DIR/iterations.tsv"
printf 'iter\tdecoded\texpected\tdropped\telapsed_ms\tmem_available_kb\tslab_kb\tgst_procs\tverdict\n' >"$TABLE"
mem0=$(mem_avail_kb)
slab0=$(slab_kb)
procs0=$(gst_procs)
fds0=$(fd_count)
log_info "Baseline: MemAvailable=${mem0:-n/a}kB Slab=${slab0:-n/a}kB gst-launch processes=${procs0:-0}"
start_s=$(awk '{print int($1)}' /proc/uptime)
done_it=0
first_bad=""
it=1
while :; do
    if [ "$DURATION" -eq 0 ] && [ "$it" -gt "$ITERATIONS" ]; then
        break
    fi
    if [ "$DURATION" -gt 0 ]; then
        now_s=$(awk '{print int($1)}' /proc/uptime)
        if [ $((now_s - start_s)) -ge "$DURATION" ]; then
            log_info "Duration ${DURATION}s reached after $done_it iteration(s)"
            break
        fi
    fi
    if vdm_play_once "iter$it" "$OUT_DIR/iter_$it.log" "$CLIP" "$CODEC" "$WXH" "$FPS" "$FRAMES" "-" "$CONT" true; then
        verdict=PASS
    else
        verdict=FAIL
        if [ -z "$first_bad" ]; then
            first_bad="iteration $it: $VDM_BAD (log $OUT_DIR/iter_$it.log)"
        fi
    fi
    done_it=$((done_it + 1))
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$it" "$VDM_GOT" "$FRAMES" "${VDM_DROP:-n/a}" "$VDM_MS" "$(mem_avail_kb)" "$(slab_kb)" "$(gst_procs)" "$verdict" >>"$TABLE"
    if [ "$verdict" = "FAIL" ]; then
        test_result_record FAIL "$first_bad"
        break
    fi
    it=$((it + 1))
done

log_info "Iteration table ($TABLE):"
while IFS= read -r l; do
    log_info "  $l"
done <"$TABLE"

mem1=$(mem_avail_kb)
slab1=$(slab_kb)
procs1=$(gst_procs)
log_info "Health: MemAvailable ${mem0:-n/a} -> ${mem1:-n/a} kB, Slab ${slab0:-n/a} -> ${slab1:-n/a} kB, gst-launch processes ${procs0:-0} -> ${procs1:-0}"
if [ "${procs1:-0}" -gt "${procs0:-0}" ]; then
    test_result_record FAIL "$((procs1 - procs0)) gst-launch process(es) left after the run"
fi
if [ -n "$MAX_SLAB_GROWTH_KB" ] && [ -n "$slab0" ] && [ -n "$slab1" ] && [ $((slab1 - slab0)) -gt "$MAX_SLAB_GROWTH_KB" ]; then
    test_result_record FAIL "Slab grew by $((slab1 - slab0)) kB over $done_it iterations, above the supplied limit $MAX_SLAB_GROWTH_KB kB"
fi
fds1=$(fd_count)
log_info "Health: open fds of this shell $fds0 -> $fds1"
if [ -n "$MAX_FD_GROWTH" ] && [ $((fds1 - fds0)) -gt "$MAX_FD_GROWTH" ]; then
    test_result_record FAIL "open file descriptors grew by $((fds1 - fds0)) over $done_it iterations, above the supplied limit $MAX_FD_GROWTH"
fi
if [ -n "$MAX_MEM_DROP_KB" ] && [ -n "$mem0" ] && [ -n "$mem1" ] && [ $((mem0 - mem1)) -gt "$MAX_MEM_DROP_KB" ]; then
    test_result_record FAIL "MemAvailable fell by $((mem0 - mem1)) kB over $done_it iterations, above the supplied limit $MAX_MEM_DROP_KB kB"
fi

scan_dmesg_errors "$OUT_DIR/dmesg" "$GST_CODEC_MODULE_RE" "dummy regulator|supply [^ ]+ not found"
scan_rc=$?
NEW_ERRORS="$OUT_DIR/dmesg_errors_new.log"
: >"$NEW_ERRORS"
if [ "$scan_rc" -eq 0 ] && [ -s "${DMESG_ERRORS:-/nonexistent}" ]; then
    grep -vxF -f "$OUT_DIR/dmesg_errors_before.log" "$DMESG_ERRORS" >"$NEW_ERRORS" 2>/dev/null || true
fi
log_info "dmesg scan: status=${DMESG_ACCESS_STATUS:-unknown} new_error_lines=$(wc -l <"$NEW_ERRORS" | tr -d ' ')"
if [ -s "$NEW_ERRORS" ]; then
    head -n 30 "$NEW_ERRORS" | while IFS= read -r l; do
        log_info "  $l"
    done
    test_result_record FAIL "kernel log reports new video codec errors during the run (see $NEW_ERRORS)"
fi

if [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
    test_result_finish FAIL
fi
if [ "$done_it" -lt 2 ]; then
    test_result_finish SKIP "only $done_it iteration(s) completed (iterations=$ITERATIONS duration=${DURATION}s); stability needs at least 2"
fi
if [ "$DURATION" -eq 0 ] && [ "$done_it" -lt "$ITERATIONS" ]; then
    test_result_finish FAIL "only $done_it of $ITERATIONS iterations completed"
fi
test_result_record PASS "$done_it iteration(s) of $CODEC $WXH@$FPS decoded $FRAMES frames each with 0 dropped"
test_result_finish PASS
