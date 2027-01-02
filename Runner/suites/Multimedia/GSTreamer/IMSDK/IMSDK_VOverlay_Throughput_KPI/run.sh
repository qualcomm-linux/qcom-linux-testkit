#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VOverlay_Throughput_KPI: measures how many frames per second
# qtivoverlay draws privacy masks into 1080p streams (a rectangle, a
# polygon, an inverse polygon over the whole frame) in RGBA and NV12, on a
# free-running source. Each case runs a warm-up pass and several samples,
# reports the median, minimum and maximum rate in fps, checks that every
# frame reached the sink, and compares the median with the goal rate. When
# the source alone is slower than the goal, the time the overlay adds per
# frame is judged against the frame time of the goal instead.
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
. "$TOOLS/lib_pkg_provider.sh"

TESTNAME="IMSDK_VOverlay_Throughput_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CASES="rectangle:RGBA:1920x1080 polygon:RGBA:1920x1080 inverse:RGBA:1920x1080 inverse:NV12:1920x1080"
FRAMES=300
SAMPLES=3
WARMUP=1
MIN_FPS=30
TIMEOUT=120
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --cases "c1 c2"       OPERATION:FORMAT:WxH entries. OPERATION rectangle, circle, polygon or
                        inverse (a privacy mask), FORMAT RGBA or NV12, WxH multiples of 8
                        (default "$CASES")
  --frames N            Frames per pass (default $FRAMES)
  --samples N           Measured passes per case (default $SAMPLES)
  --warmup N            Passes run first and not counted (default $WARMUP)
  --min-fps N           Goal median rate, 0 = report only (default $MIN_FPS)
  --timeout SEC         Bound for each pipeline (default $TIMEOUT)
  --require 0|1         1 = FAIL instead of SKIP when qtivoverlay is not installed
  --install 0|1         0 = never install IMSDK packages on Debian/Ubuntu (default 1)
  --out-dir DIR         Evidence directory without spaces (default ./logs_$TESTNAME)
USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --cases|--frames|--samples|--warmup|--min-fps|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --cases) CASES="$2" ;;
        --frames) FRAMES="$2" ;;
        --samples) SAMPLES="$2" ;;
        --warmup) WARMUP="$2" ;;
        --min-fps) MIN_FPS="$2" ;;
        --timeout) TIMEOUT="$2" ;;
        --require) REQUIRE="$2" ;;
        --install) INSTALL="$2" ;;
        --out-dir) OUT_DIR="$2" ;;
      esac
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage
      test_result_finish FAIL "Unknown argument: $1"
      ;;
  esac
done

for value in "$FRAMES" "$SAMPLES" "$TIMEOUT"; do
  is_decimal_in_range "$value" 1 100000 ||
    test_result_finish FAIL "--frames, --samples and --timeout take positive integers (got '$value')"
done
is_unsigned_number "$WARMUP" || test_result_finish FAIL "--warmup takes a non-negative integer (got '$WARMUP')"
numeric_compare "$MIN_FPS" ge 0 || test_result_finish FAIL "--min-fps takes a non-negative number (got '$MIN_FPS')"
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
[ -n "$CASES" ] || test_result_finish FAIL "--cases must not be empty"
fmt_list=""
for kpi_case in $CASES; do
  printf '%s\n' "$kpi_case" | grep -Eq '^(rectangle|circle|polygon|inverse):(RGBA|NV12):[0-9]+x[0-9]+$' ||
    test_result_finish FAIL "--cases takes OPERATION:FORMAT:WxH entries with OPERATION rectangle, circle, polygon or inverse and FORMAT RGBA or NV12 (got '$kpi_case')"
  size=${kpi_case##*:}
  gstreamer_voverlay_operation "${kpi_case%%:*}" "${size%x*}" "${size#*x}" ||
    test_result_finish FAIL "--cases sizes take multiples of 8, 64x64 to 7680x4320 (got '$size' in '$kpi_case')"
  fmt=$(field_get : "$kpi_case" 2)
  case " $fmt_list " in
    *" $fmt "*) ;;
    *) fmt_list="$fmt_list${fmt_list:+ }$fmt" ;;
  esac
done

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "${OUT_DIR:?}/.write_test"

log_info "=== $TESTNAME ==="
log_info "Cases: $CASES"
log_info "Frames per pass $FRAMES, $WARMUP warm-up and $SAMPLES measured passes, goal $MIN_FPS fps, timeout ${TIMEOUT}s"
log_info "Evidence: $OUT_DIR"

