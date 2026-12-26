#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Video_Decode_Playback_Matrix_KPI: free-running (sync=false) V4L2 decode rate
# per codec/size/fps case. Reports median, min and max decode fps over several
# samples after a warm-up pass and compares the median with the stream fps.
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

TESTNAME="Video_Decode_Playback_Matrix_KPI"
RES_FILE="${RES_FILE:-$SCRIPT_DIR/$TESTNAME.res}"
OUT_BASE="${OUT_BASE:-$SCRIPT_DIR/results}"
CASES="${VIDEO_KPI_CASES:-h264:1280x720:30,h264:1920x1080:30,h265:1920x1080:30}"
FRAMES="${VIDEO_KPI_FRAMES:-300}"
SAMPLES="${KPI_SAMPLES:-5}"
WARMUP="${KPI_WARMUP:-1}"
MIN_RATIO_PCT="${KPI_MIN_RATIO_PCT:-100}"
CLIP_FILE="${VIDEO_CLIP_FILE:-}"
STACK="${VIDEO_STACK:-auto}"
REQUIRE="${REQUIRE:-0}"
VDM_MARGIN="${VIDEO_TIMEOUT_MARGIN:-40}"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

usage() {
    echo "Usage: $0 [--cases codec:WxH:fps,...] [--frames N] [--samples N] [--warmup N]"
    echo "          [--min-ratio-pct P] [--clip-file FILE] [--stack S] [--require 0|1]"
    echo "  --clip-file FILE  decode this clip (use with one --cases entry describing it) instead of generating one"
    echo "  --min-ratio-pct P  goal: median decode fps >= P percent of the stream fps (default 100, 0 = report only)"
}
need_value() {
    [ "$1" -ge 2 ] || test_result_finish FAIL "$2 needs a value"
}
while [ $# -gt 0 ]; do
    case "$1" in
        --cases) need_value $# "$1"; CASES="$2"; shift 2 ;;
        --frames) need_value $# "$1"; FRAMES="$2"; shift 2 ;;
        --samples) need_value $# "$1"; SAMPLES="$2"; shift 2 ;;
        --warmup) need_value $# "$1"; WARMUP="$2"; shift 2 ;;
        --min-ratio-pct) need_value $# "$1"; MIN_RATIO_PCT="$2"; shift 2 ;;
        --stack) need_value $# "$1"; STACK="$2"; shift 2 ;;
        --clip-file) need_value $# "$1"; CLIP_FILE="$2"; shift 2 ;;
        --require) need_value $# "$1"; REQUIRE="$2"; shift 2 ;;
        -h|--help) usage; test_result_finish SKIP "help requested, no test run" ;;
        *) usage; test_result_finish FAIL "unknown option: $1" ;;
    esac
done
case "$FRAMES$SAMPLES$WARMUP$MIN_RATIO_PCT$VDM_MARGIN" in ''|*[!0-9]*) test_result_finish FAIL "--frames, --samples, --warmup, --min-ratio-pct and the timeout margin must be numeric" ;; esac
case "$FRAMES" in 0) test_result_finish FAIL "--frames must be positive" ;; esac
case "$SAMPLES" in 0) test_result_finish FAIL "--samples must be positive" ;; esac
case "$REQUIRE" in 0|1) ;; *) test_result_finish FAIL "--require must be 0 or 1, got '$REQUIRE'" ;; esac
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
log_info "Selection: cases=$CASES frames=$FRAMES samples=$SAMPLES warmup=$WARMUP goal=median>=${MIN_RATIO_PCT}% of stream fps stack=$STACK require=$REQUIRE evidence=$OUT_DIR (workload: v4l2 hardware decode of a generated mp4 clip, sync=false, wall time of gst-launch)"

for dep in "$GSTBIN" "$GSTINSPECT" awk grep sed tr sort; do
    if ! command -v "$dep" >/dev/null 2>&1; then
        test_result_finish_unavailable "$REQUIRE" "required command not found: $dep"
    fi
done
if ! gstreamer_timeout_supported; then
    test_result_finish FAIL "no usable timeout(1) with -s/-k: refusing to run gst-launch unbounded"
fi
export GST_DEBUG_NO_COLOR=1
export GST_DEBUG=2
GST_CODEC_DMESG_DIR="$OUT_DIR/dmesg"
GST_CODEC_MODULE_RE="qcom-iris[^:]*|qcom-venus[^:]*|venus_core[^:]*|[^ ]*video-codec|venus[^:]*|vcodec[^:]*|v4l2[^:]*"
export GST_CODEC_DMESG_DIR GST_CODEC_MODULE_RE
vdm_setup "$OUT_DIR" "$STACK" || test_result_finish FAIL "cannot prepare $OUT_DIR/clips"

