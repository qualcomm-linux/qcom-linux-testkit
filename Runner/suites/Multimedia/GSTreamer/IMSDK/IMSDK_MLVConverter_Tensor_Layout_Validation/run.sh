#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_MLVConverter_Tensor_Layout_Validation: converts a solid colour
# video to UINT8 tensors with qtimlvconverter and checks every tensor
# element. Each case sets the tensor layout (NHWC interleaved or NCHW one
# plane per channel), the channel count (3 or 4) and the subpixel-layout
# property (regular RGB order or reverse BGR order). The colour has a
# different value in every channel, so a swapped channel order or a
# planar tensor written interleaved does not match.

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

TESTNAME="IMSDK_MLVConverter_Tensor_Layout_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CASES="nhwc:3:regular nhwc:3:reverse nchw:3:regular nchw:3:reverse nhwc:4:regular nhwc:4:reverse"
FORMATS="RGBA NV12"
COLOR="0x2080C0"
WIDTH=320
HEIGHT=240
TENSOR_WIDTH=256
TENSOR_HEIGHT=192
FRAMES=4
TOLERANCE=6
ENGINE=""
TIMEOUT=60
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --cases "c1 c2"        LAYOUT:CHANNELS:SUBPIXEL entries, LAYOUT nhwc or nchw, CHANNELS 3 or 4,
                         SUBPIXEL regular or reverse (default "$CASES")
  --formats "f1 f2"      Raw input formats (default "$FORMATS")
  --color 0xRRGGBB       Input colour, every channel different (default $COLOR)
  --width N --height N   Input frame size (default ${WIDTH}x${HEIGHT})
  --tensor-width N --tensor-height N
                         Tensor image size, at least 32, same aspect ratio as the input
                         (default ${TENSOR_WIDTH}x${TENSOR_HEIGHT})
  --frames N             Frames, and so tensors, per pipeline (default $FRAMES)
  --tolerance N          Largest difference of a tensor value to the reference colour (default $TOLERANCE)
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
    --cases|--formats|--color|--width|--height|--tensor-width|--tensor-height|--frames|--tolerance|--engine|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --cases) CASES="$2" ;;
        --formats) FORMATS="$2" ;;
        --color) COLOR="$2" ;;
        --width) WIDTH="$2" ;;
        --height) HEIGHT="$2" ;;
        --tensor-width) TENSOR_WIDTH="$2" ;;
        --tensor-height) TENSOR_HEIGHT="$2" ;;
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

for value in "$WIDTH" "$HEIGHT" "$TENSOR_WIDTH" "$TENSOR_HEIGHT" "$FRAMES" "$TIMEOUT"; do
  is_decimal_in_range "$value" 1 100000 ||
    test_result_finish FAIL "--width, --height, --tensor-width, --tensor-height, --frames and --timeout take positive integers (got '$value')"
done
if [ "$TENSOR_WIDTH" -lt 32 ] || [ "$TENSOR_HEIGHT" -lt 32 ]; then
  test_result_finish FAIL "--tensor-width and --tensor-height must be at least 32, qtimlvconverter does not take smaller tensor images (got ${TENSOR_WIDTH}x${TENSOR_HEIGHT})"
fi
if [ $((WIDTH * TENSOR_HEIGHT)) -ne $((HEIGHT * TENSOR_WIDTH)) ]; then
  test_result_finish FAIL "the tensor ${TENSOR_WIDTH}x${TENSOR_HEIGHT} must have the aspect ratio of the input ${WIDTH}x${HEIGHT}, so the image fills the whole tensor (the disposition test covers padding)"
fi
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
numeric_compare "$TOLERANCE" ge 0 || test_result_finish FAIL "--tolerance takes a non-negative number (got '$TOLERANCE')"
[ -n "$FORMATS" ] || test_result_finish FAIL "--formats must not be empty"
[ -n "$CASES" ] || test_result_finish FAIL "--cases must not be empty"
for kase in $CASES; do
  case "$kase" in
    nhwc:[34]:regular|nhwc:[34]:reverse|nchw:[34]:regular|nchw:[34]:reverse) ;;
    *) test_result_finish FAIL "--cases takes LAYOUT:CHANNELS:SUBPIXEL with nhwc or nchw, 3 or 4, regular or reverse (got '$kase')" ;;
  esac
