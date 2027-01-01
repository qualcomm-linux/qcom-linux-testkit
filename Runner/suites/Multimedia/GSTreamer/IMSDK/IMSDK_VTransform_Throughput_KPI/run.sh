#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VTransform_Throughput_KPI: measures how many frames per second
# qtivtransform processes for real-time cases (1080p NV12 rotation for
# preview, YUV to RGB conversion, 4K to 1080p downscale) on a free-running
# source. Each case runs a warm-up pass and several samples, reports the
# median, minimum and maximum rate in fps, checks that every frame reached
# the sink, and compares the median with the goal rate.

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

TESTNAME="IMSDK_VTransform_Throughput_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CASES="NV12:1920x1080:180:NV12 NV12:1920x1080:90CW:NV12 NV12:1920x1080:none:RGBA NV12:3840x2160:none:NV12@1920x1080"
FRAMES=300
SAMPLES=3
WARMUP=1
MIN_FPS=30
PATTERN="black"
ENGINE=""
TIMEOUT=120
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --cases "IN:WxH:OP:OUT[@WxH] ..."  Input format and size, operation (none, 90CW, 90CCW,
                        180, flip-h, flip-v) and output format with an optional output size
                        (default "$CASES")
  --frames N            Frames per sample (default $FRAMES)
  --samples N           Measured samples per case (default $SAMPLES)
  --warmup N            Unmeasured passes before the samples (default $WARMUP)
  --min-fps N           Goal for the median rate, 0 = report only (default $MIN_FPS)
  --pattern NAME        videotestsrc pattern, the cost of the transform does not depend on it (default $PATTERN)
  --engine NAME         qtivtransform engine property, empty keeps the element default
  --timeout SEC         Bound for each pipeline (default $TIMEOUT)
  --require 0|1         1 = FAIL instead of SKIP when qtivtransform is not installed
  --install 0|1         0 = never install IMSDK packages on Debian/Ubuntu (default 1)
  --out-dir DIR         Evidence directory without spaces (default ./logs_$TESTNAME)
USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --cases|--frames|--samples|--warmup|--min-fps|--pattern|--engine|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --cases) CASES="$2" ;;
        --frames) FRAMES="$2" ;;
        --samples) SAMPLES="$2" ;;
        --warmup) WARMUP="$2" ;;
        --min-fps) MIN_FPS="$2" ;;
        --pattern) PATTERN="$2" ;;
        --engine) ENGINE="$2" ;;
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
sink_list=""
src_list=""
for kpi_case in $CASES; do
  # Split IN:WxH:OP:OUT, without touching IFS
  nfields=$(field_count : "$kpi_case")
  set -- "$(field_get : "$kpi_case" 1)" "$(field_get : "$kpi_case" 2)" "$(field_get : "$kpi_case" 3)" "$(field_get : "$kpi_case" 4)"
  out_fmt=${4%@*}
  if [ "$nfields" -ne 4 ] || [ -z "$1" ] || [ -z "$out_fmt" ]; then
    test_result_finish FAIL "--cases takes IN:WxH:OP:OUT[@WxH] entries (got '$kpi_case')"
  fi
  case "$3" in
    none|90CW|90CCW|180|flip-h|flip-v) ;;
    *) test_result_finish FAIL "--cases operation must be none, 90CW, 90CCW, 180, flip-h or flip-v (got '$3' in '$kpi_case')" ;;
  esac
  for size in "$2" "${4#"$out_fmt"}"; do
    size=${size#@}
    [ -n "$size" ] || continue
    if ! is_decimal_in_range "${size%x*}" 16 8192 || ! is_decimal_in_range "${size#*x}" 16 8192; then
      test_result_finish FAIL "--cases sizes take WxH from 16 to 8192 (got '$size' in '$kpi_case')"
    fi
  done
  out_size=${4#"$out_fmt"}
  out_size=${out_size#@}
  if [ "$3" = none ] && [ "$1" = "$out_fmt" ] && { [ -z "$out_size" ] || [ "$out_size" = "$2" ]; }; then
    test_result_finish FAIL "--cases entry '$kpi_case' changes nothing, qtivtransform would pass the frames through and the rate would not be a transform rate"
  fi
  sink_list="$sink_list $1"
  src_list="$src_list $out_fmt"
done
[ -n "$CASES" ] || test_result_finish FAIL "--cases must not be empty"

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "$OUT_DIR/.write_test"

log_info "=== $TESTNAME ==="
log_info "Cases: $CASES"
log_info "Frames=$FRAMES samples=$SAMPLES warm-up=$WARMUP goal: median >= $MIN_FPS fps (0 = report only), pattern=$PATTERN, engine=${ENGINE:-element default}, timeout=${TIMEOUT}s"
log_info "Workload: free-running videotestsrc (no clock sync) into qtivtransform and a discarding sink, so the rate is the transform throughput"
log_info "Frame count: one identity log line per buffer leaving qtivtransform"
log_info "Evidence: $OUT_DIR"

gstreamer_imsdk_element_ready qtivtransform "$INSTALL" "$OUT_DIR/qtivtransform.inspect.txt" "$ENGINE" "$sink_list" "$src_list"
case $? in
  0) ;;
  1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
  4) test_result_finish SKIP "$GSTREAMER_READY_REASON" ;;
  5) test_result_finish FAIL "--cases: $GSTREAMER_READY_REASON" ;;
  *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
