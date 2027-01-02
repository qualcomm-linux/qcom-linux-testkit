#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VTransform_Crop_Validation: crops a window out of a static test
# pattern with the qtivtransform crop property, either copied 1:1 to an
# output of the window size or scaled to a larger output (digital zoom), and
# checks the negotiated output size, the number of frames written and the
# frame content against a videocrop software reference. The same window
# shifted sideways is a negative control, so an element that ignores the
# crop origin or the crop size fails.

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

TESTNAME="IMSDK_VTransform_Crop_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CROPS="0,0,160,128 96,64,160,128 80,64,160,128:320x256"
FORMATS="RGBA NV12"
WIDTH=320
HEIGHT=256
FRAMES=10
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
  --crops "X,Y,W,H[:OWxOH] ..."  Crop windows, optionally scaled to OWxOH (default "$CROPS")
  --formats "f1 f2"     Raw formats in and out of qtivtransform (default "$FORMATS")
  --width N --height N  Input frame size (default ${WIDTH}x${HEIGHT})
  --frames N            Frames per pipeline (default $FRAMES)
  --pattern NAME        videotestsrc pattern, must be static and asymmetric (default $PATTERN)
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
    --crops|--formats|--width|--height|--frames|--pattern|--max-mad|--engine|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --crops) CROPS="$2" ;;
        --formats) FORMATS="$2" ;;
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

for value in "$WIDTH" "$HEIGHT" "$FRAMES" "$TIMEOUT"; do
  is_decimal_in_range "$value" 1 100000 ||
    test_result_finish FAIL "--width, --height, --frames and --timeout take positive integers (got '$value')"
done
if [ $((WIDTH % 8)) -ne 0 ] || [ $((HEIGHT % 8)) -ne 0 ]; then
  test_result_finish FAIL "--width and --height must be multiples of 8 so raw frames have no row padding (got ${WIDTH}x${HEIGHT})"
