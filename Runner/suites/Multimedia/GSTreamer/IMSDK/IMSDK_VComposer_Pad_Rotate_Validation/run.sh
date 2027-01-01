#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VComposer_Pad_Rotate_Validation: turns a landscape smpte-rp-219
# input with each value of the rotate pad property of qtivcomposer and
# places it in the top-right corner of a grey base. For 90CW and 90CCW the
# destination rectangle has the turned (portrait) size, so the rotated image
# is not distorted. Every frame must match a software compositor reference
# whose input is rotated by videoflip. The opposite rotation (no rotation
# for 180) is the negative control, and a rotation of the whole output
# instead of the pad moves the input out of its corner.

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
TESTNAME="IMSDK_VComposer_Pad_Rotate_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ROTATIONS="90CW 90CCW 180"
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
  --rotations "r1 r2"   rotate pad property values: 90CW, 90CCW, 180 (default "$ROTATIONS")
  --formats "f1 f2"     Raw formats in and out of qtivcomposer (default "$FORMATS")
  --width N --height N  Output and grey base size, multiples of 32 (default ${WIDTH}x${HEIGHT}),
                        width >= height, the input is height x 3/4 height, in the top-right corner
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
    --rotations|--formats|--width|--height|--frames|--max-mad|--engine|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --rotations) ROTATIONS="$2" ;;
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
if [ $((WIDTH % 32)) -ne 0 ] || [ $((HEIGHT % 32)) -ne 0 ]; then
  test_result_finish FAIL "--width and --height must be multiples of 32 so every derived input, window and destination size stays even (got ${WIDTH}x${HEIGHT})"
fi
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
numeric_compare "$MAX_MAD" ge 0 || test_result_finish FAIL "--max-mad takes a non-negative number (got '$MAX_MAD')"
[ -n "$FORMATS" ] || test_result_finish FAIL "--formats must not be empty"
[ -n "$ROTATIONS" ] || test_result_finish FAIL "--rotations must not be empty"
for value in $ROTATIONS; do
  case "$value" in
    90CW|90CCW|180) ;;
    *) test_result_finish FAIL "--rotations accepts 90CW, 90CCW and 180 (got '$value')" ;;
  esac
done
# The rotated input is landscape, HEIGHT x 3/4 HEIGHT, so that turned by 90
# degrees it still fits the output, right-aligned at the top.
if [ "$WIDTH" -lt "$HEIGHT" ]; then
  test_result_finish FAIL "--width must be at least --height so the input fits the output after a 90 degree turn (got ${WIDTH}x${HEIGHT})"
fi
in_w=$HEIGHT
in_h=$((HEIGHT * 3 / 4))

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "${OUT_DIR:?}/.write_test"

log_info "=== $TESTNAME ==="
log_info "Rotations: $ROTATIONS, formats: $FORMATS, frames=$FRAMES, output and grey base ${WIDTH}x${HEIGHT}, transformed input ${in_w}x$in_h, turned into the top-right corner smpte-rp-219"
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
for prop in position dimensions; do
  gstreamer_inspect_has_property "$OUT_DIR/qtivcomposer.inspect.txt" "$prop" 'sink_%u' ||
    test_result_finish SKIP "This qtivcomposer build lists no '$prop' property under the sink_%u Pad Properties of gst-inspect-1.0, see $OUT_DIR/qtivcomposer.inspect.txt"
done
offered=" $(gstreamer_inspect_enum_nicks "$OUT_DIR/qtivcomposer.inspect.txt" rotate 'sink_%u' | tr '\n' ' ') "
log_info "qtivcomposer sink pad rotate values:$offered"
for value in $ROTATIONS; do
  case "$offered" in
    *" $value "*) ;;
    *) test_result_finish SKIP "This qtivcomposer build offers no sink pad rotate value '$value' (offers:$offered), see $OUT_DIR/qtivcomposer.inspect.txt" ;;
  esac
done
gstreamer_need_elements "install gst-plugins-base (compositor, videotestsrc, videoconvert) and gst-plugins-good (videoflip)" videotestsrc compositor videoconvert videoflip filesink
if ! command -v cmp >/dev/null 2>&1 && ! command -v od >/dev/null 2>&1; then
  test_result_finish SKIP "Frame comparison needs cmp or od (diffutils, coreutils or BusyBox), neither is installed"
fi
engine_prop=""
[ -n "$ENGINE" ] && engine_prop="engine=$ENGINE"
to_bgr="videoconvert ! video/x-raw,format=BGR"
frame_bytes=$((WIDTH * HEIGHT * 3))