TABLE="$OUT_DIR/kpi.tsv"
printf 'case\tdecoder\tsamples\tmedian_fps\tmin_fps\tmax_fps\tstream_fps\tgoal_fps\tverdict\n' >"$TABLE"
measured=0
for c in $(printf '%s' "$CASES" | tr ',' ' '); do
    k_codec=${c%%:*}
    k_rest=${c#*:}
    k_wxh=${k_rest%%:*}
    k_fps=${k_rest#*:}
    case "$k_codec" in h264|h265) ;; *) test_result_finish FAIL "case '$c': codec must be h264 or h265" ;; esac
    case "$k_wxh" in [0-9]*x[0-9]*) ;; *) test_result_finish FAIL "case '$c': size must be WxH" ;; esac
    if ! k_milli=$(vdm_fps_milli "$k_fps"); then
        test_result_finish FAIL "case '$c': invalid frame rate '$k_fps'"
    fi
    k_id=$(printf 'kpi_%s_%s_%s' "$k_codec" "$k_wxh" "$k_fps" | tr -c 'A-Za-z0-9_\n' '_')
    log_info "=== KPI case $k_id (stream ${k_milli} milli-fps, $FRAMES frames) ==="
    k_cont=mp4
    if [ -n "$CLIP_FILE" ]; then
        k_cont=$(vdm_container_of_file "$CLIP_FILE") ||
            test_result_finish FAIL "--clip-file extension of '$CLIP_FILE' is not mp4, mkv or webm"
    fi
    vdm_prepare_row "$k_id" "$k_codec" "$k_wxh" "$k_fps" "$FRAMES" "$k_cont" 0 - "$CLIP_FILE" ""
    prep_rc=$?
    if [ "$prep_rc" -eq 1 ]; then
        test_result_record SKIP "$VDM_REASON"
        continue
    elif [ "$prep_rc" -ne 0 ]; then
        test_result_record FAIL "$VDM_REASON"
        continue
    fi
    n=0
    bad=""
    : >"$OUT_DIR/$k_id.samples"
    while [ "$n" -lt $((WARMUP + SAMPLES)) ]; do
        n=$((n + 1))
        if ! vdm_play_once "$k_id/$n" "$OUT_DIR/${k_id}_$n.log" "$VDM_FILE" "$k_codec" "$k_wxh" "$k_fps" "$FRAMES" "-" "$k_cont" false; then
            bad="sample $n: $VDM_BAD"
            break
        fi
        if [ "$n" -le "$WARMUP" ]; then
            log_info "$k_id/$n: warm-up pass, ${VDM_FPS_MILLI} milli-fps not counted"
        else
            printf '%s\n' "$VDM_FPS_MILLI" >>"$OUT_DIR/$k_id.samples"
            log_info "$k_id/$n: sample $((n - WARMUP))/$SAMPLES decode_fps=$((VDM_FPS_MILLI / 1000)).$(printf '%03d' $((VDM_FPS_MILLI % 1000)))"
        fi
    done
    if [ -n "$bad" ]; then
        test_result_record FAIL "$k_id: invalid measurement, $bad"
        continue
    fi
    sort -n "$OUT_DIR/$k_id.samples" >"$OUT_DIR/$k_id.sorted"
    cnt=$(wc -l <"$OUT_DIR/$k_id.sorted" | tr -d ' ')
    min=$(sed -n '1p' "$OUT_DIR/$k_id.sorted")
    max=$(sed -n '$p' "$OUT_DIR/$k_id.sorted")
    med=$(sed -n "$(((cnt + 1) / 2))p" "$OUT_DIR/$k_id.sorted")
    goal=$((k_milli * MIN_RATIO_PCT / 100))
    log_info "$k_id: samples=$cnt median=${med} min=${min} max=${max} milli-fps goal=${goal} milli-fps (stream ${k_milli})"
    measured=$((measured + 1))
    if [ "$MIN_RATIO_PCT" -gt 0 ] && [ "$med" -lt "$goal" ]; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\tFAIL\n' "$k_id" "$VDM_DEC" "$cnt" "$med" "$min" "$max" "$k_milli" "$goal" >>"$TABLE"
        test_result_record FAIL "$k_id: median decode rate $med milli-fps below goal $goal milli-fps (${MIN_RATIO_PCT}% of stream $k_milli; min $min max $max over $cnt samples, decoder $VDM_DEC)"
    else
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\tPASS\n' "$k_id" "$VDM_DEC" "$cnt" "$med" "$min" "$max" "$k_milli" "$goal" >>"$TABLE"
        test_result_record PASS "$k_id: median $med milli-fps (min $min max $max, $cnt samples) vs stream $k_milli"
    fi
done

log_info "KPI table, units milli-frames/s ($TABLE):"
while IFS= read -r l; do
    log_info "  $l"
done <"$TABLE"

if [ "$measured" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_finish_unavailable "$REQUIRE" "no KPI case could be measured (see SKIP lines)"
fi
test_result_finish
