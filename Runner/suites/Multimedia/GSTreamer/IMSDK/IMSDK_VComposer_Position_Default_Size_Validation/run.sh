#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VComposer_Position_Default_Size_Validation: places a half-size
# input with only the qtivcomposer position pad property. The dimensions
# property is left at its default, which the element documents as the input
# size, so the input must appear unscaled at that position in an output
# whose size is set in the caps. Every frame must match a software
# compositor reference with the input at its own size. The input stretched
# over the whole output, which is what a converter without a destination
# rectangle draws, is the negative control.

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

TESTNAME="IMSDK_VComposer_Position_Default_Size_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
PLACEMENTS="center corner"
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
  --placements "p1 p2"  Input position: center and/or corner (bottom-right) (default "$PLACEMENTS")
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
    --placements|--formats|--width|--height|--frames|--max-mad|--engine|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --placements) PLACEMENTS="$2" ;;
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
for placement in $PLACEMENTS; do
  case "$placement" in
    center|corner) ;;
    *) test_result_finish FAIL "--placements accepts center and corner (got '$placement')" ;;
  esac
done
[ -n "$PLACEMENTS" ] || test_result_finish FAIL "--placements must not be empty"

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "$OUT_DIR/.write_test"

log_info "=== $TESTNAME ==="
log_info "Placements: $PLACEMENTS, formats: $FORMATS, frames=$FRAMES, output ${WIDTH}x${HEIGHT}, input $((WIDTH / 2))x$((HEIGHT / 2)) smpte-rp-219 without dimensions"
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
engine_prop=""
[ -n "$ENGINE" ] && engine_prop="engine=$ENGINE"
to_bgr="videoconvert ! video/x-raw,format=BGR"
small_w=$((WIDTH / 2))
small_h=$((HEIGHT / 2))
exp_w=$WIDTH
exp_h=$HEIGHT

for fmt in $FORMATS; do
  for placement in $PLACEMENTS; do
    case "$placement" in
      center) small_x=$((WIDTH / 4)); small_y=$((HEIGHT / 4)) ;;
      corner) small_x=$((WIDTH - small_w)); small_y=$((HEIGHT - small_h)) ;;
    esac
    case_id="position_${placement}_$fmt"
    log_info "--- $case_id: ${small_w}x${small_h} input at $small_x,$small_y with default dimensions, control stretches it over ${WIDTH}x${HEIGHT}"
    small_caps="video/x-raw,format=$fmt,width=$small_w,height=$small_h,framerate=30/1"
    out_caps="video/x-raw,width=$WIDTH,height=$HEIGHT"
    ref_pipe="videotestsrc num-buffers=1 pattern=smpte-rp-219 ! $small_caps ! ref.sink_0 compositor name=ref background=black sink_0::xpos=$small_x sink_0::ypos=$small_y ! $out_caps"
    ctl_pipe="videotestsrc num-buffers=1 pattern=smpte-rp-219 ! $small_caps ! ref.sink_0 compositor name=ref background=black sink_0::width=$WIDTH sink_0::height=$HEIGHT ! $out_caps"
    if ! gstreamer_raw_reference_pipelines "$TIMEOUT" "$OUT_DIR" "$case_id" "$ref_pipe" "$ctl_pipe" "$((exp_w * exp_h * 3))" "$MAX_MAD"; then
      test_result_record FAIL "$case_id: $GSTREAMER_REFERENCE_REASON"
      continue
    fi
    dut="$OUT_DIR/$case_id.dut.bgr"
    dut_pipe="videotestsrc num-buffers=$FRAMES pattern=smpte-rp-219 ! $small_caps ! dut.sink_0 qtivcomposer name=dut sink_0::position=<$small_x,$small_y> $engine_prop ! video/x-raw,format=$fmt,width=$WIDTH,height=$HEIGHT ! $to_bgr ! filesink location=$dut"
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
    gstreamer_raw_capture_matches "$dut" "$OUT_DIR/$case_id.ref.bgr" "$OUT_DIR/$case_id.control.bgr" "$((exp_w * exp_h * 3))" "$FRAMES" "$MAX_MAD"
    case $? in
      0) ;;
      2)
        test_result_record FAIL "$case_id: input at $small_x,$small_y with default dimensions not drawn at its own ${small_w}x${small_h} size (a frame close to the control means it was stretched over the output, the position was ignored), $GSTREAMER_MATCH_REASON, compare $dut with $OUT_DIR/$case_id.ref.bgr"
        continue
        ;;
      *)
        test_result_record FAIL "$case_id: $GSTREAMER_MATCH_REASON"
        continue
        ;;
    esac
    test_result_record PASS "$case_id: ${small_w}x${small_h} input drawn unscaled at $small_x,$small_y ($fmt), $FRAMES frames, content matches the software compositor"
    rm -f "$dut" "$OUT_DIR/$case_id.ref.bgr" "$OUT_DIR/$case_id.control.bgr"
  done
done

test_result_finish