fi
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
numeric_compare "$MAX_MAD" ge 0 || test_result_finish FAIL "--max-mad takes a non-negative number (got '$MAX_MAD')"
for crop in $CROPS; do
  window=${crop%%:*}
  out_size=${window}
  [ "$crop" != "$window" ] && out_size=${crop#*:}
  # Split the window into X Y W H, without touching IFS
  nfields=$(field_count , "$window")
  set -- "$(field_get , "$window" 1)" "$(field_get , "$window" 2)" "$(field_get , "$window" 3)" "$(field_get , "$window" 4)"
  if [ "$nfields" -ne 4 ] || ! is_unsigned_number "$1" || ! is_unsigned_number "$2" ||
     ! is_decimal_in_range "$3" 8 8192 || ! is_decimal_in_range "$4" 8 8192 ||
     [ $(($1 % 2)) -ne 0 ] || [ $(($2 % 2)) -ne 0 ] || [ $(($3 % 8)) -ne 0 ] || [ $(($4 % 8)) -ne 0 ]; then
    test_result_finish FAIL "--crops takes X,Y,W,H with even X and Y and W, H multiples of 8 (got '$crop')"
  fi
  if [ $(($1 + $3)) -gt "$WIDTH" ] || [ $(($2 + $4)) -gt "$HEIGHT" ]; then
    test_result_finish FAIL "--crops window '$window' does not fit the ${WIDTH}x${HEIGHT} input"
  fi
  if [ "$1" = 0 ] && [ "$2" = 0 ] && [ "$3" = "$WIDTH" ] && [ "$4" = "$HEIGHT" ] &&
     { [ "$out_size" = "$window" ] || [ "$out_size" = "${WIDTH}x${HEIGHT}" ]; }; then
    test_result_finish FAIL "--crops window '$crop' is the whole frame, qtivtransform would pass the frames through without cropping"
  fi
  if [ "$out_size" != "$window" ]; then
    case "$out_size" in
      *x*) ;;
      *) test_result_finish FAIL "--crops output size must be WxH (got '$out_size')" ;;
    esac
    if ! is_decimal_in_range "${out_size%x*}" 8 8192 || ! is_decimal_in_range "${out_size#*x}" 8 8192 ||
       [ $((${out_size%x*} % 8)) -ne 0 ] || [ $((${out_size#*x} % 8)) -ne 0 ]; then
      test_result_finish FAIL "--crops output size takes multiples of 8 (got '$out_size')"
    fi
  fi
done
if [ -z "$CROPS" ] || [ -z "$FORMATS" ]; then
  test_result_finish FAIL "--crops and --formats must not be empty"
fi

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "$OUT_DIR/.write_test"

log_info "=== $TESTNAME ==="
log_info "Crops: $CROPS, formats: $FORMATS, input ${WIDTH}x${HEIGHT}, frames=$FRAMES, pattern=$PATTERN"
log_info "Content threshold: mean absolute difference <= $MAX_MAD, engine=${ENGINE:-element default}, timeout=${TIMEOUT}s"
log_info "Evidence: $OUT_DIR"

gstreamer_imsdk_element_ready qtivtransform "$INSTALL" "$OUT_DIR/qtivtransform.inspect.txt" "$ENGINE" "$FORMATS" "$FORMATS"
case $? in
  0) ;;
  1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
  4) test_result_finish SKIP "$GSTREAMER_READY_REASON" ;;
  5) test_result_finish FAIL "--formats: $GSTREAMER_READY_REASON" ;;
  *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
esac
gstreamer_need_elements "install gst-plugins-base and gst-plugins-good" videotestsrc videocrop videoscale videoconvert filesink
if ! command -v cmp >/dev/null 2>&1 && ! command -v od >/dev/null 2>&1; then
  test_result_finish SKIP "Frame comparison needs cmp or od (diffutils, coreutils or BusyBox), neither is installed"
fi
engine_prop=""
[ -n "$ENGINE" ] && engine_prop="engine=$ENGINE"
to_bgr="videoconvert ! video/x-raw,format=BGR"

for fmt in $FORMATS; do
  for crop in $CROPS; do
    window=${crop%%:*}
    crop_x=$(printf '%s\n' "$window" | cut -d, -f1)
    crop_y=$(printf '%s\n' "$window" | cut -d, -f2)
    crop_w=$(printf '%s\n' "$window" | cut -d, -f3)
    crop_h=$(printf '%s\n' "$window" | cut -d, -f4)
    exp_w=$crop_w
    exp_h=$crop_h
    if [ "$crop" != "$window" ]; then
      exp_w=${crop#*:}
      exp_h=${exp_w#*x}
      exp_w=${exp_w%x*}
    fi
    case_id="crop_${crop_x}_${crop_y}_${crop_w}x${crop_h}_to_${exp_w}x${exp_h}_${fmt}"
    # The control window is shifted by 32 pixels, left when it would leave the frame.
    shift_x=$((crop_x + 32))
    [ $((shift_x + crop_w)) -gt "$WIDTH" ] && shift_x=$((crop_x - 32))
    if [ "$shift_x" -lt 0 ]; then
      test_result_record FAIL "$case_id: crop window $window is too wide for a shifted control window, use a window at most $((WIDTH - 32)) pixels wide"
      continue
    fi
    frame_bytes=$((exp_w * exp_h * 3))
    out_caps="video/x-raw,format=$fmt,width=$exp_w,height=$exp_h"
    ref_crop="videocrop left=$crop_x top=$crop_y right=$((WIDTH - crop_x - crop_w)) bottom=$((HEIGHT - crop_y - crop_h))"
    ctl_crop="videocrop left=$shift_x top=$crop_y right=$((WIDTH - shift_x - crop_w)) bottom=$((HEIGHT - crop_y - crop_h))"
    log_info "--- $case_id: qtivtransform crop=<$window> -> ${exp_w}x${exp_h}, reference $ref_crop, control window x=$shift_x"
    ref="$OUT_DIR/$case_id.ref.bgr"
    alt="$OUT_DIR/$case_id.control.bgr"
    dut="$OUT_DIR/$case_id.dut.bgr"
    src1="videotestsrc num-buffers=1 pattern=$PATTERN ! video/x-raw,format=$fmt,width=$WIDTH,height=$HEIGHT"
    if ! gstreamer_raw_reference_pair "$TIMEOUT" "$OUT_DIR" "$case_id" "$src1" "$ref_crop ! videoscale ! $out_caps" "$ctl_crop ! videoscale ! $out_caps" "$frame_bytes" "$MAX_MAD"; then
      test_result_record FAIL "$case_id: $GSTREAMER_REFERENCE_REASON"
      continue
    fi

    pipe="videotestsrc num-buffers=$FRAMES pattern=$PATTERN ! video/x-raw,format=$fmt,width=$WIDTH,height=$HEIGHT,framerate=30/1 ! qtivtransform name=dut crop=<$window> $engine_prop ! $out_caps ! $to_bgr ! filesink location=$dut"
    log_info "$case_id: gst-launch-1.0 $pipe"
    if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$case_id.dut.log" "$pipe"; then
      tail -n 15 "$OUT_DIR/$case_id.dut.log" | sed "s/^/[$case_id] /"
      test_result_record FAIL "$case_id: qtivtransform crop=<$window> pipeline failed: $GSTREAMER_RUN_REASON, see $OUT_DIR/$case_id.dut.log"
      continue
    fi

    gstreamer_log_caps_expect "$OUT_DIR/$case_id.dut.log" dut src "${exp_w}" "${exp_h}" "$fmt"
    caps_ok=$?
    log_info "$case_id: qtivtransform src caps: ${GSTREAMER_CAPS:-none reported}"
    if [ "$caps_ok" -ne 0 ]; then
      test_result_record FAIL "$case_id: qtivtransform $GSTREAMER_CAPS_REASON for crop=<$window>"
      continue
    fi

    gstreamer_raw_capture_matches "$dut" "$ref" "$alt" "$frame_bytes" "$FRAMES" "$MAX_MAD"
    case $? in
      0) ;;
      2)
        test_result_record FAIL "$case_id: crop=<$window> produced wrong content, $GSTREAMER_MATCH_REASON against videocrop, compare $dut with $ref"
        continue
        ;;
      *)
        test_result_record FAIL "$case_id: $GSTREAMER_MATCH_REASON"
        continue
        ;;
    esac
    test_result_record PASS "$case_id: ${WIDTH}x${HEIGHT} $fmt -> ${exp_w}x${exp_h} $fmt, $FRAMES frames, content matches videocrop"
    rm -f "$dut" "$ref" "$alt"
  done
done

test_result_finish
