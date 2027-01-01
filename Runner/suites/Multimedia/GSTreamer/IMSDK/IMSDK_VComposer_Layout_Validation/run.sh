#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VComposer_Layout_Validation: composes two to four inputs with
# different static patterns into a 2x2 grid with the qtivcomposer position
# and dimensions pad properties, each input scaled to half its size and the
# grid offset from the top-left corner. The output size is not set in the
# caps and must be extrapolated from the largest position plus dimensions,
# which differs from the input size. Every frame must match a software
# reference whose inputs are scaled with a bilinear filter, as the GPU
# samples them. The layout with the first two inputs swapped is the
# negative control.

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

TESTNAME="IMSDK_VComposer_Layout_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
INPUTS="4"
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
  --inputs N            Inputs to compose, 2 to 4 (default $INPUTS)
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
    --inputs|--formats|--width|--height|--frames|--max-mad|--engine|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --inputs) INPUTS="$2" ;;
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
is_decimal_in_range "$INPUTS" 2 4 || test_result_finish FAIL "--inputs takes 2 to 4 (got '$INPUTS')"

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "$OUT_DIR/.write_test"

log_info "=== $TESTNAME ==="
log_info "Inputs: $INPUTS of ${WIDTH}x${HEIGHT}, formats: $FORMATS, frames=$FRAMES, grid offset ${MARGIN}x${MARGIN}"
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
gstreamer_need_elements "install gst-plugins-base (compositor, videotestsrc, videoconvert, videoscale)" videotestsrc compositor videoconvert filesink videoscale
if ! command -v cmp >/dev/null 2>&1 && ! command -v od >/dev/null 2>&1; then
  test_result_finish SKIP "Frame comparison needs cmp or od (diffutils, coreutils or BusyBox), neither is installed"
fi
engine_prop=""
[ -n "$ENGINE" ] && engine_prop="engine=$ENGINE"
to_bgr="videoconvert ! video/x-raw,format=BGR"
# Patterns with large features only: a scaled fine pattern such as a
# checkerboard depends on the scaling filter more than on the layout.
PATTERNS="smpte-rp-219 gradient smpte blue"
MARGIN=16
tile_w=$((WIDTH / 2))
tile_h=$((HEIGHT / 2))
# The output size is not set in the caps, qtivcomposer must extrapolate it
# from the largest position plus dimensions of its inputs. The margin keeps
# it different from the input size, so an output sized like an input fails.
exp_w=$((MARGIN + WIDTH))
exp_h=$((MARGIN + HEIGHT))
[ "$INPUTS" -le 2 ] && exp_h=$((MARGIN + tile_h))

for fmt in $FORMATS; do
  case_id="layout_${INPUTS}inputs_$fmt"
  log_info "--- $case_id: $INPUTS inputs scaled to ${tile_w}x${tile_h} cells of a 2x2 grid at ${MARGIN},${MARGIN}, expected output ${exp_w}x${exp_h}, control swaps inputs 0 and 1"
  ref_pipe=""
  ctl_pipe=""
  dut_pipe=""
  ref_props=""
  ctl_props=""
  dut_props=""
  i=0
  for pattern in $PATTERNS; do
    [ "$i" -lt "$INPUTS" ] || break
    x=$(( MARGIN + (i % 2) * tile_w ))
    y=$(( MARGIN + (i / 2) * tile_h ))
    ctl_x=$x
    [ "$i" -lt 2 ] && ctl_x=$(( MARGIN + ((i + 1) % 2) * tile_w ))
    caps="video/x-raw,format=$fmt,width=$WIDTH,height=$HEIGHT,framerate=30/1"
    # The reference scales each input with a bilinear filter before placing it.
    ref_in="videotestsrc num-buffers=1 pattern=$pattern ! $caps ! videoscale method=bilinear ! video/x-raw,width=$tile_w,height=$tile_h ! ref.sink_$i"
    ref_pipe="$ref_pipe $ref_in"
    ctl_pipe="$ctl_pipe $ref_in"
    dut_pipe="$dut_pipe videotestsrc num-buffers=$FRAMES pattern=$pattern ! $caps ! dut.sink_$i"
    ref_props="$ref_props sink_$i::xpos=$x sink_$i::ypos=$y"
    ctl_props="$ctl_props sink_$i::xpos=$ctl_x sink_$i::ypos=$y"
    dut_props="$dut_props sink_$i::position=<$x,$y> sink_$i::dimensions=<$tile_w,$tile_h>"
    i=$((i + 1))
  done
  ref_pipe="${ref_pipe# } compositor name=ref background=black$ref_props ! video/x-raw,width=$exp_w,height=$exp_h"
  ctl_pipe="${ctl_pipe# } compositor name=ref background=black$ctl_props ! video/x-raw,width=$exp_w,height=$exp_h"
  if ! gstreamer_raw_reference_pipelines "$TIMEOUT" "$OUT_DIR" "$case_id" "$ref_pipe" "$ctl_pipe" "$((exp_w * exp_h * 3))" "$MAX_MAD"; then
    test_result_record FAIL "$case_id: $GSTREAMER_REFERENCE_REASON"
    continue
  fi
  dut="$OUT_DIR/$case_id.dut.bgr"
  dut_pipe="${dut_pipe# } qtivcomposer name=dut$dut_props $engine_prop ! video/x-raw,format=$fmt ! $to_bgr ! filesink location=$dut"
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
    test_result_record FAIL "$case_id: qtivcomposer $GSTREAMER_CAPS_REASON, the output size must follow the layout of $INPUTS ${tile_w}x${tile_h} cells offset by ${MARGIN},${MARGIN}, not the ${WIDTH}x${HEIGHT} input size"
    continue
  fi
  gstreamer_raw_capture_matches "$dut" "$OUT_DIR/$case_id.ref.bgr" "$OUT_DIR/$case_id.control.bgr" "$((exp_w * exp_h * 3))" "$FRAMES" "$MAX_MAD"
  case $? in
    0) ;;
    2)
      test_result_record FAIL "$case_id: composed frame does not match the layout, $GSTREAMER_MATCH_REASON, compare $dut with $OUT_DIR/$case_id.ref.bgr"
      continue
      ;;
    *)
      test_result_record FAIL "$case_id: $GSTREAMER_MATCH_REASON"
      continue
      ;;
  esac
  test_result_record PASS "$case_id: $INPUTS inputs composed into ${exp_w}x${exp_h} $fmt, $FRAMES frames, content matches the software layout reference"
  rm -f "$dut" "$OUT_DIR/$case_id.ref.bgr" "$OUT_DIR/$case_id.control.bgr"
done

test_result_finish
