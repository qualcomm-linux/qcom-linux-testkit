#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VOverlay_Mask_Bounds_Validation: the limits of the qtivoverlay masks
# property. A polygon takes 3 to 20 points (GST_VIDEO_POLYGON_MIN_POINTS and
# _MAX_POINTS in overlayutils.h), and a circle radius or a rectangle side of
# 0 is invalid. Polygons of 3 and 20 points must be drawn; a polygon of 2 or
# 21 points, a zero radius and a zero width must be rejected: the stream
# keeps flowing and every frame keeps the background. A valid mask listed
# before an invalid one must still be drawn.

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

TESTNAME="IMSDK_VOverlay_Mask_Bounds_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
# Points on a circle of radius 150 around the centre of 640x480.
POLY20="poly:470,240,463,286,441,328,408,361,366,383,320,390,274,383,232,361,199,328,177,286,170,240,177,194,199,152,232,119,274,97,320,90,366,97,408,119,441,152,463,194"
POLY21="poly:470,240,463,284,444,324,414,357,375,380,331,390,287,386,245,370,210,342,185,305,172,262,172,218,185,175,210,138,245,110,287,94,331,90,375,100,414,123,444,156,463,196"
CASES="drawn:poly:200,100,460,180,260,400 drawn:$POLY20 rejected:poly:100,100,400,300 rejected:$POLY21 rejected:circle:320,240,0 rejected:rect:100,100,0,120 first:rect:60,60,160,120+poly:300,300,500,420"
COLOR="0xE03040FF"
BACKGROUND="0x307050"
WIDTH=640
HEIGHT=480
FRAMES=4
TOLERANCE=24
TIMEOUT=60
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --cases "c1 c2"        EXPECT:SHAPE[+SHAPE] entries at 640x480. EXPECT drawn (every shape drawn),
                         rejected (the frame keeps the background) or first (only the first shape
                         drawn, the second is invalid). SHAPE rect:X,Y,W,H, circle:CX,CY,R or
                         poly:X0,Y0,X1,Y1,... (default: 3 and 20 points drawn, 2 and 21 points,
                         radius 0 and width 0 rejected, a valid rectangle before an invalid polygon)
  --color 0xRRGGBBFF     Opaque mask colour (default $COLOR)
  --background 0xRRGGBB  Background colour (default $BACKGROUND)
  --frames N             Frames per pipeline (default $FRAMES)
  --tolerance N          Largest channel difference of a checked pixel (default $TOLERANCE)
  --timeout SEC          Bound for each pipeline (default $TIMEOUT)
  --require 0|1          1 = FAIL instead of SKIP when qtivoverlay is not installed
  --install 0|1          0 = never install IMSDK packages on Debian/Ubuntu (default 1)
  --out-dir DIR          Evidence directory without spaces (default ./logs_$TESTNAME)
USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --cases|--color|--background|--frames|--tolerance|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --cases) CASES="$2" ;;
        --color) COLOR="$2" ;;
        --background) BACKGROUND="$2" ;;
        --frames) FRAMES="$2" ;;
        --tolerance) TOLERANCE="$2" ;;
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

for value in "$FRAMES" "$TIMEOUT"; do
  is_decimal_in_range "$value" 1 100000 ||
    test_result_finish FAIL "--frames and --timeout take positive integers (got '$value')"
