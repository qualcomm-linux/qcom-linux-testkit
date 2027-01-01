#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VTransform_Stability: runs qtivtransform pipelines back to back for
# many iterations, cycling through rotation, mirroring, scaling with format
# conversion and crop. Every iteration must finish, negotiate its output size
# and write every frame with the content of its software reference. The live
# dma-buf object count, sampled after every cycle of the four operations,
# must not grow steadily (no buffer leak) and the kernel log must be free of
# GPU and dma-buf faults.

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

TESTNAME="IMSDK_VTransform_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=100
MAX_SECONDS=900
LEAK_TOLERANCE=16
WIDTH=320
HEIGHT=256
FRAMES=30
PATTERN="smpte-rp-219"
MAX_MAD=8
ENGINE=""
TIMEOUT=60
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --iterations N        Pipelines to run, 1 to 100000 (default $ITERATIONS). Iteration i runs
                        operation (i-1) mod 4: rotate=90CW RGBA, flip-horizontal NV12,
                        NV12 to RGBA at half size, crop of the centre quarter NV12
  --leak-tolerance N    Allowed steady growth of live dma-buf objects over the run (default $LEAK_TOLERANCE)
  --max-seconds N       Stop starting iterations after this time, 0 = no limit (default $MAX_SECONDS)
  --width N --height N  Input frame size, multiples of 16 (default ${WIDTH}x${HEIGHT})
  --frames N            Frames per pipeline (default $FRAMES)
  --pattern NAME        Static, asymmetric videotestsrc pattern (default $PATTERN)
  --max-mad N           Largest mean absolute byte difference to the reference (default $MAX_MAD)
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
    --iterations|--leak-tolerance|--max-seconds|--width|--height|--frames|--pattern|--max-mad|--engine|--timeout|--require|--install|--out-dir)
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
        --pattern) PATTERN="$2" ;;
        --max-mad) MAX_MAD="$2" ;;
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

is_decimal_in_range "$ITERATIONS" 1 100000 || test_result_finish FAIL "--iterations takes 1 to 100000 (got '$ITERATIONS')"
is_unsigned_number "$MAX_SECONDS" || test_result_finish FAIL "--max-seconds takes a non-negative integer (got '$MAX_SECONDS')"
is_unsigned_number "$LEAK_TOLERANCE" || test_result_finish FAIL "--leak-tolerance takes a non-negative integer (got '$LEAK_TOLERANCE')"
for value in "$WIDTH" "$HEIGHT" "$FRAMES" "$TIMEOUT"; do
  is_decimal_in_range "$value" 1 100000 ||
    test_result_finish FAIL "--width, --height, --frames and --timeout take positive integers (got '$value')"
done
if [ "$WIDTH" -lt 256 ] || [ "$HEIGHT" -lt 64 ]; then
  test_result_finish FAIL "--width must be at least 256 and --height at least 64 for the shifted crop control (got ${WIDTH}x${HEIGHT})"
fi
if [ $((WIDTH % 16)) -ne 0 ] || [ $((HEIGHT % 16)) -ne 0 ]; then
  test_result_finish FAIL "--width and --height must be multiples of 16 so the half-size and crop outputs have no row padding (got ${WIDTH}x${HEIGHT})"
fi
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
numeric_compare "$MAX_MAD" ge 0 || test_result_finish FAIL "--max-mad takes a non-negative number (got '$MAX_MAD')"

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "$OUT_DIR/.write_test"

log_info "=== $TESTNAME ==="
log_info "Iterations: $ITERATIONS, input ${WIDTH}x${HEIGHT}, frames=$FRAMES, pattern=$PATTERN, dma-buf leak tolerance=$LEAK_TOLERANCE objects"
log_info "Content threshold: mean absolute difference <= $MAX_MAD, engine=${ENGINE:-element default}, timeout=${TIMEOUT}s"
log_info "Evidence: $OUT_DIR"

gstreamer_imsdk_element_ready qtivtransform "$INSTALL" "$OUT_DIR/qtivtransform.inspect.txt" "$ENGINE" "RGBA NV12" "RGBA NV12"
case $? in
  0) ;;
  1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
  4) test_result_finish SKIP "$GSTREAMER_READY_REASON" ;;
  *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
esac
gstreamer_need_elements "install gst-plugins-base and gst-plugins-good" videotestsrc videoflip videoscale videocrop videoconvert filesink
if ! command -v cmp >/dev/null 2>&1 && ! command -v od >/dev/null 2>&1; then
  test_result_finish SKIP "Frame comparison needs cmp or od (diffutils, coreutils or BusyBox), neither is installed"
fi
engine_prop=""
[ -n "$ENGINE" ] && engine_prop="engine=$ENGINE"
to_bgr="videoconvert ! video/x-raw,format=BGR"

