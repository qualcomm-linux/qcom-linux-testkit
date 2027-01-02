#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_MLVConverter_Stability: runs qtimlvconverter pipelines back to back
# for many iterations, cycling through an NCHW reverse layout, a centred
# disposition, a FLOAT32 normalization and a non-cumulative batch. Every
# iteration must finish, write one tensor per frame and keep the exactly
# known tensor values in its first, middle and last tensor. The live dma-buf
# object count, sampled after every cycle of the four conversions, must not
# grow steadily (no buffer leak) and the kernel log must be free of GPU and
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

TESTNAME="IMSDK_MLVConverter_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=100
MAX_SECONDS=900
LEAK_TOLERANCE=16
FRAMES=30
TOLERANCE=6
ENGINE=""
TIMEOUT=60
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --iterations N        Pipelines to run, 1 to 100000 (default $ITERATIONS). Iteration i runs
                        conversion (i-1) mod 4: NCHW reverse layout, centred disposition,
                        FLOAT32 normalization, non-cumulative batch
  --leak-tolerance N    Allowed steady growth of live dma-buf objects over the run (default $LEAK_TOLERANCE)
  --max-seconds N       Stop starting iterations after this time, 0 = no limit (default $MAX_SECONDS)
  --frames N            Frames per pipeline, at least 1 (default $FRAMES)
  --tolerance N         Largest tensor value difference on the 0-255 scale (default $TOLERANCE)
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
    --iterations|--leak-tolerance|--max-seconds|--frames|--tolerance|--engine|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --iterations) ITERATIONS="$2" ;;
        --leak-tolerance) LEAK_TOLERANCE="$2" ;;
        --max-seconds) MAX_SECONDS="$2" ;;
        --frames) FRAMES="$2" ;;
        --tolerance) TOLERANCE="$2" ;;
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
for value in "$FRAMES" "$TIMEOUT"; do
  is_decimal_in_range "$value" 1 100000 ||
    test_result_finish FAIL "--frames and --timeout take positive integers (got '$value')"
done
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
if ! numeric_compare "$TOLERANCE" ge 0 || ! numeric_compare "$TOLERANCE" lt 30; then
  test_result_finish FAIL "--tolerance takes 0 to 29, the expected channel values differ by at least 64 (got '$TOLERANCE')"
fi

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "${OUT_DIR:?}/.write_test"

log_info "=== $TESTNAME ==="
log_info "Iterations: $ITERATIONS, frames=$FRAMES, conversions: layout disposition normalize batch, dma-buf leak tolerance=$LEAK_TOLERANCE objects"
log_info "Value tolerance: $TOLERANCE on the 0-255 scale, engine=${ENGINE:-element default}, timeout=${TIMEOUT}s"
log_info "Evidence: $OUT_DIR"

# Seed the clock before the first step: the target can boot at 1970 or at the
# image build date, and wall-clock stamps are what ties this log to the rest.
ensure_reasonable_clock || log_warn "System clock is still implausible: $(date 2>/dev/null)"
wait_for_time_sync 20 || log_warn "Continuing with an unsynchronized clock: $(date -u 2>/dev/null)"

gstreamer_imsdk_element_ready qtimlvconverter "$INSTALL" "$OUT_DIR/qtimlvconverter.inspect.txt" "$ENGINE" RGBA ""
case $? in
  0) ;;
  1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
  4) test_result_finish SKIP "$GSTREAMER_READY_REASON" ;;
  *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
esac
gstreamer_need_elements "install gst-plugins-base (videotestsrc) and gst-plugins-good (videobox)" videotestsrc videobox filesink
command -v od >/dev/null 2>&1 ||
  test_result_finish SKIP "Reading tensor values needs od (coreutils or BusyBox), it is not installed"
gstreamer_mlvconverter_operations_supported "$OUT_DIR/qtimlvconverter.inspect.txt" ||
  test_result_finish SKIP "This qtimlvconverter build lacks $GSTREAMER_MLOP_REASON, which the conversions use, update the IMSDK ML plugins (see $OUT_DIR/qtimlvconverter.inspect.txt)"
engine_prop=""
[ -n "$ENGINE" ] && engine_prop="engine=$ENGINE"
# Conversions whose output pool padding has been logged.
PADDING_LOGGED=""

