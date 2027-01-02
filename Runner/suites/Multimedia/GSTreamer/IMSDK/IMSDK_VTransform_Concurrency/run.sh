#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VTransform_Concurrency: runs several qtivtransform pipelines at the
# same time in separate processes, each a different operation (rotation,
# mirroring, scaling with format conversion, crop) on a live 30 fps source.
# Every instance must overlap the others, finish, negotiate its output size
# and write every frame with the content of its software reference, and the
# kernel log must stay free of GPU and dma-buf faults.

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

TESTNAME="IMSDK_VTransform_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
INSTANCES=4
WIDTH=640
HEIGHT=480
FRAMES=150
PATTERN="smpte-rp-219"
MAX_MAD=8
ENGINE=""
TIMEOUT=120
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --instances N         Concurrent pipelines, 2 to 16 (default $INSTANCES). Instance i runs
                        operation (i-1) mod 4: rotate=90CW RGBA, flip-horizontal NV12,
                        NV12 to RGBA at half size, crop of the centre quarter NV12
  --width N --height N  Input frame size, multiples of 16 (default ${WIDTH}x${HEIGHT})
  --frames N            Frames per pipeline at 30 fps (default $FRAMES)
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
    --instances|--width|--height|--frames|--pattern|--max-mad|--engine|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --instances) INSTANCES="$2" ;;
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

is_decimal_in_range "$INSTANCES" 2 16 || test_result_finish FAIL "--instances takes 2 to 16 (got '$INSTANCES')"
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
log_info "Instances: $INSTANCES, input ${WIDTH}x${HEIGHT} at 30 fps, frames=$FRAMES, pattern=$PATTERN"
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

# ------------------------------------------------------- concurrent run
kernel_mark=$(kernel_log_mark 2>/dev/null || true)
i=1
while [ "$i" -le "$INSTANCES" ]; do
  case $(( (i - 1) % 4 )) in
    0) operation=rotate ;;
    1) operation=flip ;;
    2) operation=scale-convert ;;
    *) operation=crop ;;
  esac
  gstreamer_vtransform_operation "$operation" "$WIDTH" "$HEIGHT"
  pipe="videotestsrc is-live=true num-buffers=$FRAMES pattern=$PATTERN ! video/x-raw,format=$VT_OP_FORMAT,width=$WIDTH,height=$HEIGHT,framerate=30/1 ! qtivtransform name=dut $VT_OP_PROPS $engine_prop ! $VT_OP_OUT_CAPS ! $to_bgr ! filesink location=$OUT_DIR/instance$i.dut.bgr"
  log_info "instance $i ($operation): gst-launch-1.0 $pipe"
  printf '%s\n' "$operation" >"$OUT_DIR/instance$i.operation"
  (
    monotonic_ms_now
    printf '%s\n' "$MONOTONIC_MS" >"$OUT_DIR/instance$i.start"
    gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/instance$i.dut.log" "$pipe"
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
  if [ "$rc" != 0 ]; then
    tail -n 15 "$OUT_DIR/instance$i.dut.log" | sed "s/^/[$id] /"
    test_result_record FAIL "$id: pipeline failed while $INSTANCES instances ran: ${reason:-no status}, see $OUT_DIR/instance$i.dut.log"
    i=$((i + 1))
    continue
  fi
  gstreamer_vtransform_operation "$operation" "$WIDTH" "$HEIGHT"
  gstreamer_log_caps_expect "$OUT_DIR/instance$i.dut.log" dut src "$VT_OP_W" "$VT_OP_H" "$VT_OP_OUT_FORMAT"
  caps_ok=$?
  log_info "$id: qtivtransform src caps: ${GSTREAMER_CAPS:-none reported}"
  if [ "$caps_ok" -ne 0 ]; then
    test_result_record FAIL "$id: qtivtransform $GSTREAMER_CAPS_REASON"
    i=$((i + 1))
    continue
  fi
  log_info "$id: checking content against $operation reference"
  if gstreamer_raw_capture_matches "$OUT_DIR/instance$i.dut.bgr" "$OUT_DIR/$operation.ref.bgr" \
      "$OUT_DIR/$operation.control.bgr" $((VT_OP_W * VT_OP_H * 3)) "$FRAMES" "$MAX_MAD"; then
    test_result_record PASS "$id: ${VT_OP_W}x${VT_OP_H} $VT_OP_OUT_FORMAT, $FRAMES frames, content matches the $operation reference"
    rm -f "$OUT_DIR/instance$i.dut.bgr"
  else
    test_result_record FAIL "$id: $GSTREAMER_MATCH_REASON while $INSTANCES instances ran, compare $OUT_DIR/instance$i.dut.bgr with $OUT_DIR/$operation.ref.bgr"
  fi
  i=$((i + 1))
done

gstreamer_kernel_window_faults "$kernel_mark" "$OUT_DIR" "$INSTANCES concurrent qtivtransform pipelines"
case $? in
  0) test_result_record FAIL "$GSTREAMER_FAULT_REASON, see $OUT_DIR/kernel_window.log" ;;
  1) log_info "Kernel log: no GPU or dma-buf fault during the run" ;;
  *) log_warn "Kernel log window unavailable (dmesg not readable), GPU fault check not performed" ;;
esac

if [ "$overlap" -lt "$min_overlap" ]; then
  test_result_finish_skip_unless_failed "The $INSTANCES instances ran together for only $overlap ms, less than half of the ${FRAMES}-frame stream (last start $last_start ms, first end ${first_end:-?} ms), increase --frames so the pipelines overlap"
fi
test_result_finish
