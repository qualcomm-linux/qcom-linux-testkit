#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VComposer_Alpha_Validation: blends a full-size input over another
# with the qtivcomposer alpha pad property. Every frame must match a
# software compositor reference blended with the same alpha. A clearly
# different alpha (0 for 0.5 and above, 1 below 0.5) is the negative
# control, so an ignored alpha fails for every value and an inverted alpha
# fails for values away from 0.5, such as the default 0.25.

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

TESTNAME="IMSDK_VComposer_Alpha_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ALPHAS="0.5 0.25"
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
  --alphas "a1 a2"      Alpha values of the top input, 0.05 to 0.95 (default "$ALPHAS")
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
    --alphas|--formats|--width|--height|--frames|--max-mad|--engine|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --alphas) ALPHAS="$2" ;;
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
for alpha in $ALPHAS; do
  if ! numeric_compare "$alpha" ge 0.05 || ! numeric_compare "$alpha" le 0.95; then
    test_result_finish FAIL "--alphas take values from 0.05 to 0.95, 0 and 1 cannot be told from a hidden or opaque input (got '$alpha')"
  fi
done
[ -n "$ALPHAS" ] || test_result_finish FAIL "--alphas must not be empty"

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "$OUT_DIR/.write_test"

log_info "=== $TESTNAME ==="
log_info "Alphas: $ALPHAS, formats: $FORMATS, frames=$FRAMES, bottom smpte-rp-219, top $top_pattern, ${WIDTH}x${HEIGHT}"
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
# The top input is the black and white spokes pattern. Its edges are in
# luma only, so a GPU path that blends in RGB and subsamples the chroma
# again matches the YUV reference. Red and green checkers differed by 9 between
# two correct software paths (limit 8), so a correct NV12 composition FAILed.
top_pattern=spokes
row_y=$((HEIGHT / 4))
row_x=0
[ "$WIDTH" -gt 20 ] && row_x=$((WIDTH / 2 - 10))
exp_w=$WIDTH
exp_h=$HEIGHT

for fmt in $FORMATS; do
  for alpha in $ALPHAS; do
    case_id="alpha_${alpha}_$fmt"
    ctl_alpha=1.0
    numeric_compare "$alpha" ge 0.5 && ctl_alpha=0.0
    log_info "--- $case_id: top input alpha=$alpha, control alpha=$ctl_alpha"
    caps="video/x-raw,format=$fmt,width=$WIDTH,height=$HEIGHT,framerate=30/1"
    inputs1="videotestsrc num-buffers=1 pattern=smpte-rp-219 ! $caps ! ref.sink_0 videotestsrc num-buffers=1 pattern=$top_pattern ! $caps ! ref.sink_1"
    ref_pipe="$inputs1 compositor name=ref background=black sink_1::alpha=$alpha"
    ctl_pipe="$inputs1 compositor name=ref background=black sink_1::alpha=$ctl_alpha"
    if ! gstreamer_raw_reference_pipelines "$TIMEOUT" "$OUT_DIR" "$case_id" "$ref_pipe" "$ctl_pipe" "$((exp_w * exp_h * 3))" "$MAX_MAD"; then
      test_result_record FAIL "$case_id: $GSTREAMER_REFERENCE_REASON"
      continue
    fi
    dut="$OUT_DIR/$case_id.dut.bgr"
    dut_pipe="videotestsrc num-buffers=$FRAMES pattern=smpte-rp-219 ! $caps ! dut.sink_0 videotestsrc num-buffers=$FRAMES pattern=$top_pattern ! $caps ! dut.sink_1 qtivcomposer name=dut sink_1::alpha=$alpha $engine_prop ! video/x-raw,format=$fmt ! $to_bgr ! filesink location=$dut"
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
      test_result_record FAIL "$case_id: qtivcomposer $GSTREAMER_CAPS_REASON for two ${WIDTH}x${HEIGHT} inputs"
      continue
    fi
    gstreamer_raw_capture_matches "$dut" "$OUT_DIR/$case_id.ref.bgr" "$OUT_DIR/$case_id.control.bgr" "$((exp_w * exp_h * 3))" "$FRAMES" "$MAX_MAD"
    case $? in
      0) ;;
      2)
        # Pixels across the spokes a quarter down show a shifted, blurred or
        # colour-shifted output.
        if ! gstreamer_raw_log_pixel_row "$case_id" "$dut" "$OUT_DIR/$case_id.ref.bgr" "$((exp_w * exp_h * 3))" "$exp_w" "$row_x" "$row_y" 20; then
          log_warn "$case_id: pixel row $row_y could not be read for the diagnosis"
        fi
        test_result_record FAIL "$case_id: alpha=$alpha not applied as a blend, $GSTREAMER_MATCH_REASON, compare $dut with $OUT_DIR/$case_id.ref.bgr"
        continue
        ;;
      *)
        test_result_record FAIL "$case_id: $GSTREAMER_MATCH_REASON"
        continue
        ;;
    esac
    test_result_record PASS "$case_id: top input blended with alpha $alpha ($fmt), $FRAMES frames, content matches the software compositor"
    rm -f "$dut" "$OUT_DIR/$case_id.ref.bgr" "$OUT_DIR/$case_id.control.bgr"
  done
done

test_result_finish