# One pipeline of iteration <n>. Writes the verdict reason to ITERATION_REASON.
run_iteration() {
  case $(( ($1 - 1) % 4 )) in
    0) ITERATION_OP=layout ;;
    1) ITERATION_OP=disposition ;;
    2) ITERATION_OP=normalize ;;
    *) ITERATION_OP="batch" ;;
  esac
  gstreamer_mlvconverter_operation "$ITERATION_OP" "$TOLERANCE" "num-buffers=$FRAMES"
  ITERATION_REASON=""
  ri_log="$OUT_DIR/iteration.dut.log"
  ri_out="$OUT_DIR/iteration.tensors"
  rm -f "${ri_out:?}"
  : >"$OUT_DIR/iteration.values.log"
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$ri_log" \
      "$ML_OP_SRC ! qtimlvconverter name=dut $ML_OP_PROPS $engine_prop ! $ML_OP_CAPS ! filesink location=$ri_out"; then
    ITERATION_REASON="pipeline failed: $GSTREAMER_RUN_REASON"
    return 1
  fi
  # Each buffer holds one tensor, followed by output pool padding when the
  # row is not a multiple of the GPU alignment.
  ri_count=""
  if ! ri_buffer=$(gstreamer_tensor_buffer_bytes "$ri_out" "$ML_OP_TYPE" "$ML_OP_W" "$ML_OP_H" "$ML_OP_C" "$ML_OP_N" "$FRAMES"); then
    ri_buffer=$ML_OP_BYTES
  else
    ri_count=$(gstreamer_raw_frame_count "$ri_out" "$ri_buffer")
  fi
  if [ "$ri_count" != "$FRAMES" ]; then
    ITERATION_REASON="${ri_count:-no} whole buffers of $ri_buffer bytes ($ML_OP_BYTES-byte tensor, $((ri_buffer - ML_OP_BYTES)) bytes of padding, $(gstreamer_file_size_bytes "$ri_out" 2>/dev/null) bytes in total), expected exactly one per frame, $FRAMES"
    return 1
  fi
  if [ "$ri_buffer" -gt "$ML_OP_BYTES" ]; then
    case " $PADDING_LOGGED " in
      *" $ITERATION_OP "*) ;;
      *)
        log_info "$ITERATION_OP: each buffer is $ri_buffer bytes, the $ML_OP_BYTES-byte tensor then $((ri_buffer - ML_OP_BYTES)) bytes of output pool padding (row rounded up to the GPU alignment), only the tensor is checked"
        PADDING_LOGGED="$PADDING_LOGGED $ITERATION_OP"
        ;;
    esac
  fi
  # shellcheck disable=SC2034 # read by gstreamer_tensor_regions_check
  GSTREAMER_TENSOR_BUFFERS=$FRAMES
  for ri_tensor in 0 $((FRAMES / 2)) $((FRAMES - 1)); do
    # shellcheck disable=SC2086 # ML_OP_REGIONS is a list of region arguments.
    if ! gstreamer_tensor_regions_check "$ri_out" "$ML_OP_TYPE" "$ML_OP_LAYOUT" "$ML_OP_W" "$ML_OP_H" "$ML_OP_C" "$ML_OP_N" "$ri_tensor" \
        "$ML_OP_TOL" "$ML_OP_BORDER" "$ML_OP_DEFAULT" $ML_OP_REGIONS >"$OUT_DIR/iteration.values.log"; then
      ITERATION_REASON="tensor $ri_tensor is not $ML_OP_WHAT: $GSTREAMER_TENSOR_REASON"
      return 1
    fi
  done
  return 0
}

# ------------------------------------------------------------ warm-up
log_info "Warm-up iteration (not counted): GPU context, pools and caches are created on first use"
if ! run_iteration 1; then
  cp "$OUT_DIR/iteration.dut.log" "$OUT_DIR/warmup.dut.log" 2>/dev/null
  sed 's/^/[warm-up] /' "$OUT_DIR/iteration.values.log" 2>/dev/null | head -n 10
  test_result_finish FAIL "Warm-up $ITERATION_OP pipeline failed before the stability run: $ITERATION_REASON, see $OUT_DIR/warmup.dut.log"
fi

# The live dma-buf count is sampled after the warm-up and after every cycle
# of the four conversions, so a leak in one conversion raises every sample.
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
    if cp "$OUT_DIR/iteration.values.log" "$OUT_DIR/iteration$n.values.log" 2>/dev/null; then
      sed "s/^/[iteration $n] /" "$OUT_DIR/iteration$n.values.log" | head -n 10
    fi
    [ -f "$OUT_DIR/iteration.tensors" ] && mv "$OUT_DIR/iteration.tensors" "$OUT_DIR/iteration$n.tensors"
    log_fail "iteration $n/$ITERATIONS ($ITERATION_OP): $ITERATION_REASON, see $OUT_DIR/iteration$n.dut.log"
    [ -n "$first_failure" ] || first_failure="iteration $n ($ITERATION_OP): $ITERATION_REASON"
  fi
  n=$((n + 1))
done
rm -f "${OUT_DIR:?}/iteration.tensors"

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
       test_result_record FAIL "Live dma-buf objects grow steadily across $ran qtimlvconverter pipelines, $trend (limit $LEAK_TOLERANCE over the run), buffers are leaked, see $series" ;;
    *) leak_note="dma-buf trend not judged (fewer than 2 cycles of 4 pipelines, use at least 8 iterations)" ;;
  esac
fi

gstreamer_kernel_window_faults "$kernel_mark" "$OUT_DIR" "$ran qtimlvconverter iterations"
case $? in
  0) test_result_record FAIL "$GSTREAMER_FAULT_REASON, see $OUT_DIR/kernel_window.log" ;;
  1) log_info "Kernel log: no GPU or dma-buf fault during the run" ;;
  *) log_warn "Kernel log window unavailable (dmesg not readable), GPU fault check not performed" ;;
esac

if [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
  budget_note=""
  [ "$ran" -lt "$ITERATIONS" ] && budget_note=", stopped at the ${MAX_SECONDS}s budget"
  test_result_record PASS "$ran of $ITERATIONS iterations of layout, disposition, normalize and batch passed$budget_note, $leak_note"
fi
test_result_finish
