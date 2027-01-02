#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VOverlay_Privacy_Mask_Validation: qtivoverlay draws the privacy
# masks set through its masks property on a solid RGBA stream. A mask
# fills its polygon, rectangle or circle with its colour and leaves the rest
# of the frame unchanged; an inverse mask fills the whole frame except the
# shape, which keeps the background. Every pixel of the first and the last
# frame is checked except a band around each outline, whose width follows
# the scaling of the overlay blit. Polygons have 4 to 7 edges at 640x480,
# 1280x720 and 1920x1080; a translucent mask must blend with its alpha.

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

TESTNAME="IMSDK_VOverlay_Privacy_Mask_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
P4="poly:700,300,1200,360,1150,800,760,700"
P5H="poly:400,200,800,180,900,420,640,600,360,460"
P5S="poly:200,100,440,120,480,300,320,400,160,280"
P6="poly:600,300,1000,250,1300,500,1200,800,800,850,500,600"
P7="poly:640,100,860,200,900,420,760,600,500,600,380,420,420,200"
CASES="1920x1080:inv:$P4 1920x1080:fill:$P4 1280x720:inv:$P5H 1280x720:fill:$P5H 640x480:inv:$P5S 640x480:fill:$P5S 1920x1080:inv:$P6 1920x1080:fill:$P6 1280x720:inv:$P7 1280x720:fill:$P7 640x480:fill:rect:100,80,240,160+circle:480,320,80 1280x720:inv:rect:400,200,480,320 1280x720:inv:circle:640,360,200 640x480:half:rect:100,80,240,160"
COLORS="0xE03040FF 0x30D0C0FF 0xF0C020FF"
BACKGROUND="0x307050"
FRAMES=4
TOLERANCE=24
TIMEOUT=90
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --cases "c1 c2"        WIDTHxHEIGHT:MODE:SHAPE[+SHAPE...] entries. MODE fill (mask), inv
                         (inverse mask, one shape) or half (mask colour at alpha 0x80). SHAPE
                         rect:X,Y,W,H, circle:CX,CY,R or poly:X0,Y0,X1,Y1,... (3 to 20 points)
                         (default: polygons of 4 to 7 edges inverse and not at 640x480, 1280x720
                         and 1920x1080, a rectangle with a circle, inverse rectangle and circle,
                         a translucent rectangle)
  --colors "c1 c2 c3"    Opaque 0xRRGGBBFF colours of the first, second and third mask (default "$COLORS")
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
    --cases|--colors|--background|--frames|--tolerance|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --cases) CASES="$2" ;;
        --colors) COLORS="$2" ;;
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
# shellcheck disable=SC2086 # COLORS is a list of colours.
set -- $COLORS
[ $# -eq 3 ] || test_result_finish FAIL "--colors takes three 0xRRGGBBFF colours (got '$COLORS')"
for color in "$@"; do
  printf '%s\n' "$color" | grep -Eq '^0x[0-9A-Fa-f]{6}FF$' ||
    test_result_finish FAIL "--colors takes opaque 0xRRGGBBFF colours, the half mode sets the alpha (got '$color')"
done
[ -n "$CASES" ] || test_result_finish FAIL "--cases must not be empty"
shape_ere='(rect:[0-9]+(,[0-9]+){3}|circle:[0-9]+(,[0-9]+){2}|poly:[0-9]+(,[0-9]+){5,39})'
for kase in $CASES; do
  printf '%s\n' "$kase" | grep -Eq "^[0-9]+x[0-9]+:(fill|inv|half):$shape_ere(\\+$shape_ere){0,2}\$" ||
    test_result_finish FAIL "--cases takes WIDTHxHEIGHT:fill|inv|half:SHAPE[+SHAPE...] entries with one to three shapes (got '$kase')"
  case "$kase" in
    *:inv:*+*) test_result_finish FAIL "--cases: an inverse case takes one shape, inverse masks of several shapes cover each other (got '$kase')" ;;
  esac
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
log_info "Mask colours: $COLORS, background $BACKGROUND (R/G/B $bg_rgb), $FRAMES frames, tolerance $TOLERANCE, timeout ${TIMEOUT}s"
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
  size=${kase%%:*}
  rest=${kase#*:}
  mode=${rest%%:*}
  shapes_in=$(printf '%s' "${rest#*:}" | tr '+' ' ')
  width=${size%x*}
  height=${size#*x}
  first=${shapes_in%% *}
  case_id="case${index}_${size}_${mode}_${first%%:*}"
  if ! is_decimal_in_range "$width" 64 7680 || ! is_decimal_in_range "$height" 64 4320 || [ $((width % 2)) -ne 0 ] || [ $((height % 2)) -ne 0 ]; then
    test_result_record FAIL "$case_id: frame size $size must be even, 64x64 to 7680x4320"
    continue
  fi
  inverse=0
  [ "$mode" = inv ] && inverse=1
  prop=""
  checks=""
  border=0
  outside=$bg_rgb
  n=0
  bad_shape=""
  for shape in $shapes_in; do
    n=$((n + 1))
    # shellcheck disable=SC2086 # COLORS is a list of colours.
    set -- $COLORS
    shift $((n - 1))
    color=$1
    rgb=$(gstreamer_hex_rgb "$color")
    if [ "$mode" = half ]; then
      color="$(printf '%s' "$color" | cut -c1-8)80"
      # The mask is blended with alpha 0x80 = 128/255.
      rgb=$(printf '%s %s\n' "$rgb" "$bg_rgb" | tr '/' ' ' | awk '{ printf "%d/%d/%d\n", $4 + ($1 - $4) * 128 / 255 + 0.5, $5 + ($2 - $5) * 128 / 255 + 0.5, $6 + ($3 - $6) * 128 / 255 + 0.5 }')
    fi
    if ! gstreamer_voverlay_mask_entry "Mask$n" "$color" "$shape" "$inverse"; then
      bad_shape=$shape
      break
    fi
    prop="$prop${prop:+,}$VO_MASK_ENTRY"
    b=$(gstreamer_voverlay_mask_border "$width" "$height" "$inverse" "$VO_MASK_W" "$VO_MASK_H")
    [ "$b" -gt "$border" ] && border=$b
    if [ "$inverse" = 1 ]; then
      # The frame takes the mask colour, the shape keeps the background.
      outside=$rgb
      checks="$checks $shape=$bg_rgb"
    else
      checks="$checks $shape=$rgb"
    fi
  done
  if [ -n "$bad_shape" ]; then
    test_result_record FAIL "$case_id: shape $bad_shape is malformed"
    continue
  fi
  out="$OUT_DIR/$case_id.rgba"
  rm -f "${out:?}"
  log_info "--- $case_id: ${size} background $BACKGROUND, $mode masks $shapes_in, outline band $border pixels"
  caps="video/x-raw,format=RGBA,width=$width,height=$height,framerate=30/1"
  pipe="videotestsrc num-buffers=$FRAMES pattern=solid-color foreground-color=0xFF$(printf '%s' "$BACKGROUND" | cut -c3-8) ! $caps ! $GSTREAMER_VOVERLAY_FEED ! $caps ! qtivoverlay name=dut masks={$prop} ! video/x-raw,format=RGBA ! $GSTREAMER_VOVERLAY_PACK ! filesink location=$out"
  log_info "$case_id: gst-launch-1.0 $pipe"
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$case_id.log" "$pipe"; then
    tail -n 15 "$OUT_DIR/$case_id.log" | sed "s/^/[$case_id] /"
    err=$(gstreamer_voverlay_error "$OUT_DIR/$case_id.log")
    test_result_record FAIL "$case_id: qtivoverlay pipeline failed: $GSTREAMER_RUN_REASON${err:+, first element error: $err}, see $OUT_DIR/$case_id.log"
    continue
  fi
  grep -E 'qtivoverlay|overlay' "$OUT_DIR/$case_id.log" | grep -E 'WARN|ERROR' | head -n 5 | sed "s/^/[$case_id] /"
  frames=$(gstreamer_raw_frame_count "$out" $((width * height * 4)))
  if [ "${frames:-0}" != "$FRAMES" ]; then
    test_result_record FAIL "$case_id: $out holds ${frames:-no whole} ${width}x$height RGBA frames, expected $FRAMES ($(gstreamer_file_size_bytes "$out" 2>/dev/null || echo 0) bytes)"
    continue
  fi
  failed=""
  for frame in 0 last; do
    # shellcheck disable=SC2086 # checks is a list of shape arguments.
    if ! gstreamer_rgba_shape_check "$out" "$frame" "$width" "$height" "$TOLERANCE" "$border" "$outside" $checks; then
      failed=$GSTREAMER_SHAPE_REASON
      break
    fi
  done
  if [ -n "$failed" ]; then
    if [ "$inverse" = 1 ]; then
      what="the frame outside the shape is not the mask colour $outside or the shape does not keep the background $bg_rgb"
    else
      what="a shape is not filled with its mask colour or the frame outside the shapes is not the background $bg_rgb"
    fi
    test_result_record FAIL "$case_id: $what, $failed, see $out"
    continue
  fi
  test_result_record PASS "$case_id: $FRAMES frames ${size}, $mode masks $shapes_in drawn, every pixel outside the $border-pixel outline band as expected"
  rm -f "${out:?}"
done

test_result_finish
