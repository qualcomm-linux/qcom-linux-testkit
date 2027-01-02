#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VTransform_Scale_Validation: scales a static test pattern with
# qtivtransform to smaller, larger and differently shaped output sizes set by
# the downstream caps, and checks the negotiated output size, the number of
# frames written and the frame content against a videoscale software
# reference. The mirrored scaled frame is a negative control, so an element
# that ignores the source geometry or outputs stale content fails.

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

TESTNAME="IMSDK_VTransform_Scale_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
SIZES="160x128 640x512 480x192"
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
  --sizes "WxH WxH"     Output sizes, multiples of 8 (default "$SIZES")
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
    --sizes|--formats|--width|--height|--frames|--pattern|--max-mad|--engine|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --sizes) SIZES="$2" ;;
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
for size in $SIZES; do
  size_w=${size%x*}
  size_h=${size#*x}
  if ! is_decimal_in_range "$size_w" 8 8192 || ! is_decimal_in_range "$size_h" 8 8192 ||
     [ $((size_w % 8)) -ne 0 ] || [ $((size_h % 8)) -ne 0 ]; then
    test_result_finish FAIL "--sizes takes WxH values with multiples of 8 from 8 to 8192 (got '$size')"
  fi
  if [ "$size_w" = "$WIDTH" ] && [ "$size_h" = "$HEIGHT" ]; then
    test_result_finish FAIL "--sizes entry '$size' equals the input size, qtivtransform would pass the frames through without scaling them"
  fi
done
if [ -z "$SIZES" ] || [ -z "$FORMATS" ]; then
  test_result_finish FAIL "--sizes and --formats must not be empty"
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
log_info "Output sizes: $SIZES, formats: $FORMATS, input ${WIDTH}x${HEIGHT}, frames=$FRAMES, pattern=$PATTERN"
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
gstreamer_need_elements "install gst-plugins-base and gst-plugins-good" videotestsrc videoscale videoflip videoconvert filesink
if ! command -v cmp >/dev/null 2>&1 && ! command -v od >/dev/null 2>&1; then
  test_result_finish SKIP "Frame comparison needs cmp or od (diffutils, coreutils or BusyBox), neither is installed"
fi
engine_prop=""
[ -n "$ENGINE" ] && engine_prop="engine=$ENGINE"
to_bgr="videoconvert ! video/x-raw,format=BGR"

for fmt in $FORMATS; do
  for size in $SIZES; do
    case_id="scale_${size}_${fmt}"
    exp_w=${size%x*}
    exp_h=${size#*x}
    frame_bytes=$((exp_w * exp_h * 3))
    out_caps="video/x-raw,format=$fmt,width=$exp_w,height=$exp_h"
    log_info "--- $case_id: qtivtransform ${WIDTH}x${HEIGHT} -> ${exp_w}x${exp_h}, reference videoscale, control mirrored videoscale"
    ref="$OUT_DIR/$case_id.ref.bgr"
    alt="$OUT_DIR/$case_id.control.bgr"
    dut="$OUT_DIR/$case_id.dut.bgr"
    src1="videotestsrc num-buffers=1 pattern=$PATTERN ! video/x-raw,format=$fmt,width=$WIDTH,height=$HEIGHT"
    if ! gstreamer_raw_reference_pair "$TIMEOUT" "$OUT_DIR" "$case_id" "$src1" "videoscale ! $out_caps" "videoflip method=horizontal-flip ! videoscale ! $out_caps" "$frame_bytes" "$MAX_MAD"; then
      test_result_record FAIL "$case_id: $GSTREAMER_REFERENCE_REASON"
      continue
    fi

    pipe="videotestsrc num-buffers=$FRAMES pattern=$PATTERN ! video/x-raw,format=$fmt,width=$WIDTH,height=$HEIGHT,framerate=30/1 ! qtivtransform name=dut  $engine_prop ! $out_caps ! $to_bgr ! filesink location=$dut"
    log_info "$case_id: gst-launch-1.0 $pipe"
    if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$case_id.dut.log" "$pipe"; then
      tail -n 15 "$OUT_DIR/$case_id.dut.log" | sed "s/^/[$case_id] /"
      test_result_record FAIL "$case_id: qtivtransform scaling to ${exp_w}x${exp_h} pipeline failed: $GSTREAMER_RUN_REASON, see $OUT_DIR/$case_id.dut.log"
      continue
    fi

    gstreamer_log_caps_expect "$OUT_DIR/$case_id.dut.log" dut src "${exp_w}" "${exp_h}" "$fmt"
    caps_ok=$?
    log_info "$case_id: qtivtransform src caps: ${GSTREAMER_CAPS:-none reported}"
    if [ "$caps_ok" -ne 0 ]; then
      test_result_record FAIL "$case_id: qtivtransform $GSTREAMER_CAPS_REASON for scaling to ${exp_w}x${exp_h}"
      continue
    fi

    gstreamer_raw_capture_matches "$dut" "$ref" "$alt" "$frame_bytes" "$FRAMES" "$MAX_MAD"
    case $? in
      0) ;;
      2)
        test_result_record FAIL "$case_id: scaling to ${exp_w}x${exp_h} produced wrong content, $GSTREAMER_MATCH_REASON against videoscale, compare $dut with $ref"
        continue
        ;;
      *)
        test_result_record FAIL "$case_id: $GSTREAMER_MATCH_REASON"
        continue
        ;;
    esac
    test_result_record PASS "$case_id: ${WIDTH}x${HEIGHT} $fmt -> ${exp_w}x${exp_h} $fmt, $FRAMES frames, content matches videoscale"
    rm -f "$dut" "$ref" "$alt"
  done
done

test_result_finish