done
case "$COLOR" in
  0x[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]) ;;
  *) test_result_finish FAIL "--color takes 0xRRGGBB (got '$COLOR')" ;;
esac
# Channel values closer than twice the tolerance, to each other or to the
# alpha value 255, could hide a swap.
color_gap=$(printf '%d %d %d\n' "0x$(printf '%s' "$COLOR" | cut -c3-4)" "0x$(printf '%s' "$COLOR" | cut -c5-6)" "0x$(printf '%s' "$COLOR" | cut -c7-8)" |
  awk '{ n = split($1 " " $2 " " $3 " 255", v, " "); m = 255
         for (i = 1; i < n; i++) for (j = i + 1; j <= n; j++) { d = v[i] - v[j]; if (d < 0) d = -d; if (d < m) m = d }
         print m }')
if ! numeric_compare "$color_gap" gt "$(awk -v t="$TOLERANCE" 'BEGIN { print 2 * t }')"; then
  test_result_finish FAIL "--color $COLOR: the channels, and each channel and the alpha value 255, must differ by more than twice --tolerance $TOLERANCE (smallest difference $color_gap), otherwise a swapped channel could match"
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
log_info "Cases: $CASES, input formats: $FORMATS, colour $COLOR, input ${WIDTH}x${HEIGHT}, tensor image ${TENSOR_WIDTH}x${TENSOR_HEIGHT}, $FRAMES frames"
log_info "Value tolerance: $TOLERANCE, engine=${ENGINE:-element default}, timeout=${TIMEOUT}s"
log_info "Evidence: $OUT_DIR"

# Seed the clock before the first step: the target can boot at 1970 or at the
# image build date, and wall-clock stamps are what ties this log to the rest.
ensure_reasonable_clock || log_warn "System clock is still implausible: $(date 2>/dev/null)"
wait_for_time_sync 20 || log_warn "Continuing with an unsynchronized clock: $(date -u 2>/dev/null)"

gstreamer_imsdk_element_ready qtimlvconverter "$INSTALL" "$OUT_DIR/qtimlvconverter.inspect.txt" "$ENGINE" "$FORMATS" ""
case $? in
  0) ;;
  1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
  4) test_result_finish SKIP "$GSTREAMER_READY_REASON" ;;
  5) test_result_finish FAIL "--formats: $GSTREAMER_READY_REASON" ;;
  *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
esac
layouts=" $(gstreamer_inspect_enum_nicks "$OUT_DIR/qtimlvconverter.inspect.txt" subpixel-layout | tr '\n' ' ') "
log_info "qtimlvconverter subpixel-layout values:$layouts"
gstreamer_need_elements "install gst-plugins-base (videotestsrc, videoconvert)" videotestsrc videoconvert filesink
command -v od >/dev/null 2>&1 ||
  test_result_finish SKIP "Reading tensor values needs od (coreutils or BusyBox), it is not installed"
engine_prop=""
[ -n "$ENGINE" ] && engine_prop="engine=$ENGINE"
rgb=$(printf '%s' "$COLOR" | cut -c3-8)