# ------------------------------------------------ references per operation
operations="rotate flip scale-convert crop"
for operation in $operations; do
  gstreamer_vtransform_operation "$operation" "$WIDTH" "$HEIGHT"
  src1="videotestsrc num-buffers=1 pattern=$PATTERN ! video/x-raw,format=$VT_OP_FORMAT,width=$WIDTH,height=$HEIGHT"
  if ! gstreamer_raw_reference_pair "$TIMEOUT" "$OUT_DIR" "$operation" "$src1" "$VT_OP_REF" "$VT_OP_CTL" $((VT_OP_W * VT_OP_H * 3)) "$MAX_MAD"; then
    test_result_finish FAIL "$operation: $GSTREAMER_REFERENCE_REASON"
  fi
done

# One pipeline of iteration <n>. Writes the verdict reason to ITERATION_REASON.
run_iteration() {
  ri_n=$1
  case $(( (ri_n - 1) % 4 )) in
    0) ri_op=rotate ;;
    1) ri_op=flip ;;
    2) ri_op=scale-convert ;;
    *) ri_op=crop ;;
  esac
  gstreamer_vtransform_operation "$ri_op" "$WIDTH" "$HEIGHT"
  ITERATION_OP=$ri_op
  ITERATION_REASON=""
  ri_log="$OUT_DIR/iteration.dut.log"
  ri_out="$OUT_DIR/iteration.dut.bgr"
  rm -f "$ri_out"
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$ri_log" \
      "videotestsrc num-buffers=$FRAMES pattern=$PATTERN ! video/x-raw,format=$VT_OP_FORMAT,width=$WIDTH,height=$HEIGHT,framerate=30/1 ! qtivtransform name=dut $VT_OP_PROPS $engine_prop ! $VT_OP_OUT_CAPS ! $to_bgr ! filesink location=$ri_out"; then
    ITERATION_REASON="pipeline failed: $GSTREAMER_RUN_REASON"
    return 1
  fi
  if ! gstreamer_log_caps_expect "$ri_log" dut src "$VT_OP_W" "$VT_OP_H" "$VT_OP_OUT_FORMAT"; then
    ITERATION_REASON="qtivtransform $GSTREAMER_CAPS_REASON"
    return 1
  fi
  if ! gstreamer_raw_capture_matches "$ri_out" "$OUT_DIR/$ri_op.ref.bgr" "$OUT_DIR/$ri_op.control.bgr" \
      $((VT_OP_W * VT_OP_H * 3)) "$FRAMES" "$MAX_MAD" >"$OUT_DIR/iteration.match.log"; then
    ITERATION_REASON=$GSTREAMER_MATCH_REASON
    return 1
  fi
  return 0
}

# ------------------------------------------------------------ warm-up
log_info "Warm-up iteration (not counted): GPU context, pools and caches are created on first use"
if ! run_iteration 1; then
  cp "$OUT_DIR/iteration.dut.log" "$OUT_DIR/warmup.dut.log" 2>/dev/null
  test_result_finish FAIL "Warm-up $ITERATION_OP pipeline failed before the stability run: $ITERATION_REASON, see $OUT_DIR/warmup.dut.log"
fi

# The live dma-buf count is sampled after the warm-up and after every cycle
# of the four operations, so a leak in one operation raises every sample.
# Other users of dma-buf change it in steps, a leak raises it in every cycle,
# so the trend of the series is judged, not the endpoints.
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
    cp "$OUT_DIR/iteration.dut.log" "$OUT_DIR/iteration$n.dut.log" 2>/dev/null
    [ -f "$OUT_DIR/iteration.dut.bgr" ] && mv "$OUT_DIR/iteration.dut.bgr" "$OUT_DIR/iteration$n.dut.bgr"
    log_fail "iteration $n/$ITERATIONS ($ITERATION_OP): $ITERATION_REASON, see $OUT_DIR/iteration$n.dut.log"
    [ -n "$first_failure" ] || first_failure="iteration $n ($ITERATION_OP): $ITERATION_REASON"
  fi
  n=$((n + 1))
done
rm -f "$OUT_DIR/iteration.dut.bgr"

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
       test_result_record FAIL "Live dma-buf objects grow steadily across $ran qtivtransform pipelines, $trend (limit $LEAK_TOLERANCE over the run), buffers are leaked, see $series" ;;
    *) leak_note="dma-buf trend not judged (fewer than 2 cycles of 4 pipelines, use at least 8 iterations)" ;;
  esac
fi

gstreamer_kernel_window_faults "$kernel_mark" "$OUT_DIR" "$ran qtivtransform iterations"
case $? in
  0) test_result_record FAIL "$GSTREAMER_FAULT_REASON, see $OUT_DIR/kernel_window.log" ;;
  1) log_info "Kernel log: no GPU or dma-buf fault during the run" ;;
  *) log_warn "Kernel log window unavailable (dmesg not readable), GPU fault check not performed" ;;
esac

if [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
  budget_note=""
  [ "$ran" -lt "$ITERATIONS" ] && budget_note=", stopped at the ${MAX_SECONDS}s budget"
  test_result_record PASS "$ran of $ITERATIONS iterations of rotate, flip, scale-convert and crop passed$budget_note, $leak_note"
fi
test_result_finish
