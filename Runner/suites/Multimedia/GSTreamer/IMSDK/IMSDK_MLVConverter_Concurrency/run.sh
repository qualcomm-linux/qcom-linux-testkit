#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_MLVConverter_Concurrency: runs several qtimlvconverter pipelines
# at the same time in separate processes, each a different conversion (an
# NCHW reverse layout, a centred disposition, a FLOAT32 normalization, a
# non-cumulative batch) of live sources at 30 fps. Every instance must
# overlap the others, finish, write one tensor per frame and keep the
# exactly known tensor values, and the kernel log must stay free of GPU
# and dma-buf faults.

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

TESTNAME="IMSDK_MLVConverter_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
INSTANCES=4
FRAMES=150
TOLERANCE=6
ENGINE=""
TIMEOUT=120
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --instances N         Concurrent pipelines, 2 to 16 (default $INSTANCES). Instance i runs
                        conversion (i-1) mod 4: NCHW reverse layout, centred disposition,
                        FLOAT32 normalization, non-cumulative batch
  --frames N            Frames per pipeline at 30 fps (default $FRAMES)
  --tolerance N         Largest tensor value difference on the 0-255 scale (default $TOLERANCE)
  --engine NAME         qtimlvconverter engine property, empty keeps the element default
  --timeout SEC         Bound for each pipeline (default $TIMEOUT)
  --require 0|1         1 = FAIL instead of SKIP when qtimlvconverter is not installed
  --install 0|1         0 = never install IMSDK packages on Debian/Ubuntu (default 1)
  --out-dir DIR         Evidence directory without spaces (default ./logs_$TESTNAME)
USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
pids=""
# stop_instances: cleanup callback, stops the background pipelines and their
# gst-launch-1.0 children when the test is interrupted.
stop_instances() {
  [ -n "$pids" ] || return 0
  # shellcheck disable=SC2086 # pids is a list of process ids.
  stop_saved=$(process_descendants $pids 2>/dev/null)
  # shellcheck disable=SC2086 # pids is a list of process ids.
  kill $pids 2>/dev/null
  process_kill_saved TERM "$stop_saved"
  return 0
}
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=stop_instances
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --instances|--frames|--tolerance|--engine|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --instances) INSTANCES="$2" ;;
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

is_decimal_in_range "$INSTANCES" 2 16 || test_result_finish FAIL "--instances takes 2 to 16 (got '$INSTANCES')"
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
log_info "Instances: $INSTANCES, live RGBA sources at 30 fps, frames=$FRAMES, conversions: layout disposition normalize batch"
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

# ------------------------------------------------------- concurrent run
kernel_mark=$(kernel_log_mark 2>/dev/null || true)
i=1
while [ "$i" -le "$INSTANCES" ]; do
  case $(( (i - 1) % 4 )) in
    0) operation=layout ;;
    1) operation=disposition ;;
    2) operation=normalize ;;
    *) operation="batch" ;;
  esac
  gstreamer_mlvconverter_operation "$operation" "$TOLERANCE" "is-live=true num-buffers=$FRAMES"
  dut_pipe="$ML_OP_SRC ! qtimlvconverter name=dut $ML_OP_PROPS $engine_prop ! $ML_OP_CAPS ! filesink location=$OUT_DIR/instance$i.tensors"
  log_info "instance $i ($operation): gst-launch-1.0 $dut_pipe"
  printf '%s\n' "$operation" >"$OUT_DIR/instance$i.operation"
  (
    monotonic_ms_now
    printf '%s\n' "$MONOTONIC_MS" >"$OUT_DIR/instance$i.start"
    gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/instance$i.dut.log" "$dut_pipe"
    printf '%s %s\n' "$?" "$GSTREAMER_RUN_REASON" >"$OUT_DIR/instance$i.rc"
    monotonic_ms_now
    printf '%s\n' "$MONOTONIC_MS" >"$OUT_DIR/instance$i.end"
  ) &
  pids="$pids $!"
  i=$((i + 1))
done
for pid in $pids; do
  wait "$pid"
done
# All waited for, their ids may be reused from here on.
pids=""

# Every instance must have started before the first one ended, otherwise the
# pipelines ran one after another and nothing concurrent was tested.
last_start=0
first_end=""
i=1
while [ "$i" -le "$INSTANCES" ]; do
  start=$(cat "$OUT_DIR/instance$i.start" 2>/dev/null)
  end=$(cat "$OUT_DIR/instance$i.end" 2>/dev/null)
  log_info "instance $i: started ${start:-?} ms, ended ${end:-?} ms (monotonic)"
  if is_unsigned_number "$start" && [ "$start" -gt "$last_start" ]; then
    last_start=$start
  fi
  if is_unsigned_number "$end" && { [ -z "$first_end" ] || [ "$end" -lt "$first_end" ]; }; then
    first_end=$end
  fi
  i=$((i + 1))
