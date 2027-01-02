#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VOverlay_Stability: runs qtivoverlay pipelines back to back for many
# iterations, cycling through a rectangle, a circle, a polygon and an
# inverse polygon privacy mask. Every iteration must finish, keep every
# frame and hold its mask in the first and last frame. The live dma-buf
# object count, sampled after every cycle of the four masks, must not grow
# steadily (no buffer leak) and the kernel log must be free of GPU and
# dma-buf faults.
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
# shellcheck disable=SC1091
. "$TOOLS/lib_display.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_dmabuf.sh"

TESTNAME="IMSDK_VOverlay_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=100
MAX_SECONDS=900
LEAK_TOLERANCE=16
WIDTH=320
HEIGHT=256
FRAMES=30
TOLERANCE=24
TIMEOUT=60
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --iterations N        Pipelines to run, 1 to 100000 (default $ITERATIONS). Iteration i draws
                        mask (i-1) mod 4: rectangle, circle, polygon, inverse polygon
  --leak-tolerance N    Allowed steady growth of live dma-buf objects over the run (default $LEAK_TOLERANCE)
  --max-seconds N       Stop starting iterations after this time, 0 = no limit (default $MAX_SECONDS)
  --width N --height N  Frame size, multiples of 8 (default ${WIDTH}x${HEIGHT})
  --frames N            Frames per pipeline (default $FRAMES)
  --tolerance N         Largest channel difference of a checked pixel (default $TOLERANCE)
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
    --iterations|--leak-tolerance|--max-seconds|--width|--height|--frames|--tolerance|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --iterations) ITERATIONS="$2" ;;
        --leak-tolerance) LEAK_TOLERANCE="$2" ;;
        --max-seconds) MAX_SECONDS="$2" ;;
        --width) WIDTH="$2" ;;
        --height) HEIGHT="$2" ;;
        --frames) FRAMES="$2" ;;
        --tolerance) TOLERANCE="$2" ;;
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

is_decimal_in_range "$ITERATIONS" 1 100000 || test_result_finish FAIL "--iterations takes 1 to 100000 (got '$ITERATIONS')"
is_unsigned_number "$MAX_SECONDS" || test_result_finish FAIL "--max-seconds takes a non-negative integer (got '$MAX_SECONDS')"
is_unsigned_number "$LEAK_TOLERANCE" || test_result_finish FAIL "--leak-tolerance takes a non-negative integer (got '$LEAK_TOLERANCE')"
for value in "$FRAMES" "$TIMEOUT"; do
  is_decimal_in_range "$value" 1 100000 ||
    test_result_finish FAIL "--frames and --timeout take positive integers (got '$value')"
done
is_decimal_in_range "$TOLERANCE" 0 64 || test_result_finish FAIL "--tolerance takes 0 to 64 (got '$TOLERANCE')"
gstreamer_voverlay_operation rectangle "$WIDTH" "$HEIGHT" ||
  test_result_finish FAIL "--width and --height take multiples of 8, 64x64 to 7680x4320 (got ${WIDTH}x${HEIGHT})"
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "${OUT_DIR:?}/.write_test"

log_info "=== $TESTNAME ==="
log_info "Iterations: $ITERATIONS, ${WIDTH}x${HEIGHT} RGBA, frames=$FRAMES, masks: rectangle circle polygon inverse, dma-buf leak tolerance=$LEAK_TOLERANCE objects"
log_info "Pixel tolerance $TOLERANCE, timeout ${TIMEOUT}s, time budget ${MAX_SECONDS}s"
log_info "Evidence: $OUT_DIR"

# Seed the clock before the first step: the target can boot at 1970 or at the
# image build date, and wall-clock stamps are what ties this log to the rest.
ensure_reasonable_clock || log_warn "System clock is still implausible: $(date 2>/dev/null)"
wait_for_time_sync 20 || log_warn "Continuing with an unsynchronized clock: $(date -u 2>/dev/null)"

gstreamer_imsdk_element_ready qtivoverlay "$INSTALL" "$OUT_DIR/qtivoverlay.inspect.txt" "" "RGBA" "RGBA"
case $? in
  0) ;;
  1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
  *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
esac
gstreamer_inspect_has_property "$OUT_DIR/qtivoverlay.inspect.txt" masks ||
  test_result_finish FAIL "qtivoverlay has no masks property, see $OUT_DIR/qtivoverlay.inspect.txt"
