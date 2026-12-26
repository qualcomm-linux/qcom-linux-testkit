#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_MLVConverter_Batch_Validation: feeds a sequence of frames in
# different colours (red, green, blue, white, repeated) to qtimlvconverter
# with a UINT8 tensor of batch size N and checks each batch slot. In the
# image-batch-cumulative mode every tensor must hold N consecutive frames
# in arrival order, so frames / N tensors are written in all. In the
# image-batch-non-cumulative mode every frame is converted at once into
# slot 0 of its own tensor and the other slots must stay zero.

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

TESTNAME="IMSDK_MLVConverter_Batch_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
MODES="image-batch-cumulative image-batch-non-cumulative"
BATCH=4
FRAMES=8
WIDTH=320
HEIGHT=240
TENSOR_WIDTH=128
TENSOR_HEIGHT=96
TOLERANCE=6
ENGINE=""
TIMEOUT=60
REQUIRE=0
INSTALL=1
OUT_DIR=""
# videotestsrc patterns of the sequence and their R/G/B values.
PATTERNS="red green blue white"

usage() {
  cat <<USAGE
Usage: $0 [options]
  --modes "m1 m2"        qtimlvconverter mode values (default "$MODES")
  --batch N              Tensor batch size, 2 to 8 (default $BATCH)
  --frames N             Input frames, a multiple of --batch (default $FRAMES)
  --width N --height N   Input frame size (default ${WIDTH}x${HEIGHT})
  --tensor-width N --tensor-height N
                         Tensor image size, at least 32, same aspect ratio as the input
                         (default ${TENSOR_WIDTH}x${TENSOR_HEIGHT})
  --tolerance N          Largest difference of a tensor value to the frame colour (default $TOLERANCE)
  --engine NAME          qtimlvconverter engine property, empty keeps the element default
  --timeout SEC          Bound for each pipeline (default $TIMEOUT)
  --require 0|1          1 = FAIL instead of SKIP when qtimlvconverter is not installed
  --install 0|1          0 = never install IMSDK packages on Debian/Ubuntu (default 1)
  --out-dir DIR          Evidence directory without spaces (default ./logs_$TESTNAME)
USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --modes|--batch|--frames|--width|--height|--tensor-width|--tensor-height|--tolerance|--engine|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --modes) MODES="$2" ;;
        --batch) BATCH="$2" ;;
        --frames) FRAMES="$2" ;;
        --width) WIDTH="$2" ;;
        --height) HEIGHT="$2" ;;
        --tensor-width) TENSOR_WIDTH="$2" ;;
        --tensor-height) TENSOR_HEIGHT="$2" ;;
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

for value in "$WIDTH" "$HEIGHT" "$TENSOR_WIDTH" "$TENSOR_HEIGHT" "$TIMEOUT"; do
  is_decimal_in_range "$value" 1 100000 ||
    test_result_finish FAIL "--width, --height, --tensor-width, --tensor-height and --timeout take positive integers (got '$value')"
done
is_decimal_in_range "$BATCH" 2 8 || test_result_finish FAIL "--batch takes 2 to 8 (got '$BATCH')"
if ! is_decimal_in_range "$FRAMES" 1 64 || [ $((FRAMES % BATCH)) -ne 0 ]; then
  test_result_finish FAIL "--frames takes a multiple of --batch $BATCH up to 64, so no partial batch is left at the end (got '$FRAMES')"
fi
if [ "$TENSOR_WIDTH" -lt 32 ] || [ "$TENSOR_HEIGHT" -lt 32 ]; then
  test_result_finish FAIL "--tensor-width and --tensor-height must be at least 32, qtimlvconverter does not take smaller tensor images (got ${TENSOR_WIDTH}x${TENSOR_HEIGHT})"
fi
if [ $((WIDTH * TENSOR_HEIGHT)) -ne $((HEIGHT * TENSOR_WIDTH)) ]; then
  test_result_finish FAIL "the tensor ${TENSOR_WIDTH}x${TENSOR_HEIGHT} must have the aspect ratio of the input ${WIDTH}x${HEIGHT}, so every slot is filled by its frame"
fi
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
if ! numeric_compare "$TOLERANCE" ge 0 || ! numeric_compare "$TOLERANCE" lt 100; then
  test_result_finish FAIL "--tolerance takes a number from 0 to 99, the frame colours differ by 255 per channel (got '$TOLERANCE')"
fi
[ -n "$MODES" ] || test_result_finish FAIL "--modes must not be empty"
for mode in $MODES; do
  case "$mode" in
    image-batch-cumulative|image-batch-non-cumulative) ;;
    *) test_result_finish FAIL "--modes takes image-batch-cumulative and image-batch-non-cumulative, the ROI modes need detection metadata (got '$mode')" ;;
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
log_info "Modes: $MODES, batch $BATCH, $FRAMES frames ${WIDTH}x${HEIGHT} RGBA cycling $PATTERNS, tensor UINT8 <<$BATCH,$TENSOR_HEIGHT,$TENSOR_WIDTH,3>>"
log_info "Value tolerance: $TOLERANCE, engine=${ENGINE:-element default}, timeout=${TIMEOUT}s, evidence: $OUT_DIR"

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
offered=" $(gstreamer_inspect_enum_nicks "$OUT_DIR/qtimlvconverter.inspect.txt" mode | tr '\n' ' ') "
log_info "qtimlvconverter mode values:$offered"
gstreamer_need_elements "install gstreamer (concat) and gst-plugins-base (videotestsrc)" videotestsrc concat filesink
command -v od >/dev/null 2>&1 ||
  test_result_finish SKIP "Reading tensor values needs od (coreutils or BusyBox), it is not installed"
