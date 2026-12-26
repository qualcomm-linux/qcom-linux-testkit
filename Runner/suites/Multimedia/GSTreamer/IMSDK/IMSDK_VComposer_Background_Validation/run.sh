#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VComposer_Background_Validation: places a half-size input in the
# centre of a larger output with the qtivcomposer position and dimensions
# pad properties and fills the rest with the background property
# (0xRRGGBBAA). The output size set in the caps must be kept, the corner
# pixels must have the colour of a software reference with a solid colour
# layer below the input, and every frame must match that reference. The
# default black background is the negative control, and a colour with
# different red and blue values catches swapped colour channels.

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

TESTNAME="IMSDK_VComposer_Background_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
COLORS="0x2080C0FF 0xE0E0E0FF"
FORMATS="RGBA NV12"
WIDTH=320
HEIGHT=256
FRAMES=10
MAX_MAD=8
ENGINE=""
TIMEOUT=60
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --colors "c1 c2"      Background colours 0xRRGGBBAA with alpha FF, not black (default "$COLORS")
  --formats "f1 f2"     Raw formats in and out of qtivcomposer (default "$FORMATS")
  --width N --height N  Frame size, multiples of 16 (default ${WIDTH}x${HEIGHT})
  --frames N            Frames per pipeline (default $FRAMES)
  --max-mad N           Largest mean absolute byte difference to the reference (default $MAX_MAD)
  --engine NAME         qtivcomposer engine property, empty keeps the element default
  --timeout SEC         Bound for each pipeline (default $TIMEOUT)
  --require 0|1         1 = FAIL instead of SKIP when qtivcomposer is not installed
  --install 0|1         0 = never install IMSDK packages on Debian/Ubuntu (default 1)
  --out-dir DIR         Evidence directory without spaces (default ./logs_$TESTNAME)
USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --colors|--formats|--width|--height|--frames|--max-mad|--engine|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --colors) COLORS="$2" ;;
        --formats) FORMATS="$2" ;;
        --width) WIDTH="$2" ;;
        --height) HEIGHT="$2" ;;
        --frames) FRAMES="$2" ;;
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

for value in "$WIDTH" "$HEIGHT" "$FRAMES" "$TIMEOUT"; do
  is_decimal_in_range "$value" 1 100000 ||
    test_result_finish FAIL "--width, --height, --frames and --timeout take positive integers (got '$value')"
done
if [ $((WIDTH % 16)) -ne 0 ] || [ $((HEIGHT % 16)) -ne 0 ]; then
  test_result_finish FAIL "--width and --height must be multiples of 16 so the half and quarter size layers have no row padding (got ${WIDTH}x${HEIGHT})"
fi
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
numeric_compare "$MAX_MAD" ge 0 || test_result_finish FAIL "--max-mad takes a non-negative number (got '$MAX_MAD')"
[ -n "$FORMATS" ] || test_result_finish FAIL "--formats must not be empty"
for color in $COLORS; do
  case "$color" in
    0x[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][Ff][Ff]) ;;
    *) test_result_finish FAIL "--colors take opaque 0xRRGGBBFF values, the alpha only applies to formats with alpha (got '$color')" ;;
  esac
  case "$color" in
    0x000000[Ff][Ff]) test_result_finish FAIL "--colors must not be black, black is the default background and the negative control" ;;
  esac
done
[ -n "$COLORS" ] || test_result_finish FAIL "--colors must not be empty"

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "$OUT_DIR/.write_test"

log_info "=== $TESTNAME ==="
log_info "Colours: $COLORS, formats: $FORMATS, frames=$FRAMES, output ${WIDTH}x${HEIGHT}, input $((WIDTH / 2))x$((HEIGHT / 2)) smpte-rp-219 in the centre"
log_info "Content threshold: mean absolute difference <= $MAX_MAD, engine=${ENGINE:-element default}, timeout=${TIMEOUT}s"
log_info "Evidence: $OUT_DIR"

gstreamer_imsdk_element_ready qtivcomposer "$INSTALL" "$OUT_DIR/qtivcomposer.inspect.txt" "$ENGINE" "$FORMATS" "$FORMATS"
case $? in
  0) ;;
  1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
  4) test_result_finish SKIP "$GSTREAMER_READY_REASON" ;;
  5) test_result_finish FAIL "--formats: $GSTREAMER_READY_REASON" ;;
  *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
esac
gstreamer_need_elements "install gst-plugins-base (compositor, videotestsrc, videoconvert)" videotestsrc compositor videoconvert filesink
if ! command -v cmp >/dev/null 2>&1 && ! command -v od >/dev/null 2>&1; then
  test_result_finish SKIP "Frame comparison needs cmp or od (diffutils, coreutils or BusyBox), neither is installed"
fi
command -v od >/dev/null 2>&1 ||
  test_result_finish SKIP "The background colour check reads pixels with od (coreutils or BusyBox), it is not installed"
engine_prop=""
[ -n "$ENGINE" ] && engine_prop="engine=$ENGINE"
to_bgr="videoconvert ! video/x-raw,format=BGR"
small_w=$((WIDTH / 2))
small_h=$((HEIGHT / 2))
small_x=$((WIDTH / 4))
small_y=$((HEIGHT / 4))
exp_w=$WIDTH
exp_h=$HEIGHT