for fmt in $FORMATS; do
  # The software conversion of the same input gives the expected colour,
  # which for YUV input includes the colour conversion.
  ref_id="reference_$fmt"
  ref_file="$OUT_DIR/$ref_id.bgr"
  ref_pipe="videotestsrc num-buffers=1 pattern=solid-color foreground-color=0xFF$rgb ! video/x-raw,format=$fmt,width=$WIDTH,height=$HEIGHT,framerate=30/1 ! videoconvert ! video/x-raw,format=BGR ! filesink location=$ref_file"
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$ref_id.log" "$ref_pipe"; then
    test_result_record FAIL "$ref_id: software reference pipeline failed: $GSTREAMER_RUN_REASON, see $OUT_DIR/$ref_id.log"
    continue
  fi
  if ! bgr=$(gstreamer_raw_pixel_bgr "$ref_file" 0 $((WIDTH * HEIGHT * 3)) "$WIDTH" $((WIDTH / 2)) $((HEIGHT / 2))); then
    test_result_record FAIL "$ref_id: the centre pixel of the software reference $ref_file could not be read"
    continue
  fi
  ref_b=$(printf '%s\n' "$bgr" | awk '{ print $1 }')
  ref_g=$(printf '%s\n' "$bgr" | awk '{ print $2 }')
  ref_r=$(printf '%s\n' "$bgr" | awk '{ print $3 }')
  log_info "$fmt input: reference colour R G B = $ref_r $ref_g $ref_b"
  for kase in $CASES; do
    layout=${kase%%:*}
    rest=${kase#*:}
    channels=${rest%%:*}
    subpixel=${rest#*:}
    case_id="${layout}_${channels}ch_${subpixel}_$fmt"
    case "$layouts" in
      *" $subpixel "*) ;;
      *)
        test_result_record SKIP "$case_id: this qtimlvconverter build has no subpixel-layout '$subpixel' (offers:$layouts)"
        continue
        ;;
    esac
    if [ "$subpixel" = regular ]; then
      expect="$ref_r/$ref_g/$ref_b"
    else
      expect="$ref_b/$ref_g/$ref_r"
    fi
    [ "$channels" = 4 ] && expect="$expect/255"
    if [ "$layout" = nhwc ]; then
      dims="1,$TENSOR_HEIGHT,$TENSOR_WIDTH,$channels"
    else
      dims="1,$channels,$TENSOR_HEIGHT,$TENSOR_WIDTH"
    fi
    dut="$OUT_DIR/$case_id.tensors"
    rm -f "${dut:?}"
    log_info "--- $case_id: UINT8 <<$dims>>, subpixel-layout=$subpixel, expected values $expect per pixel"
    dut_pipe="videotestsrc num-buffers=$FRAMES pattern=solid-color foreground-color=0xFF$rgb ! video/x-raw,format=$fmt,width=$WIDTH,height=$HEIGHT,framerate=30/1 ! qtimlvconverter name=dut subpixel-layout=$subpixel $engine_prop ! neural-network/tensors,type=UINT8,dimensions=<<$dims>> ! filesink location=$dut"
    log_info "$case_id: gst-launch-1.0 $dut_pipe"
    if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$case_id.dut.log" "$dut_pipe"; then
      tail -n 15 "$OUT_DIR/$case_id.dut.log" | sed "s/^/[$case_id] /"
      test_result_record FAIL "$case_id: qtimlvconverter pipeline failed: $GSTREAMER_RUN_REASON, see $OUT_DIR/$case_id.dut.log"
      continue
    fi
    dut_caps=$(gstreamer_log_pad_caps "$OUT_DIR/$case_id.dut.log" dut src)
    log_info "$case_id: qtimlvconverter src caps: ${dut_caps:-none reported}"
    # One buffer per input frame, the tensor at its start.
    # shellcheck disable=SC2034 # read by gstreamer_tensor_regions_check
    GSTREAMER_TENSOR_BUFFERS=$FRAMES
    gstreamer_tensor_regions_check "$dut" u8 "$layout" "$TENSOR_WIDTH" "$TENSOR_HEIGHT" "$channels" 1 all "$TOLERANCE" 0 "$expect"
    tensor_rc=$?
    if [ "$tensor_rc" -eq 0 ] && [ "$GSTREAMER_TENSOR_FRAMES" -ne "$FRAMES" ]; then
      test_result_record FAIL "$case_id: $GSTREAMER_TENSOR_FRAMES tensors written for $FRAMES input frames, see $OUT_DIR/$case_id.dut.log"
      continue
    fi
    case $tensor_rc in
      0) ;;
      2)
        test_result_record FAIL "$case_id: tensor values are not the $layout ${channels}-channel $subpixel layout of colour R G B $ref_r $ref_g $ref_b: $GSTREAMER_TENSOR_REASON, see $dut"
        continue
        ;;
      *)
        test_result_record FAIL "$case_id: $GSTREAMER_TENSOR_REASON"
        continue
        ;;
    esac
    test_result_record PASS "$case_id: $FRAMES UINT8 tensors <<$dims>>, every value matches $expect ($GSTREAMER_TENSOR_REASON)"
    rm -f "${dut:?}"
  done
  rm -f "${ref_file:?}"
done

test_result_finish