done
overlap=0
if [ -n "$first_end" ] && [ "$last_start" -lt "$first_end" ]; then
  overlap=$((first_end - last_start))
fi
# Process start and end include plugin loading and teardown, so the overlap
# must cover at least half of the streaming time before it counts.
min_overlap=$((FRAMES * 1000 / 30 / 2))
log_info "All $INSTANCES instances ran together for $overlap ms (needs at least $min_overlap ms, half of the ${FRAMES}-frame stream at 30 fps)"

i=1
while [ "$i" -le "$INSTANCES" ]; do
  operation=$(cat "$OUT_DIR/instance$i.operation")
  read -r rc reason <"$OUT_DIR/instance$i.rc" || rc=1
  id="instance${i}_$operation"
  dut="$OUT_DIR/instance$i.tensors"
  if [ "$rc" != 0 ]; then
    tail -n 15 "$OUT_DIR/instance$i.dut.log" | sed "s/^/[$id] /"
    test_result_record FAIL "$id: pipeline failed while $INSTANCES instances ran: ${reason:-no status}, see $OUT_DIR/instance$i.dut.log"
    i=$((i + 1))
    continue
  fi
  gstreamer_mlvconverter_operation "$operation" "$TOLERANCE" ""
  dut_caps=$(gstreamer_log_pad_caps "$OUT_DIR/instance$i.dut.log" dut src)
  log_info "$id: qtimlvconverter src caps: ${dut_caps:-none reported}"
  # A non-zero status means an empty file or a partial trailing buffer.
  # Each buffer holds one tensor, followed by output pool padding when the
  # row is not a multiple of the GPU alignment.
  count=""
  if ! buffer=$(gstreamer_tensor_buffer_bytes "$dut" "$ML_OP_TYPE" "$ML_OP_W" "$ML_OP_H" "$ML_OP_C" "$ML_OP_N" "$FRAMES"); then
    buffer=$ML_OP_BYTES
  else
    count=$(gstreamer_raw_frame_count "$dut" "$buffer")
  fi
  if [ "$count" != "$FRAMES" ]; then
    test_result_record FAIL "$id: $dut holds ${count:-no} whole buffers of $buffer bytes ($ML_OP_BYTES-byte tensor, $((buffer - ML_OP_BYTES)) bytes of padding, $(gstreamer_file_size_bytes "$dut" 2>/dev/null) bytes in total), expected exactly one per frame, $FRAMES"
    i=$((i + 1))
    continue
  fi
  # The first, middle and last tensors are read in full, every tensor is
  # counted.
  failed=""
  # shellcheck disable=SC2034 # read by gstreamer_tensor_regions_check
  GSTREAMER_TENSOR_BUFFERS=$FRAMES
  for tensor in 0 $((FRAMES / 2)) $((FRAMES - 1)); do
    # shellcheck disable=SC2086 # ML_OP_REGIONS is a list of region arguments.
    if ! gstreamer_tensor_regions_check "$dut" "$ML_OP_TYPE" "$ML_OP_LAYOUT" "$ML_OP_W" "$ML_OP_H" "$ML_OP_C" "$ML_OP_N" "$tensor" \
      "$ML_OP_TOL" "$ML_OP_BORDER" "$ML_OP_DEFAULT" $ML_OP_REGIONS; then
      failed="tensor $tensor: $GSTREAMER_TENSOR_REASON"
      break
    fi
  done
  if [ -n "$failed" ]; then
    test_result_record FAIL "$id: tensor values are not $ML_OP_WHAT while $INSTANCES instances ran, $failed, see $dut"
  else
    test_result_record PASS "$id: $FRAMES tensors, first, middle and last hold $ML_OP_WHAT"
    rm -f "${dut:?}"
  fi
  i=$((i + 1))
done

gstreamer_kernel_window_faults "$kernel_mark" "$OUT_DIR" "$INSTANCES concurrent qtimlvconverter pipelines"
case $? in
  0) test_result_record FAIL "$GSTREAMER_FAULT_REASON, see $OUT_DIR/kernel_window.log" ;;
  1) log_info "Kernel log: no GPU or dma-buf fault during the run" ;;
  *) log_warn "Kernel log window unavailable (dmesg not readable), GPU fault check not performed" ;;
esac

if [ "$overlap" -lt "$min_overlap" ]; then
  test_result_finish_skip_unless_failed "The $INSTANCES instances ran together for only $overlap ms, less than half of the ${FRAMES}-frame stream (last start $last_start ms, first end ${first_end:-?} ms), increase --frames so the pipelines overlap"
fi
test_result_finish
