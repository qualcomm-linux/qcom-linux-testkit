#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_MLVConverter_Disposition_Validation: converts a 2:1 landscape and
# a 1:2 portrait input into a square UINT8 tensor with each value of the
# qtimlvconverter image-disposition property and checks where the image
# lands. The input is a square colour with white bars on both sides, so
# every tensor area is known: top-left keeps the aspect ratio in the
# top-left corner, centre keeps it in the middle, the rest of the tensor
# must be zero, and centre-crop fills the whole tensor with the colour
# because it crops the bars away. A stretched image shows the bars across
# the whole tensor and fails every case.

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

TESTNAME="IMSDK_MLVConverter_Disposition_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
DISPOSITIONS="top-left centre centre-crop"
ORIENTATIONS="landscape portrait"
FORMATS="RGBA NV12"
COLOR="0x2080C0"
SIZE=160
TENSOR_SIZE=224
FRAMES=4
TOLERANCE=6
BORDER=2
ENGINE=""
TIMEOUT=60
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --dispositions "d1 d2"  image-disposition values (default "$DISPOSITIONS")
  --orientations "o1 o2"  landscape (2:1 input) and portrait (1:2 input) (default "$ORIENTATIONS")
  --formats "f1 f2"       Raw input formats (default "$FORMATS")
  --color 0xRRGGBB        Colour of the square, far from white and black (default $COLOR)
  --size N                Side of the coloured square, a multiple of 4 (default $SIZE)
  --tensor-size N         Side of the square tensor image, a multiple of 4 from 32 (default $TENSOR_SIZE)
  --frames N              Frames, and so tensors, per pipeline (default $FRAMES)
  --tolerance N           Largest difference of a tensor value to the expected one (default $TOLERANCE)
  --border N              Pixels left unchecked at each inner area edge, scaling blends there; not used for centre-crop (default $BORDER)
  --engine NAME           qtimlvconverter engine property, empty keeps the element default
  --timeout SEC           Bound for each pipeline (default $TIMEOUT)
  --require 0|1           1 = FAIL instead of SKIP when qtimlvconverter is not installed
  --install 0|1           0 = never install IMSDK packages on Debian/Ubuntu (default 1)
  --out-dir DIR           Evidence directory without spaces (default ./logs_$TESTNAME)
USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --dispositions|--orientations|--formats|--color|--size|--tensor-size|--frames|--tolerance|--border|--engine|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --dispositions) DISPOSITIONS="$2" ;;
        --orientations) ORIENTATIONS="$2" ;;
        --formats) FORMATS="$2" ;;
        --color) COLOR="$2" ;;
        --size) SIZE="$2" ;;
        --tensor-size) TENSOR_SIZE="$2" ;;
        --frames) FRAMES="$2" ;;
        --tolerance) TOLERANCE="$2" ;;
        --border) BORDER="$2" ;;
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

for value in "$SIZE" "$TENSOR_SIZE" "$FRAMES" "$TIMEOUT"; do
  is_decimal_in_range "$value" 1 100000 ||
    test_result_finish FAIL "--size, --tensor-size, --frames and --timeout take positive integers (got '$value')"
done
if [ $((SIZE % 4)) -ne 0 ] || [ $((TENSOR_SIZE % 4)) -ne 0 ] || [ "$TENSOR_SIZE" -lt 32 ]; then
  test_result_finish FAIL "--size and --tensor-size must be multiples of 4 and the tensor at least 32, so the bars and the image land on whole pixels (got $SIZE and $TENSOR_SIZE)"
fi
if ! is_unsigned_number "$BORDER" || [ "$BORDER" -ge $((TENSOR_SIZE / 8)) ]; then
  test_result_finish FAIL "--border takes 0 to $((TENSOR_SIZE / 8 - 1)) pixels for a $TENSOR_SIZE tensor (got '$BORDER')"
fi
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
numeric_compare "$TOLERANCE" ge 0 || test_result_finish FAIL "--tolerance takes a non-negative number (got '$TOLERANCE')"
for value in "$DISPOSITIONS" "$ORIENTATIONS" "$FORMATS"; do
  [ -n "$value" ] || test_result_finish FAIL "--dispositions, --orientations and --formats must not be empty"
done
for orientation in $ORIENTATIONS; do
  case "$orientation" in
    landscape|portrait) ;;
    *) test_result_finish FAIL "--orientations takes landscape and portrait (got '$orientation')" ;;
  esac