# Seed the clock before the first step: the target can boot at 1970 or at the
# image build date, and wall-clock stamps are what ties this log to the rest.
ensure_reasonable_clock || log_warn "System clock is still implausible: $(date 2>/dev/null)"
wait_for_time_sync 20 || log_warn "Continuing with an unsynchronized clock: $(date -u 2>/dev/null)"

gstreamer_imsdk_element_ready qtivoverlay "$INSTALL" "$OUT_DIR/qtivoverlay.inspect.txt" "" "$fmt_list" "$fmt_list"
case $? in
  0) ;;
  1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
  *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
esac
gstreamer_inspect_has_property "$OUT_DIR/qtivoverlay.inspect.txt" masks ||
  test_result_finish FAIL "qtivoverlay has no masks property, see $OUT_DIR/qtivoverlay.inspect.txt"
gstreamer_need_elements "install gst-plugins-base, the GStreamer core elements and gst-plugins-imsdk-oss (qtivtransform)" videotestsrc identity qtivtransform fakesink
# Element and converter engine errors go to the pipeline logs, the converter
# engine names the call that failed (a frame that is not dma-buf memory, a
# surface it cannot create).
GST_DEBUG="${GST_DEBUG:-qtivoverlay:2,video-converter-engine:2}"
GST_DEBUG_NO_COLOR=1
export GST_DEBUG GST_DEBUG_NO_COLOR
if has_element fpsdisplaysink; then
  sink="fpsdisplaysink name=fps video-sink=fakesink text-overlay=false sync=false"
  log_info "Rate source: fpsdisplaysink average"
else
  sink="fakesink sync=false"
  log_info "Rate source: wall time of the pipeline (fpsdisplaysink from gst-plugins-bad is not installed), includes start-up"
fi

TABLE="$OUT_DIR/kpi.tsv"
printf 'case\tsamples\tmedian_fps\tmin_fps\tmax_fps\tsource_fps\tadded_ms\tgoal_fps\tverdict\n' >"$TABLE"