done
is_decimal_in_range "$TOLERANCE" 0 64 || test_result_finish FAIL "--tolerance takes 0 to 64 (got '$TOLERANCE')"
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
if [ ${#BACKGROUND} -ne 8 ] || ! bg_rgb=$(gstreamer_hex_rgb "$BACKGROUND"); then
  test_result_finish FAIL "--background takes 0xRRGGBB (got '$BACKGROUND')"
fi
printf '%s\n' "$COLOR" | grep -Eq '^0x[0-9A-Fa-f]{6}FF$' ||
  test_result_finish FAIL "--color takes an opaque 0xRRGGBBFF colour (got '$COLOR')"
mask_rgb=$(gstreamer_hex_rgb "$COLOR")
[ -n "$CASES" ] || test_result_finish FAIL "--cases must not be empty"
shape_ere='(rect:[0-9]+(,[0-9]+){3}|circle:[0-9]+(,[0-9]+){2}|poly:[0-9]+(,[0-9]+){3,})'
for kase in $CASES; do
  printf '%s\n' "$kase" | grep -Eq "^((drawn|rejected):$shape_ere|first:$shape_ere\\+$shape_ere)\$" ||
    test_result_finish FAIL "--cases takes drawn:SHAPE, rejected:SHAPE or first:SHAPE+SHAPE entries (got '$kase')"
done

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "${OUT_DIR:?}/.write_test"

log_info "=== $TESTNAME ==="
log_info "Cases: $CASES"
log_info "Mask colour $COLOR, background $BACKGROUND (R/G/B $bg_rgb), ${WIDTH}x$HEIGHT, $FRAMES frames, tolerance $TOLERANCE, timeout ${TIMEOUT}s"
log_info "Evidence: $OUT_DIR"

# Seed the clock before the first step: the target can boot at 1970 or at the
# image build date, and wall-clock stamps are what ties this log to the rest.
ensure_reasonable_clock || log_warn "System clock is still implausible: $(date 2>/dev/null)"
wait_for_time_sync 20 || log_warn "Continuing with an unsynchronized clock: $(date -u 2>/dev/null)"

gstreamer_imsdk_element_ready qtivoverlay "$INSTALL" "$OUT_DIR/qtivoverlay.inspect.txt" "" "RGBA" "RGBA"
case $? in
  0) ;;
  1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
  *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
esac
gstreamer_inspect_has_property "$OUT_DIR/qtivoverlay.inspect.txt" masks ||
  test_result_finish FAIL "qtivoverlay has no masks property, see $OUT_DIR/qtivoverlay.inspect.txt"
gstreamer_need_elements "install gst-plugins-base (videotestsrc, videoconvert) and gst-plugins-imsdk-oss (qtivtransform)" videotestsrc videoconvert qtivtransform filesink
command -v od >/dev/null 2>&1 ||
  test_result_finish SKIP "Reading frame pixels needs od (coreutils or BusyBox), it is not installed"
# The converter engine names the call that failed (a frame that is not
# dma-buf memory, a surface it cannot create).
GST_DEBUG="${GST_DEBUG:-qtivoverlay:3,video-converter-engine:3}"
GST_DEBUG_NO_COLOR=1
export GST_DEBUG GST_DEBUG_NO_COLOR

index=0
for kase in $CASES; do
  index=$((index + 1))
  expect=${kase%%:*}
  shapes_in=$(printf '%s' "${kase#*:}" | tr '+' ' ')
  first=${shapes_in%% *}
  points=""
  case "$first" in
    poly:*) points="$(( ($(printf '%s' "$first" | tr -cd , | wc -c) + 1) / 2 ))pt" ;;
  esac
  case_id="case${index}_${expect}_${first%%:*}$points"
  prop=""
  checks=""
  border=0
  n=0
  bad_shape=""
  for shape in $shapes_in; do
    n=$((n + 1))
    if ! gstreamer_voverlay_mask_entry "Mask$n" "$COLOR" "$shape" 0; then
      bad_shape=$shape
      break
    fi
    prop="$prop${prop:+,}$VO_MASK_ENTRY"
    if [ "$expect" = drawn ] || { [ "$expect" = first ] && [ "$n" = 1 ]; }; then
      b=$(gstreamer_voverlay_mask_border "$WIDTH" "$HEIGHT" 0 "$VO_MASK_W" "$VO_MASK_H")
      [ "$b" -gt "$border" ] && border=$b
      checks="$checks $shape=$mask_rgb"
    fi
  done
  if [ -n "$bad_shape" ]; then
    test_result_record FAIL "$case_id: shape $bad_shape is malformed"
    continue
  fi
  case "$expect" in
    drawn) what="every shape filled with $mask_rgb and the rest of the frame unchanged" ;;
    rejected) what="the mask rejected and every pixel kept at the background" ;;
    *) what="the first shape filled with $mask_rgb, the invalid second shape not drawn" ;;
  esac
  out="$OUT_DIR/$case_id.rgba"
  rm -f "${out:?}"
  log_info "--- $case_id: masks $shapes_in, expected: $what"
  caps="video/x-raw,format=RGBA,width=$WIDTH,height=$HEIGHT,framerate=30/1"
  pipe="videotestsrc num-buffers=$FRAMES pattern=solid-color foreground-color=0xFF$(printf '%s' "$BACKGROUND" | cut -c3-8) ! $caps ! $GSTREAMER_VOVERLAY_FEED ! $caps ! qtivoverlay name=dut masks={$prop} ! video/x-raw,format=RGBA ! $GSTREAMER_VOVERLAY_PACK ! filesink location=$out"
  log_info "$case_id: gst-launch-1.0 $pipe"
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$case_id.log" "$pipe"; then
    tail -n 15 "$OUT_DIR/$case_id.log" | sed "s/^/[$case_id] /"
    err=$(gstreamer_voverlay_error "$OUT_DIR/$case_id.log")
    test_result_record FAIL "$case_id: the stream did not complete with these masks: $GSTREAMER_RUN_REASON${err:+, first element error: $err}, see $OUT_DIR/$case_id.log"
    continue
  fi
  rejection=$(grep -E 'qtivoverlay|overlay' "$OUT_DIR/$case_id.log" | grep -E 'ERROR|WARN' | head -n 3)
  if [ -n "$rejection" ]; then
    printf '%s\n' "$rejection" | sed "s/^/[$case_id] /"
  elif [ "$expect" != drawn ]; then
    log_info "$case_id: the element logged no rejection (qtivoverlay debug output at GST_DEBUG=$GST_DEBUG)"
  fi
  frames=$(gstreamer_raw_frame_count "$out" $((WIDTH * HEIGHT * 4)))
  if [ "${frames:-0}" != "$FRAMES" ]; then
    test_result_record FAIL "$case_id: $out holds ${frames:-no whole} ${WIDTH}x$HEIGHT RGBA frames, expected $FRAMES, the stream must keep every frame ($(gstreamer_file_size_bytes "$out" 2>/dev/null || echo 0) bytes)"
    continue
  fi
  failed=""
  for frame in 0 last; do
    # shellcheck disable=SC2086 # checks is a list of shape arguments.
    if ! gstreamer_rgba_shape_check "$out" "$frame" "$WIDTH" "$HEIGHT" "$TOLERANCE" "$border" "$bg_rgb" $checks; then
      failed=$GSTREAMER_SHAPE_REASON
      break
    fi
  done
  if [ -n "$failed" ]; then
    test_result_record FAIL "$case_id: expected $what, $failed, see $out"
    continue
  fi
  test_result_record PASS "$case_id: $FRAMES frames, $what"
  rm -f "${out:?}"
done

test_result_finish