done
for disposition in $DISPOSITIONS; do
  case "$disposition" in
    top-left|centre|centre-crop) ;;
    *) test_result_finish FAIL "--dispositions takes top-left, centre and centre-crop, stretch is deprecated (got '$disposition')" ;;
  esac
done
case "$COLOR" in
  0x[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]) ;;
  *) test_result_finish FAIL "--color takes 0xRRGGBB (got '$COLOR')" ;;
esac
# The colour must differ from the white bars and the zero padding in
# every channel, otherwise a misplaced area could still match.
color_gap=$(printf '%d %d %d\n' "0x$(printf '%s' "$COLOR" | cut -c3-4)" "0x$(printf '%s' "$COLOR" | cut -c5-6)" "0x$(printf '%s' "$COLOR" | cut -c7-8)" |
  awk '{ m = 255; for (i = 1; i <= 3; i++) { if ($i < m) m = $i; if (255 - $i < m) m = 255 - $i } print m }')
if ! numeric_compare "$color_gap" gt "$(awk -v t="$TOLERANCE" 'BEGIN { print 2 * t }')"; then
  test_result_finish FAIL "--color $COLOR: every channel must differ from 0 and 255 by more than twice --tolerance $TOLERANCE (smallest difference $color_gap)"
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
log_info "Dispositions: $DISPOSITIONS, orientations: $ORIENTATIONS, input formats: $FORMATS"
log_info "Input: a ${SIZE}x$SIZE square of $COLOR with white bars of $((SIZE / 2)) pixels on two sides, tensor UINT8 <<1,$TENSOR_SIZE,$TENSOR_SIZE,3>>, $FRAMES frames"
log_info "Value tolerance: $TOLERANCE, unchecked band at inner edges: $BORDER pixels, engine=${ENGINE:-element default}, timeout=${TIMEOUT}s"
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
offered=" $(gstreamer_inspect_enum_nicks "$OUT_DIR/qtimlvconverter.inspect.txt" image-disposition | tr '\n' ' ') "
log_info "qtimlvconverter image-disposition values:$offered"
gstreamer_need_elements "install gst-plugins-base (videotestsrc, videoconvert) and gst-plugins-good (videobox)" videotestsrc videoconvert videobox filesink
command -v od >/dev/null 2>&1 ||
  test_result_finish SKIP "Reading tensor values needs od (coreutils or BusyBox), it is not installed"
engine_prop=""
[ -n "$ENGINE" ] && engine_prop="engine=$ENGINE"
rgb=$(printf '%s' "$COLOR" | cut -c3-8)
t=$TENSOR_SIZE
half=$((t / 2))
quarter=$((t / 4))
bar=$((SIZE / 2))