gstreamer_need_elements "install gst-plugins-base (videotestsrc, videoconvert) and gst-plugins-imsdk-oss (qtivtransform)" videotestsrc videoconvert qtivtransform filesink
# Element and converter engine errors go to the pipeline logs, the converter
# engine names the call that failed (a frame that is not dma-buf memory, a
# surface it cannot create).
GST_DEBUG="${GST_DEBUG:-qtivoverlay:2,video-converter-engine:2}"
GST_DEBUG_NO_COLOR=1
export GST_DEBUG GST_DEBUG_NO_COLOR
command -v od >/dev/null 2>&1 ||
  test_result_finish SKIP "Reading frame pixels needs od (coreutils or BusyBox), it is not installed"

# run_iteration <n>: one pipeline of iteration <n>, bound to this suite's
# evidence names. Sets ITERATION_OP and ITERATION_REASON.
run_iteration() {
  ri_n=$1
  case $(( (ri_n - 1) % 4 )) in
    0) ri_op=rectangle ;;
    1) ri_op=circle ;;
    2) ri_op=polygon ;;
    *) ri_op=inverse ;;
  esac
  gstreamer_voverlay_operation "$ri_op" "$WIDTH" "$HEIGHT"
  ITERATION_OP=$ri_op
  ITERATION_REASON=""
  ri_log="$OUT_DIR/iteration.log"
  ri_out="$OUT_DIR/iteration.rgba"
  rm -f "${ri_out:?}"
  ri_pipe="videotestsrc num-buffers=$FRAMES $VO_OP_SRC ! $VO_OP_CAPS ! $GSTREAMER_VOVERLAY_FEED ! $VO_OP_CAPS ! qtivoverlay name=dut $VO_OP_PROPS ! video/x-raw,format=RGBA ! $GSTREAMER_VOVERLAY_PACK ! filesink location=$ri_out"
  log_info "iteration $ri_n ($ri_op): gst-launch-1.0 $ri_pipe"
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$ri_log" "$ri_pipe"; then
    ri_err=$(gstreamer_voverlay_error "$ri_log")
    ITERATION_REASON="pipeline failed: $GSTREAMER_RUN_REASON${ri_err:+, first element error: $ri_err}"
    return 1
  fi
  ri_frames=$(gstreamer_raw_frame_count "$ri_out" $((WIDTH * HEIGHT * 4)))
  if [ "${ri_frames:-0}" != "$FRAMES" ]; then
    ITERATION_REASON="the capture holds ${ri_frames:-no whole} ${WIDTH}x$HEIGHT RGBA frames, expected $FRAMES"
    return 1
  fi
  for ri_frame in 0 last; do
    # shellcheck disable=SC2086 # VO_OP_SHAPES is a list of shape arguments.
    if ! gstreamer_rgba_shape_check "$ri_out" "$ri_frame" "$WIDTH" "$HEIGHT" "$TOLERANCE" "$VO_OP_BORDER" "$VO_OP_OUTSIDE" $VO_OP_SHAPES >"$OUT_DIR/iteration.shape.log"; then
      ITERATION_REASON="expected a $VO_OP_WHAT, $GSTREAMER_SHAPE_REASON"
      return 1
    fi
  done
  return 0
}

# ------------------------------------------------------------ warm-up
log_info "Warm-up iteration (not counted): GPU context, pools and caches are created on first use"
if ! run_iteration 1; then
  cp "$OUT_DIR/iteration.log" "$OUT_DIR/warmup.log" 2>/dev/null
  test_result_finish FAIL "Warm-up $ITERATION_OP pipeline failed before the stability run: $ITERATION_REASON, see $OUT_DIR/warmup.log"
fi

# The live dma-buf count is sampled after the warm-up and after every cycle
# of the four masks, so a leak in one of them raises every sample. Other
# users of dma-buf change it in steps, a leak raises it in every cycle, so
# the trend of the series is judged, not the endpoints.
series="$OUT_DIR/dmabuf_series.txt"
: >"$series"
if dmabuf_count=$(dmabuf_total_objects 2>/dev/null); then
  printf '0 dmabuf_objects=%s\n' "$dmabuf_count" >>"$series"
  log_info "Live dma-buf objects after the warm-up: $dmabuf_count"
else
  log_warn "debugfs dma_buf/bufinfo is not readable, the dma-buf trend is not checked (needs root and a mounted debugfs)"