esac
gstreamer_need_elements "install gst-plugins-base and the GStreamer core elements" videotestsrc identity fakesink
engine_prop=""
[ -n "$ENGINE" ] && engine_prop="engine=$ENGINE"
if has_element fpsdisplaysink; then
  sink="fpsdisplaysink name=fps video-sink=fakesink text-overlay=false sync=false"
  log_info "Rate source: fpsdisplaysink average"
else
  sink="fakesink sync=false"
  log_info "Rate source: wall time of the pipeline (fpsdisplaysink from gst-plugins-bad is not installed), includes start-up"
fi

TABLE="$OUT_DIR/kpi.tsv"
printf 'case\tsamples\tmedian_fps\tmin_fps\tmax_fps\tsource_fps\tgoal_fps\tverdict\n' >"$TABLE"

for kpi_case in $CASES; do
  # Split IN:WxH:OP:OUT, without touching IFS
  nfields=$(field_count : "$kpi_case")
  set -- "$(field_get : "$kpi_case" 1)" "$(field_get : "$kpi_case" 2)" "$(field_get : "$kpi_case" 3)" "$(field_get : "$kpi_case" 4)"
  in_fmt=$1
  in_size=$2
  operation=$3
  out_fmt=${4%@*}
  out_size=${4#"$out_fmt"}
  out_size=${out_size#@}
  case "$operation" in
    none) props="" ;;
    90CW|90CCW|180) props="rotate=$operation" ;;
    flip-h) props="flip-horizontal=true" ;;
    flip-v) props="flip-vertical=true" ;;
  esac
  out_caps="video/x-raw,format=$out_fmt"
  [ -n "$out_size" ] && out_caps="$out_caps,width=${out_size%x*},height=${out_size#*x}"
  id=$(printf 'kpi_%s_%s_%s_%s' "$in_fmt" "$in_size" "$operation" "$4" | tr -c 'A-Za-z0-9_\n' '_')
  src="videotestsrc num-buffers=$FRAMES pattern=$PATTERN ! video/x-raw,format=$in_fmt,width=${in_size%x*},height=${in_size#*x},framerate=30/1"
  log_info "=== $id: $in_fmt $in_size $operation -> $out_caps ==="

  # Source-only rate: when the source alone cannot reach the goal the
  # transform rate cannot be measured against it.
  monotonic_ms_now
  t0=$MONOTONIC_MS
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$id.source.log" "$src ! fakesink sync=false"; then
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
  while [ "$pass" -le "$total" ]; do
    log="$OUT_DIR/$id.pass$pass.log"
    pipe="$src ! qtivtransform name=dut $props $engine_prop ! $out_caps ! identity name=counter silent=false ! $sink"
    [ "$pass" -eq 1 ] && log_info "$id: gst-launch-1.0 $pipe"
    monotonic_ms_now
    t0=$MONOTONIC_MS
    if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$log" "$pipe"; then
      tail -n 15 "$log" | sed "s/^/[$id] /"
      test_result_record FAIL "$id: pass $pass failed: $GSTREAMER_RUN_REASON, see $log"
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
      test_result_record FAIL "$id: pass $pass: qtivtransform delivered ${rendered:-0} of $FRAMES frames, see $log"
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
  log_info "$id: KPI median=$median fps min=$min fps max=$max fps over $count samples (${frame_ms} ms per frame), source alone $source_fps fps, goal $MIN_FPS fps"
  verdict=PASS
  if numeric_compare "$MIN_FPS" gt 0 && ! numeric_compare "$median" ge "$MIN_FPS"; then
    if ! numeric_compare "$source_fps" gt "$MIN_FPS"; then
      verdict=SKIP
      test_result_record SKIP "$id: the source alone reaches only $source_fps fps, below the $MIN_FPS fps goal, so the transform rate ($median fps) cannot be judged, use a cheaper --pattern or a smaller size"
    else
      verdict=FAIL
      test_result_record FAIL "$id: median $median fps is below the $MIN_FPS fps goal (min $min, max $max over $count samples, source alone $source_fps fps)"
    fi
  else
    test_result_record PASS "$id: median $median fps (min $min, max $max over $count samples, $frame_ms ms per frame), goal $MIN_FPS fps"
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$count" "$median" "$min" "$max" "$source_fps" "$MIN_FPS" "$verdict" >>"$TABLE"
done

log_info "KPI table ($TABLE):"
sed 's/^/  /' "$TABLE"
test_result_finish
