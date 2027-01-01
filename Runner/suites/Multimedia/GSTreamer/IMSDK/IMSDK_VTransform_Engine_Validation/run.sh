#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VTransform_Engine_Validation: switches the qtivtransform engine
# property through every converter engine this build offers (GLES, C2D,
# FastCV, OpenCV) and, for each one, checks that the element created that
# engine (from its debug log) and that rotation, scaling with format
# conversion and mirroring produce the size, frame count and content of a
# software reference, with a negative control for each operation.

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

TESTNAME="IMSDK_VTransform_Engine_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ENGINES=""
OPERATIONS="rotate scale-convert flip"
WIDTH=320
HEIGHT=256
FRAMES=10
PATTERN="smpte-rp-219"
MAX_MAD=8
TIMEOUT=60
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --engines "e1 e2"     Engines to test, default every engine the element offers except none
  --operations "o ..."  rotate, scale-convert, flip (default "$OPERATIONS")
  --width N --height N  Input frame size (default ${WIDTH}x${HEIGHT})
  --frames N            Frames per pipeline (default $FRAMES)
  --pattern NAME        videotestsrc pattern, must be static and asymmetric (default $PATTERN)
  --max-mad N           Largest mean absolute byte difference to the reference (default $MAX_MAD)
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
    --engines|--operations|--width|--height|--frames|--pattern|--max-mad|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --engines) ENGINES="$2" ;;
        --operations) OPERATIONS="$2" ;;
        --width) WIDTH="$2" ;;
        --height) HEIGHT="$2" ;;
        --frames) FRAMES="$2" ;;
        --pattern) PATTERN="$2" ;;
        --max-mad) MAX_MAD="$2" ;;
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
for operation in $OPERATIONS; do
  case "$operation" in
    rotate|scale-convert|flip) ;;
    *) test_result_finish FAIL "--operations accepts rotate, scale-convert and flip (got '$operation')" ;;
  esac
done
if [ -z "$OPERATIONS" ]; then
  test_result_finish FAIL "--operations must not be empty"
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
log_info "Engines: ${ENGINES:-all offered}, operations: $OPERATIONS, input ${WIDTH}x${HEIGHT}, frames=$FRAMES, pattern=$PATTERN"
log_info "Content threshold: mean absolute difference <= $MAX_MAD, timeout=${TIMEOUT}s"
log_info "Evidence: $OUT_DIR"

gstreamer_imsdk_element_ready qtivtransform "$INSTALL" "$OUT_DIR/qtivtransform.inspect.txt" "" "RGBA NV12" "RGBA NV12"
case $? in
  0) ;;
  1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
  4) test_result_finish SKIP "$GSTREAMER_READY_REASON" ;;
  *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
esac
gstreamer_need_elements "install gst-plugins-base and gst-plugins-good" videotestsrc videoflip videoscale videoconvert filesink
if ! command -v cmp >/dev/null 2>&1 && ! command -v od >/dev/null 2>&1; then
  test_result_finish SKIP "Frame comparison needs cmp or od (diffutils, coreutils or BusyBox), neither is installed"
fi
offered=""
for engine in $GSTREAMER_ELEMENT_ENGINES; do
  [ "$engine" = none ] || offered="$offered $engine"