for fmt in $FORMATS; do
  base_caps="video/x-raw,format=$fmt,width=$WIDTH,height=$HEIGHT,framerate=30/1"
  for value in $ROTATIONS; do
    case_id="rotate_${value}_$fmt"
    case "$value" in
      90CW)
        ref_chain="videoflip method=clockwise"
        ctl_chain="videoflip method=counterclockwise"
        dst_w=$in_h; dst_h=$in_w ;;
      90CCW)
        ref_chain="videoflip method=counterclockwise"
        ctl_chain="videoflip method=clockwise"
        dst_w=$in_h; dst_h=$in_w ;;
      *)
        ref_chain="videoflip method=rotate-180"
        ctl_chain="videoflip method=none"
        dst_w=$in_w; dst_h=$in_h ;;
    esac
    dst_x=$((WIDTH - dst_w))
    dst_y=0
    pad_props="sink_1::position=<$dst_x,$dst_y> sink_1::dimensions=<$dst_w,$dst_h> sink_1::rotate=$value"
    in_caps="video/x-raw,format=$fmt,width=$in_w,height=$in_h,framerate=30/1"
    log_info "--- $case_id: qtivcomposer $pad_props, reference: $ref_chain at $dst_x,$dst_y, control: $ctl_chain"
    ref_inputs="videotestsrc num-buffers=1 pattern=solid-color foreground-color=0xFF404040 ! $base_caps ! ref.sink_0 videotestsrc num-buffers=1 pattern=smpte-rp-219 ! $in_caps"
    ref_mix="compositor name=ref background=black sink_0::zorder=0 sink_1::zorder=1 sink_1::xpos=$dst_x sink_1::ypos=$dst_y ! video/x-raw,width=$WIDTH,height=$HEIGHT"
    ref_pipe="$ref_inputs ! $ref_chain ! ref.sink_1 $ref_mix"
    ctl_pipe="$ref_inputs ! $ctl_chain ! ref.sink_1 $ref_mix"
    if ! gstreamer_raw_reference_pipelines "$TIMEOUT" "$OUT_DIR" "$case_id" "$ref_pipe" "$ctl_pipe" "$frame_bytes" "$MAX_MAD"; then
      test_result_record FAIL "$case_id: $GSTREAMER_REFERENCE_REASON"
      continue
    fi
    dut="$OUT_DIR/$case_id.dut.bgr"
    dut_pipe="videotestsrc num-buffers=$FRAMES pattern=solid-color foreground-color=0xFF404040 ! $base_caps ! dut.sink_0 videotestsrc num-buffers=$FRAMES pattern=smpte-rp-219 ! $in_caps ! dut.sink_1 qtivcomposer name=dut sink_0::zorder=0 sink_1::zorder=1 $pad_props $engine_prop ! video/x-raw,format=$fmt,width=$WIDTH,height=$HEIGHT ! $to_bgr ! filesink location=$dut"
    log_info "$case_id: gst-launch-1.0 $dut_pipe"
    if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$case_id.dut.log" "$dut_pipe"; then
      tail -n 15 "$OUT_DIR/$case_id.dut.log" | sed "s/^/[$case_id] /"
      test_result_record FAIL "$case_id: qtivcomposer pipeline failed: $GSTREAMER_RUN_REASON, see $OUT_DIR/$case_id.dut.log"
      continue
    fi
    gstreamer_log_caps_expect "$OUT_DIR/$case_id.dut.log" dut src "$WIDTH" "$HEIGHT" "$fmt"
    caps_ok=$?
    log_info "$case_id: qtivcomposer src caps: ${GSTREAMER_CAPS:-none reported}"
    if [ "$caps_ok" -ne 0 ]; then
      test_result_record FAIL "$case_id: qtivcomposer $GSTREAMER_CAPS_REASON, the output size is set in the caps"
      continue
    fi
    gstreamer_raw_capture_matches "$dut" "$OUT_DIR/$case_id.ref.bgr" "$OUT_DIR/$case_id.control.bgr" "$frame_bytes" "$FRAMES" "$MAX_MAD"
    case $? in
      0) ;;
      2)
        test_result_record FAIL "$case_id: the input is not rotated $value into ${dst_w}x$dst_h at $dst_x,$dst_y, $GSTREAMER_MATCH_REASON, compare $dut with $OUT_DIR/$case_id.ref.bgr"
        continue
        ;;
      *)
        test_result_record FAIL "$case_id: $GSTREAMER_MATCH_REASON"
        continue
        ;;
    esac
    test_result_record PASS "$case_id: input rotated $value into ${dst_w}x$dst_h ($fmt), $FRAMES frames match the software reference and not the control"
    rm -f "${dut:?}" "${OUT_DIR:?}/$case_id.ref.bgr" "${OUT_DIR:?}/$case_id.control.bgr"
  done
done

test_result_finish
