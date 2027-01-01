#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_MLVConverter_Throughput_KPI: measures how many frames per second
# qtimlvconverter turns into model input tensors for typical detection and
# classification inputs: a 1080p NV12 or RGBA frame scaled into a 224x224 or
# 640x640 UINT8 or FLOAT32 tensor, on a free-running source. Each case runs
# a warm-up pass and several samples, reports the median, minimum and
# maximum rate in fps, checks that every frame left the converter as a
# tensor, and compares the median with the goal rate.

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

TESTNAME="IMSDK_MLVConverter_Throughput_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CASES="NV12:1920x1080:224x224:u8 NV12:1920x1080:640x640:u8 NV12:1920x1080:640x640:f32 RGBA:1920x1080:640x640:u8"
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
  --cases "FMT:WxH:TWxTH:TYPE ..."
                        An input of format FMT and size WxH converted into a 3-channel NHWC
                        tensor of TWxTH elements of TYPE u8 (UINT8), i8 (INT8) or f32
                        (FLOAT32) (default "$CASES")
  --frames N            Frames per sample (default $FRAMES)
  --samples N           Measured samples per case (default $SAMPLES)
  --warmup N            Unmeasured passes before the samples (default $WARMUP)
  --min-fps N           Goal for the median rate, 0 = report only (default $MIN_FPS)
  --pattern NAME        videotestsrc pattern, the cost of the conversion does not depend on it (default $PATTERN)
  --engine NAME         qtimlvconverter engine property, empty keeps the element default
  --timeout SEC         Bound for each pipeline (default $TIMEOUT)
  --require 0|1         1 = FAIL instead of SKIP when qtimlvconverter is not installed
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
[ -n "$CASES" ] || test_result_finish FAIL "--cases must not be empty"
fmt_list=""
for kpi_case in $CASES; do
  # Split FMT:WxH:TWxTH:TYPE, without touching IFS
  nfields=$(field_count : "$kpi_case")
  set -- "$(field_get : "$kpi_case" 1)" "$(field_get : "$kpi_case" 2)" "$(field_get : "$kpi_case" 3)" "$(field_get : "$kpi_case" 4)"
  if [ "$nfields" -ne 4 ] || [ -z "$1" ]; then
    test_result_finish FAIL "--cases takes FMT:WxH:TWxTH:TYPE entries (got '$kpi_case')"
  fi
  case "$2:$3" in
    *x*:*x*) ;;
    *) test_result_finish FAIL "--cases sizes take WxH (got '$2' and '$3' in '$kpi_case')" ;;
  esac
  if ! is_decimal_in_range "${2%x*}" 32 8192 || ! is_decimal_in_range "${2#*x}" 32 8192; then
    test_result_finish FAIL "--cases input sizes take WxH from 32 to 8192 (got '$2' in '$kpi_case')"
  fi
  # qtimlvconverter rejects tensors narrower or lower than 32 elements.
  if ! is_decimal_in_range "${3%x*}" 32 4096 || ! is_decimal_in_range "${3#*x}" 32 4096; then
    test_result_finish FAIL "--cases tensor sizes take TWxTH from 32 to 4096 (got '$3' in '$kpi_case')"
  fi
  case "$4" in
    u8|i8|f32) ;;
    *) test_result_finish FAIL "--cases tensor types are u8, i8 or f32 (got '$4' in '$kpi_case')" ;;
  esac
  fmt_list="$fmt_list $1"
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
log_info "Frames=$FRAMES samples=$SAMPLES warm-up=$WARMUP goal: median >= $MIN_FPS fps (0 = report only), pattern=$PATTERN, engine=${ENGINE:-element default}, timeout=${TIMEOUT}s"
log_info "Workload: a free-running videotestsrc (no clock sync) into qtimlvconverter and a discarding sink, so the rate is the conversion throughput"
log_info "Frame count: one identity log line per tensor leaving qtimlvconverter"
log_info "Evidence: $OUT_DIR"

# Seed the clock before the first step: the target can boot at 1970 or at the
# image build date, and wall-clock stamps are what ties this log to the rest.
ensure_reasonable_clock || log_warn "System clock is still implausible: $(date 2>/dev/null)"
wait_for_time_sync 20 || log_warn "Continuing with an unsynchronized clock: $(date -u 2>/dev/null)"

gstreamer_imsdk_element_ready qtimlvconverter "$INSTALL" "$OUT_DIR/qtimlvconverter.inspect.txt" "$ENGINE" "$fmt_list" ""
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
# fpsdisplaysink accepts any caps and with text-overlay=false hands the
# tensors straight to its fakesink.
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
  # Split FMT:WxH:TWxTH:TYPE, without touching IFS
  nfields=$(field_count : "$kpi_case")
  set -- "$(field_get : "$kpi_case" 1)" "$(field_get : "$kpi_case" 2)" "$(field_get : "$kpi_case" 3)" "$(field_get : "$kpi_case" 4)"
  fmt=$1
  in_w=${2%x*}
  in_h=${2#*x}
  t_w=${3%x*}
  t_h=${3#*x}
  case "$4" in
    u8) t_type=UINT8 ;;
    i8) t_type=INT8 ;;
    *) t_type=FLOAT32 ;;
  esac
  caps="video/x-raw,format=$fmt,width=$in_w,height=$in_h,framerate=30/1"
  tensor_caps="neural-network/tensors,type=$t_type,dimensions=<<1,$t_h,$t_w,3>>"
  id=$(printf 'kpi_%s_%s_to_%s_%s' "$fmt" "$2" "$3" "$4" | tr -c 'A-Za-z0-9_\n' '_')
  src="videotestsrc num-buffers=$FRAMES pattern=$PATTERN ! $caps"
  log_info "=== $id: $fmt ${in_w}x${in_h} frames into $t_type <<1,$t_h,$t_w,3>> tensors ==="

  # Source-only rate: when the source alone cannot reach the goal the
  # conversion rate cannot be measured against it.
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
    pipe="$src ! qtimlvconverter name=dut $engine_prop ! $tensor_caps ! identity name=counter silent=false ! $sink"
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
    [ "$pass" -eq 1 ] && log_info "$id: qtimlvconverter src caps: $(gstreamer_log_pad_caps "$log" dut src)"
    # fpsdisplaysink publishes its counters on a timer, so the frame count
    # comes from the per-buffer identity messages.
    rendered=$(gstreamer_log_buffer_count "$log" counter)
    dropped=$(gstreamer_log_fps_stat "$log" dropped)
    fps=$(gstreamer_log_fps_stat "$log" average)
    wall_fps=$(awk -v f="$FRAMES" -v ms="$elapsed" 'BEGIN { printf "%.2f", f * 1000 / ms }')
    [ -n "$fps" ] || fps=$wall_fps
    if [ "$rendered" != "$FRAMES" ]; then
      test_result_record FAIL "$id: pass $pass: qtimlvconverter delivered ${rendered:-0} tensors for $FRAMES frames, see $log"
      case_failed=1
      break
    fi
    if [ "$pass" -le "$WARMUP" ]; then
      log_info "$id: warm-up pass $pass: $fps fps (wall $wall_fps fps, $elapsed ms), not counted"
    else
      log_info "$id: sample $((pass - WARMUP))/$SAMPLES: $fps fps (wall $wall_fps fps, $elapsed ms, tensors $rendered, dropped ${dropped:-n/a})"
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
      test_result_record SKIP "$id: the source alone reaches only $source_fps fps, below the $MIN_FPS fps goal, so the conversion rate ($median fps) cannot be judged, use a cheaper --pattern or a smaller input"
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