for orientation in $ORIENTATIONS; do
  if [ "$orientation" = landscape ]; then
    in_w=$((SIZE * 2)); in_h=$SIZE
    box="videobox left=-$bar right=-$bar fill=white"
    bar_x=1; bar_y=$((SIZE / 2))
  else
    in_w=$SIZE; in_h=$((SIZE * 2))
    box="videobox top=-$bar bottom=-$bar fill=white"
    bar_x=$((SIZE / 2)); bar_y=1
  fi
  for fmt in $FORMATS; do
    source="videotestsrc num-buffers=NUM pattern=solid-color foreground-color=0xFF$rgb ! video/x-raw,format=RGBA,width=$SIZE,height=$SIZE,framerate=30/1 ! $box ! video/x-raw,width=$in_w,height=$in_h ! videoconvert ! video/x-raw,format=$fmt,width=$in_w,height=$in_h"
    # The software conversion of the same input gives the expected colour
    # and bar values, which for YUV input include the colour conversion.
    ref_id="reference_${orientation}_$fmt"
    ref_file="$OUT_DIR/$ref_id.bgr"
    ref_pipe="$(printf '%s' "$source" | sed 's/num-buffers=NUM/num-buffers=1/') ! videoconvert ! video/x-raw,format=BGR ! filesink location=$ref_file"
    if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$ref_id.log" "$ref_pipe"; then
      test_result_record FAIL "$ref_id: software reference pipeline failed: $GSTREAMER_RUN_REASON, see $OUT_DIR/$ref_id.log"
      continue
    fi
    if ! color_bgr=$(gstreamer_raw_pixel_bgr "$ref_file" 0 $((in_w * in_h * 3)) "$in_w" $((in_w / 2)) $((in_h / 2))) ||
       ! bar_bgr=$(gstreamer_raw_pixel_bgr "$ref_file" 0 $((in_w * in_h * 3)) "$in_w" "$bar_x" "$bar_y"); then
      test_result_record FAIL "$ref_id: the colour and bar pixels of the software reference $ref_file could not be read"
      continue
    fi
    color=$(printf '%s\n' "$color_bgr" | awk '{ print $3 "/" $2 "/" $1 }')
    white=$(printf '%s\n' "$bar_bgr" | awk '{ print $3 "/" $2 "/" $1 }')
    log_info "$orientation $fmt input ${in_w}x$in_h: reference colour R/G/B $color, bars $white"
    for disposition in $DISPOSITIONS; do
      case_id="${disposition}_${orientation}_$fmt"
      case "$offered" in
        *" $disposition "*) ;;
        *)
          test_result_record SKIP "$case_id: this qtimlvconverter build has no image-disposition '$disposition' (offers:$offered)"
          continue
          ;;
      esac
      # Areas in tensor pixels: x,y,w,h=R/G/B, later areas win. The image
      # keeps its 2:1 or 1:2 aspect ratio, so it covers half of the tensor
      # and its colour square a quarter in the middle of it.
      off=0
      [ "$disposition" = centre ] && off=$quarter
      border=$BORDER
      case "$disposition:$orientation" in
        # The GLES engine samples the whole input frame bilinearly (qimsdk
        # ib2c-gl-engine.cc maps the crop to texture coordinates on a LINEAR
        # texture), so the outermost tensor column or row on the cropped axis
        # blends the bar pixel next to the crop. Everything inside it is
        # checked strictly: a crop shifted by one source pixel puts the bar
        # into the next column or row.
        centre-crop:landscape)
          default=-
          border=0
          set -- "1,0,$((t - 2)),$t=$color"
          what="the colour over columns 1 to $((t - 2)), the bars cropped away" ;;
        centre-crop:portrait)
          default=-
          border=0
          set -- "0,1,$t,$((t - 2))=$color"
          what="the colour over rows 1 to $((t - 2)), the bars cropped away" ;;
        *:landscape)
          default=0/0/0
          set -- "0,$off,$t,$half=$white" "$quarter,$off,$half,$half=$color"
          what="the image in rows $off to $((off + half - 1)), zero elsewhere" ;;
        *)
          default=0/0/0
          set -- "$off,0,$half,$t=$white" "$off,$quarter,$half,$half=$color"
          what="the image in columns $off to $((off + half - 1)), zero elsewhere" ;;
      esac
      dut="$OUT_DIR/$case_id.tensors"
      rm -f "${dut:?}"
      log_info "--- $case_id: expected $what, areas: default $default $*, unchecked band $border"
      dut_pipe="$(printf '%s' "$source" | sed "s/num-buffers=NUM/num-buffers=$FRAMES/") ! qtimlvconverter name=dut image-disposition=$disposition $engine_prop ! neural-network/tensors,type=UINT8,dimensions=<<1,$t,$t,3>> ! filesink location=$dut"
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
      gstreamer_tensor_regions_check "$dut" u8 nhwc "$t" "$t" 3 1 all "$TOLERANCE" "$border" "$default" "$@"
      tensor_rc=$?
      if [ "$tensor_rc" -eq 0 ] && [ "$GSTREAMER_TENSOR_FRAMES" -ne "$FRAMES" ]; then
        test_result_record FAIL "$case_id: $GSTREAMER_TENSOR_FRAMES tensors written for $FRAMES input frames, see $OUT_DIR/$case_id.dut.log"
        continue
      fi
      case $tensor_rc in
        0) ;;
        2)
          test_result_record FAIL "$case_id: image-disposition=$disposition did not place $what: $GSTREAMER_TENSOR_REASON, see $dut"
          continue
          ;;
        *)
          test_result_record FAIL "$case_id: $GSTREAMER_TENSOR_REASON"
          continue
          ;;
      esac
      test_result_record PASS "$case_id: $FRAMES tensors with $what ($GSTREAMER_TENSOR_REASON)"
      rm -f "${dut:?}"
    done
    rm -f "${ref_file:?}"
  done
done

test_result_finish