fi
kernel_mark=$(kernel_log_mark 2>/dev/null || true)
: >"$OUT_DIR/iteration_ms.txt"
failed=0
first_failure=""
monotonic_ms_now
run_start=$MONOTONIC_MS
ran=0
n=1
while [ "$n" -le "$ITERATIONS" ]; do
  monotonic_ms_now
  t0=$MONOTONIC_MS
  if [ "$MAX_SECONDS" -gt 0 ] && [ $((t0 - run_start)) -ge $((MAX_SECONDS * 1000)) ]; then
    log_warn "Time budget of ${MAX_SECONDS}s reached after $ran of $ITERATIONS iterations, no further iteration is started"
    break
  fi
  ran=$n
  run_iteration "$n"
  iteration_ok=$?
  if [ $((n % 4)) -eq 0 ] && [ -s "$series" ] && dmabuf_count=$(dmabuf_total_objects 2>/dev/null); then
    printf '%s dmabuf_objects=%s\n' $((n / 4)) "$dmabuf_count" >>"$series"
  fi
  if [ "$iteration_ok" -eq 0 ]; then
    monotonic_ms_now
    printf '%s\n' $((MONOTONIC_MS - t0)) >>"$OUT_DIR/iteration_ms.txt"
    log_info "iteration $n/$ITERATIONS ($ITERATION_OP): PASS in $((MONOTONIC_MS - t0)) ms"
  else
    failed=$((failed + 1))
    cp "$OUT_DIR/iteration.log" "$OUT_DIR/iteration$n.log" 2>/dev/null
    [ -f "$OUT_DIR/iteration.rgba" ] && mv "$OUT_DIR/iteration.rgba" "$OUT_DIR/iteration$n.rgba"
    log_fail "iteration $n/$ITERATIONS ($ITERATION_OP): $ITERATION_REASON, see $OUT_DIR/iteration$n.log"
    [ -n "$first_failure" ] || first_failure="iteration $n ($ITERATION_OP): $ITERATION_REASON"
  fi
  n=$((n + 1))
done
rm -f "$OUT_DIR/iteration.rgba"

if summary=$(numeric_min_median_max "$OUT_DIR/iteration_ms.txt"); then
  # shellcheck disable=SC2086 # split the count, min, median and max fields
  set -- $summary
  log_info "Passing iterations: $1, duration min=$2 ms median=$3 ms max=$4 ms"
fi
if [ "$failed" -gt 0 ]; then
  test_result_record FAIL "$failed of $ran iterations failed, first: $first_failure"
fi

leak_note="dma-buf trend not checked (debugfs dma_buf/bufinfo not readable)"
if [ -s "$series" ]; then
  log_info "Live dma-buf objects per cycle of 4 pipelines: $(system_resource_series_field "$series" dmabuf_objects)"
  trend=$(system_resource_count_trend_growth dmabuf_objects "$series" "$LEAK_TOLERANCE" cycle)
  case $? in
    0) leak_note="dma-buf objects $trend"
       log_info "dma-buf trend within $LEAK_TOLERANCE objects: $trend" ;;
    1) leak_note="dma-buf objects grow steadily, see the dma-buf FAIL"
       test_result_record FAIL "Live dma-buf objects grow steadily across $ran qtivoverlay pipelines, $trend (limit $LEAK_TOLERANCE over the run), buffers are leaked, see $series" ;;
    *) leak_note="dma-buf trend not judged (fewer than 2 cycles of 4 pipelines, use at least 8 iterations)" ;;
  esac
fi

gstreamer_kernel_window_faults "$kernel_mark" "$OUT_DIR" "$ran qtivoverlay iterations"
case $? in
  0) test_result_record FAIL "$GSTREAMER_FAULT_REASON, see $OUT_DIR/kernel_window.log" ;;
  1) log_info "Kernel log: no GPU or dma-buf fault during the run" ;;
  *) log_warn "Kernel log window unavailable (dmesg not readable), GPU fault check not performed" ;;
esac

if [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
  budget_note=""
  [ "$ran" -lt "$ITERATIONS" ] && budget_note=", stopped at the ${MAX_SECONDS}s budget"
  test_result_record PASS "$ran of $ITERATIONS iterations of rectangle, circle, polygon and inverse masks passed$budget_note, $leak_note"
fi
test_result_finish