engine_prop=""
[ -n "$ENGINE" ] && engine_prop="engine=$ENGINE"

# Frame k has pattern k mod 4. concat plays one single-buffer source after
# the other, so the frame order is fixed.
caps="video/x-raw,format=RGBA,width=$WIDTH,height=$HEIGHT,framerate=30/1"
branches=""
k=0
while [ "$k" -lt "$FRAMES" ]; do
  pattern=$(printf '%s\n' "$PATTERNS" | awk -v i=$((k % 4 + 1)) '{ print $i }')
  branches="$branches videotestsrc num-buffers=1 pattern=$pattern ! $caps ! seq."
  k=$((k + 1))
done
# R/G/B of frame <k>.
frame_rgb() {
  case $(( $1 % 4 )) in
    0) echo 255/0/0 ;;
    1) echo 0/255/0 ;;
    2) echo 0/0/255 ;;
    *) echo 255/255/255 ;;
  esac
}

for mode in $MODES; do
  case_id="$mode"
  case "$offered" in
    *" $mode "*) ;;
    *)
      test_result_record SKIP "$case_id: this qtimlvconverter build has no mode '$mode' (offers:$offered)"
      continue
      ;;
  esac
  if [ "$mode" = image-batch-cumulative ]; then
    expect_tensors=$((FRAMES / BATCH))
  else
    expect_tensors=$FRAMES
  fi
  dut="$OUT_DIR/$case_id.tensors"
  rm -f "${dut:?}"
  log_info "--- $case_id: $FRAMES frames into batch $BATCH, expected $expect_tensors tensors"
  dut_pipe="concat name=seq ! $caps ! qtimlvconverter name=dut mode=$mode $engine_prop ! neural-network/tensors,type=UINT8,dimensions=<<$BATCH,$TENSOR_HEIGHT,$TENSOR_WIDTH,3>> ! filesink location=$dut$branches"
  log_info "$case_id: gst-launch-1.0 $dut_pipe"
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$case_id.dut.log" "$dut_pipe"; then
    tail -n 15 "$OUT_DIR/$case_id.dut.log" | sed "s/^/[$case_id] /"
    test_result_record FAIL "$case_id: qtimlvconverter pipeline failed: $GSTREAMER_RUN_REASON, see $OUT_DIR/$case_id.dut.log"
    continue
  fi
  dut_caps=$(gstreamer_log_pad_caps "$OUT_DIR/$case_id.dut.log" dut src)
  log_info "$case_id: qtimlvconverter src caps: ${dut_caps:-none reported}"
  case_failed=0
  tensor=0
  while [ "$tensor" -lt "$expect_tensors" ]; do
    # Slot areas of this tensor: rows s x H to (s + 1) x H - 1 hold slot s.
    set --
    if [ "$mode" = image-batch-cumulative ]; then
      default=-
      slot=0
      while [ "$slot" -lt "$BATCH" ]; do
        set -- "$@" "0,$((slot * TENSOR_HEIGHT)),$TENSOR_WIDTH,$TENSOR_HEIGHT=$(frame_rgb $((tensor * BATCH + slot)))"
        slot=$((slot + 1))
      done
    else
      default=0/0/0
      set -- "0,0,$TENSOR_WIDTH,$TENSOR_HEIGHT=$(frame_rgb "$tensor")"
    fi
    log_info "$case_id: tensor $tensor expects areas $*, elsewhere ${default}"
    # One buffer per tensor, the tensor at its start.
    # shellcheck disable=SC2034 # read by gstreamer_tensor_regions_check
    GSTREAMER_TENSOR_BUFFERS=$expect_tensors
    gstreamer_tensor_regions_check "$dut" u8 nhwc "$TENSOR_WIDTH" "$TENSOR_HEIGHT" 3 "$BATCH" "$tensor" "$TOLERANCE" 0 "$default" "$@"
    case $? in
      0) ;;
      2)
        test_result_record FAIL "$case_id: tensor $tensor does not hold the expected frames in its batch slots: $GSTREAMER_TENSOR_REASON, see $dut"
        case_failed=1
        break
        ;;
      *)
        test_result_record FAIL "$case_id: $GSTREAMER_TENSOR_REASON"
        case_failed=1
        break
        ;;
    esac
    tensor=$((tensor + 1))
  done
  [ "$case_failed" -eq 0 ] || continue
  if [ "$GSTREAMER_TENSOR_FRAMES" -ne "$expect_tensors" ]; then
    test_result_record FAIL "$case_id: $GSTREAMER_TENSOR_FRAMES tensors written for $FRAMES frames at batch $BATCH, expected $expect_tensors, see $OUT_DIR/$case_id.dut.log"
    continue
  fi
  if [ "$mode" = image-batch-cumulative ]; then
    test_result_record PASS "$case_id: $expect_tensors tensors, each holding $BATCH consecutive frames in arrival order"
  else
    test_result_record PASS "$case_id: $expect_tensors tensors, each frame in slot 0 and the other $((BATCH - 1)) slots zero"
  fi
  rm -f "${dut:?}"
done

test_result_finish