for kpi_case in $CASES; do
  operation=${kpi_case%%:*}
  fmt=$(field_get : "$kpi_case" 2)
  size=${kpi_case##*:}
  gstreamer_voverlay_operation "$operation" "${size%x*}" "${size#*x}"
  caps=$(printf '%s' "$VO_OP_CAPS" | sed "s/format=RGBA/format=$fmt/")
  id="kpi_${operation}_${fmt}_$size"
  log_info "=== $id: $VO_OP_WHAT, $fmt $size ==="

  # Source-only rate: the overlay rate cannot be higher than this. The
  # source writes into the same dma-buf frames as in the overlay pipeline.
  src_pipe="videotestsrc num-buffers=$FRAMES $VO_OP_SRC ! $caps ! $GSTREAMER_VOVERLAY_FEED ! $caps ! fakesink sync=false"
  log_info "$id: source alone: gst-launch-1.0 $src_pipe"
  monotonic_ms_now
  t0=$MONOTONIC_MS
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$id.source.log" "$src_pipe"; then
    test_result_record FAIL "$id: source-only pipeline failed ($GSTREAMER_RUN_REASON), see $OUT_DIR/$id.source.log"
    continue
  fi
  monotonic_ms_now
  source_ms=$((MONOTONIC_MS - t0))
  [ "$source_ms" -gt 0 ] || source_ms=1
  source_fps=$(awk -v f="$FRAMES" -v ms="$source_ms" 'BEGIN { printf "%.2f", f * 1000 / ms }')
  log_info "$id: source alone: $FRAMES frames in $source_ms ms = $source_fps fps"

  : >"$OUT_DIR/$id.samples"
  case_failed=0
  pass=1
  total=$((WARMUP + SAMPLES))
  pipe="videotestsrc num-buffers=$FRAMES $VO_OP_SRC ! $caps ! $GSTREAMER_VOVERLAY_FEED ! $caps ! qtivoverlay name=dut $VO_OP_PROPS ! identity name=counter silent=false ! $sink"
  log_info "$id: gst-launch-1.0 $pipe"
  while [ "$pass" -le "$total" ]; do
    log="$OUT_DIR/$id.pass$pass.log"
    monotonic_ms_now
    t0=$MONOTONIC_MS
    if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$log" "$pipe"; then
      tail -n 15 "$log" | sed "s/^/[$id] /"
      err=$(gstreamer_voverlay_error "$log")
      test_result_record FAIL "$id: pass $pass failed: $GSTREAMER_RUN_REASON${err:+, first element error: $err}, see $log"
      case_failed=1
      break
    fi
    monotonic_ms_now
    elapsed=$((MONOTONIC_MS - t0))
    [ "$elapsed" -gt 0 ] || elapsed=1
    # fpsdisplaysink publishes its counters on a timer, so the frame count
    # comes from the per-buffer identity messages.
    rendered=$(gstreamer_log_buffer_count "$log" counter)
    dropped=$(gstreamer_log_fps_stat "$log" dropped)
    fps=$(gstreamer_log_fps_stat "$log" average)
    wall_fps=$(awk -v f="$FRAMES" -v ms="$elapsed" 'BEGIN { printf "%.2f", f * 1000 / ms }')
    [ -n "$fps" ] || fps=$wall_fps
    if [ "$rendered" != "$FRAMES" ]; then
      test_result_record FAIL "$id: pass $pass: qtivoverlay delivered ${rendered:-0} of $FRAMES frames, see $log"
      case_failed=1
      break
    fi
    if [ "$pass" -le "$WARMUP" ]; then
      log_info "$id: warm-up pass $pass: $fps fps (wall $wall_fps fps, $elapsed ms), not counted"
    else
      log_info "$id: sample $((pass - WARMUP))/$SAMPLES: $fps fps (wall $wall_fps fps, $elapsed ms, frames $rendered, dropped ${dropped:-n/a})"
      printf '%s\n' "$fps" >>"$OUT_DIR/$id.samples"
    fi
    pass=$((pass + 1))
  done
  [ "$case_failed" -eq 0 ] || continue

  if ! summary=$(numeric_min_median_max "$OUT_DIR/$id.samples"); then
    test_result_record FAIL "$id: no rate sample was measured, see $OUT_DIR/$id.pass*.log"
    continue
  fi
  # shellcheck disable=SC2086 # split the count, min, median and max fields
  set -- $summary
  count=$1
  min=$2
  median=$3
  max=$4
  frame_ms=$(awk -v f="$median" 'BEGIN { if (f > 0) printf "%.2f", 1000 / f; else print "n/a" }')
  # Time the overlay adds to each frame over the source alone.
  added_ms=$(awk -v f="$median" -v s="$source_fps" 'BEGIN { if (f > 0 && s > 0) { a = 1000 / f - 1000 / s; if (a < 0) a = 0; printf "%.2f", a } else print "n/a" }')
  goal_ms=$(awk -v g="$MIN_FPS" 'BEGIN { if (g > 0) printf "%.2f", 1000 / g; else print "n/a" }')
  log_info "$id: KPI median=$median fps min=$min fps max=$max fps over $count samples (${frame_ms} ms per frame, $added_ms ms over the source alone at $source_fps fps), goal $MIN_FPS fps"
  verdict=PASS
  if numeric_compare "$MIN_FPS" gt 0 && ! numeric_compare "$median" ge "$MIN_FPS"; then
    if numeric_compare "$source_fps" gt "$MIN_FPS"; then
      verdict=FAIL
      test_result_record FAIL "$id: median $median fps is below the $MIN_FPS fps goal (min $min, max $max over $count samples, source alone $source_fps fps)"
    elif [ "$added_ms" != n/a ] && numeric_compare "$added_ms" le "$goal_ms"; then
      test_result_record PASS "$id: the source alone reaches only $source_fps fps, so the median $median fps is source-bound; the overlay adds $added_ms ms per frame, within the $goal_ms ms frame time of the $MIN_FPS fps goal"
    else
      verdict=FAIL
      test_result_record FAIL "$id: the overlay adds $added_ms ms per frame over the source alone ($source_fps fps), more than the $goal_ms ms frame time of the $MIN_FPS fps goal (median $median fps, min $min, max $max)"
    fi
  else
    test_result_record PASS "$id: median $median fps (min $min, max $max over $count samples, $frame_ms ms per frame), goal $MIN_FPS fps"
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$count" "$median" "$min" "$max" "$source_fps" "$added_ms" "$MIN_FPS" "$verdict" >>"$TABLE"
done

log_info "KPI table ($TABLE):"
sed 's/^/  /' "$TABLE"
test_result_finish