done
offered=${offered# }
if [ -z "$offered" ]; then
  test_result_finish FAIL "qtivtransform offers no converter engine (engine values: ${GSTREAMER_ELEMENT_ENGINES:-none}), the plugin was built without GLES, C2D, FastCV or OpenCV"
fi
[ -n "$ENGINES" ] || ENGINES=$offered
log_info "Engines offered: $offered, testing: $ENGINES"
# The converter engine reports which backend it created at INFO level.
GST_DEBUG="${GST_DEBUG:+$GST_DEBUG,}video-converter-engine:4"
GST_DEBUG_NO_COLOR=1
export GST_DEBUG GST_DEBUG_NO_COLOR
to_bgr="videoconvert ! video/x-raw,format=BGR"

for engine in $ENGINES; do
  case " $offered " in
    *" $engine "*) ;;
    *)
      test_result_record SKIP "engine $engine: not built into this qtivtransform (offers: $offered)"
      continue
      ;;
  esac
  case "$engine" in
    gles) created="Created GLES Converter" ;;
    c2d) created="Created C2D converter" ;;
    fcv) created="Created FastCV Converter" ;;
    ocv) created="Created OpenCV Converter" ;;
    *) created="" ;;
  esac
  engine_prop="engine=$engine"
  for operation in $OPERATIONS; do
    case_id="${engine}_${operation}"
    case "$operation" in
      rotate)
        fmt=RGBA; props="rotate=90CW"; exp_f=RGBA; exp_w=$HEIGHT; exp_h=$WIDTH
        out_caps="video/x-raw,format=RGBA"
        ref_chain="videoflip method=clockwise"; ctl_chain="videoflip method=counterclockwise"
        ;;
      scale-convert)
        fmt=NV12; props=""; exp_f=RGBA; exp_w=$((WIDTH / 2)); exp_h=$((HEIGHT / 2))
        out_caps="video/x-raw,format=RGBA,width=$exp_w,height=$exp_h"
        ref_chain="videoconvert ! videoscale ! $out_caps"; ctl_chain="videoflip method=horizontal-flip ! videoconvert ! videoscale ! $out_caps"
        ;;
      flip)
        fmt=NV12; props="flip-vertical=true"; exp_f=NV12; exp_w=$WIDTH; exp_h=$HEIGHT
        out_caps="video/x-raw,format=NV12"
        ref_chain="videoflip method=vertical-flip"; ctl_chain="videoflip method=horizontal-flip"
        ;;
    esac
    frame_bytes=$((exp_w * exp_h * 3))
    log_info "--- $case_id: qtivtransform engine=$engine $props $fmt -> ${exp_w}x${exp_h} $exp_f, reference $ref_chain"
    ref="$OUT_DIR/$case_id.ref.bgr"
    alt="$OUT_DIR/$case_id.control.bgr"
    dut="$OUT_DIR/$case_id.dut.bgr"
    src1="videotestsrc num-buffers=1 pattern=$PATTERN ! video/x-raw,format=$fmt,width=$WIDTH,height=$HEIGHT"
    if ! gstreamer_raw_reference_pair "$TIMEOUT" "$OUT_DIR" "$case_id" "$src1" "$ref_chain" "$ctl_chain" "$frame_bytes" "$MAX_MAD"; then
      test_result_record FAIL "$case_id: $GSTREAMER_REFERENCE_REASON"
      continue
    fi

    pipe="videotestsrc num-buffers=$FRAMES pattern=$PATTERN ! video/x-raw,format=$fmt,width=$WIDTH,height=$HEIGHT,framerate=30/1 ! qtivtransform name=dut $props $engine_prop ! $out_caps ! $to_bgr ! filesink location=$dut"
    log_info "$case_id: gst-launch-1.0 $pipe"
    if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$case_id.dut.log" "$pipe"; then
      tail -n 15 "$OUT_DIR/$case_id.dut.log" | sed "s/^/[$case_id] /"
      engine_errors=$(gstreamer_converter_engine_errors "$OUT_DIR/$case_id.dut.log")
      if [ -n "$engine_errors" ]; then
        printf '%s\n' "$engine_errors" | sed "s/^/[$case_id] engine error: /"
        engine_errors="; converter engine: $(printf '%s\n' "$engine_errors" | head -n 1)"
      fi
      test_result_record FAIL "$case_id: qtivtransform engine=$engine $operation pipeline failed: $GSTREAMER_RUN_REASON$engine_errors, see $OUT_DIR/$case_id.dut.log"
      continue
    fi

    if [ -n "$created" ] && ! grep -q "$created" "$OUT_DIR/$case_id.dut.log"; then
      grep 'video-converter-engine' "$OUT_DIR/$case_id.dut.log" | head -n 5 | sed "s/^/[$case_id] /"
      test_result_record FAIL "$case_id: engine=$engine was requested but the log has no '$created' line, the element used another converter, see $OUT_DIR/$case_id.dut.log"
      continue
    fi
    log_info "$case_id: converter created: $(grep -m 1 -o 'Created [A-Za-z0-9]* [Cc]onverter' "$OUT_DIR/$case_id.dut.log")"

    gstreamer_log_caps_expect "$OUT_DIR/$case_id.dut.log" dut src "${exp_w}" "${exp_h}" "$exp_f"
    caps_ok=$?
    log_info "$case_id: qtivtransform src caps: ${GSTREAMER_CAPS:-none reported}"
    if [ "$caps_ok" -ne 0 ]; then
      test_result_record FAIL "$case_id: qtivtransform $GSTREAMER_CAPS_REASON for engine=$engine $operation"
      continue
    fi

    gstreamer_raw_capture_matches "$dut" "$ref" "$alt" "$frame_bytes" "$FRAMES" "$MAX_MAD"
    case $? in
      0) ;;
      2)
        test_result_record FAIL "$case_id: engine=$engine $operation produced wrong content, $GSTREAMER_MATCH_REASON against the software reference, compare $dut with $ref"
        continue
        ;;
      *)
        test_result_record FAIL "$case_id: $GSTREAMER_MATCH_REASON"
        continue
        ;;
    esac
    test_result_record PASS "$case_id: ${WIDTH}x${HEIGHT} $fmt -> ${exp_w}x${exp_h} $exp_f, $FRAMES frames, content matches the software reference"
    rm -f "$dut" "$ref" "$alt"
  done
done

test_result_finish