for fmt in $FORMATS; do
  for color in $COLORS; do
    case_id="background_${color}_$fmt"
    # videotestsrc takes 0xAARRGGBB, the background property 0xRRGGBBAA.
    rgb=$(printf '%s' "$color" | cut -c3-8)
    log_info "--- $case_id: background=$color around the input, control black"
    small_caps="video/x-raw,format=$fmt,width=$small_w,height=$small_h,framerate=30/1"
    # The references go through the format under test, like the output.
    fill_caps="video/x-raw,format=BGRA,width=$WIDTH,height=$HEIGHT,framerate=30/1"
    ref_pipe="videotestsrc num-buffers=1 pattern=solid-color foreground-color=0xFF$rgb ! $fill_caps ! ref.sink_0 videotestsrc num-buffers=1 pattern=smpte-rp-219 ! $small_caps ! ref.sink_1 compositor name=ref background=black sink_0::zorder=0 sink_1::zorder=1 sink_1::xpos=$small_x sink_1::ypos=$small_y ! videoconvert ! video/x-raw,format=$fmt"
    ctl_pipe="videotestsrc num-buffers=1 pattern=smpte-rp-219 ! $small_caps ! ref.sink_0 compositor name=ref background=black sink_0::xpos=$small_x sink_0::ypos=$small_y ! video/x-raw,width=$WIDTH,height=$HEIGHT ! videoconvert ! video/x-raw,format=$fmt"
    if ! gstreamer_raw_reference_pipelines "$TIMEOUT" "$OUT_DIR" "$case_id" "$ref_pipe" "$ctl_pipe" "$((exp_w * exp_h * 3))" "$MAX_MAD"; then
      test_result_record FAIL "$case_id: $GSTREAMER_REFERENCE_REASON"
      continue
    fi
    dut="$OUT_DIR/$case_id.dut.bgr"
    dut_pipe="videotestsrc num-buffers=$FRAMES pattern=smpte-rp-219 ! $small_caps ! dut.sink_0 qtivcomposer name=dut background=$color sink_0::position=<$small_x,$small_y> sink_0::dimensions=<$small_w,$small_h> $engine_prop ! video/x-raw,format=$fmt,width=$WIDTH,height=$HEIGHT ! $to_bgr ! filesink location=$dut"
    log_info "$case_id: gst-launch-1.0 $dut_pipe"
    if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$case_id.dut.log" "$dut_pipe"; then
      tail -n 15 "$OUT_DIR/$case_id.dut.log" | sed "s/^/[$case_id] /"
      test_result_record FAIL "$case_id: qtivcomposer pipeline failed: $GSTREAMER_RUN_REASON, see $OUT_DIR/$case_id.dut.log"
      continue
    fi
    gstreamer_log_caps_expect "$OUT_DIR/$case_id.dut.log" dut src "$exp_w" "$exp_h" "$fmt"
    caps_ok=$?
    log_info "$case_id: qtivcomposer src caps: ${GSTREAMER_CAPS:-none reported}"
    if [ "$caps_ok" -ne 0 ]; then
      test_result_record FAIL "$case_id: qtivcomposer $GSTREAMER_CAPS_REASON, the output size set in the caps must be kept"
      continue
    fi
    # A whole-frame difference averages a wrong background colour with the
    # input area, so the corner pixels are checked on their own.
    gstreamer_raw_pixels_match "$dut" "$OUT_DIR/$case_id.ref.bgr" "$((exp_w * exp_h * 3))" "$exp_w" "$MAX_MAD" 0,0 "$((exp_w - 1)),$((exp_h - 1))"
    case $? in
      0) ;;
      2)
        test_result_record FAIL "$case_id: background $color not found at the output corners, $GSTREAMER_PIXEL_REASON, compare $dut with $OUT_DIR/$case_id.ref.bgr"
        continue
        ;;
      *)
        test_result_record FAIL "$case_id: $GSTREAMER_PIXEL_REASON"
        continue
        ;;
    esac
    gstreamer_raw_capture_matches "$dut" "$OUT_DIR/$case_id.ref.bgr" "$OUT_DIR/$case_id.control.bgr" "$((exp_w * exp_h * 3))" "$FRAMES" "$MAX_MAD"
    case $? in
      0) ;;
      2)
        test_result_record FAIL "$case_id: input or background area of the frame does not match the software reference, $GSTREAMER_MATCH_REASON, compare $dut with $OUT_DIR/$case_id.ref.bgr"
        continue
        ;;
      *)
        test_result_record FAIL "$case_id: $GSTREAMER_MATCH_REASON"
        continue
        ;;
    esac
    test_result_record PASS "$case_id: background $color around the input ($fmt ${WIDTH}x${HEIGHT}), $FRAMES frames, corner colour and content match the software reference"
    rm -f "$dut" "$OUT_DIR/$case_id.ref.bgr" "$OUT_DIR/$case_id.control.bgr"
  done
done

test_result_finish
