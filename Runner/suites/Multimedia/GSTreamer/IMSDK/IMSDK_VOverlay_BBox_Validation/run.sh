#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VOverlay_BBox_Validation: qtivoverlay draws the bounding boxes set
# through its bboxes property on a solid RGBA background. Each box must be
# drawn as an outline of its colour along every edge that lies in the frame,
# its inside and everything outside the boxes must keep the background, on
# the first and the last frame. Boxes up to the 256-pixel overlay blit are
# drawn at frame resolution, larger ones are drawn in the blit and scaled,
# and a box that crosses the frame edge is clipped.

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

TESTNAME="IMSDK_VOverlay_BBox_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CASES="640x480:64,48,200,150 1280x720:400,200,240,180+900,100,120,400 1920x1080:100,100,256,200+1200,600,640,360 1920x1080:1700,900,400,300"
COLORS="0xE03040FF 0x30D0C0FF 0xF0C020FF"
BACKGROUND="0x307050"
FRAMES=4
BAND=4
TIMEOUT=90
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --cases "c1 c2"        WIDTHxHEIGHT:X,Y,W,H[+X,Y,W,H...] entries, one to three boxes per frame
                         (default "$CASES")
  --colors "c1 c2 c3"    Opaque 0xRRGGBBFF colours of the first, second and third box (default "$COLORS")
  --background 0xRRGGBB  Background colour (default $BACKGROUND)
  --frames N             Frames per pipeline (default $FRAMES)
  --band N               Pixels inside each box edge that may hold the outline (default $BAND)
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
    --cases|--colors|--background|--frames|--band|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --cases) CASES="$2" ;;
        --colors) COLORS="$2" ;;
        --background) BACKGROUND="$2" ;;
        --frames) FRAMES="$2" ;;
        --band) BAND="$2" ;;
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
is_decimal_in_range "$BAND" 2 32 || test_result_finish FAIL "--band takes 2 to 32 pixels (got '$BAND')"
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
hex2='[0-9A-Fa-f][0-9A-Fa-f]'
printf '%s\n' "$BACKGROUND" | grep -Eq "^0x($hex2){3}\$" ||
  test_result_finish FAIL "--background takes 0xRRGGBB (got '$BACKGROUND')"
# shellcheck disable=SC2086 # COLORS is a list of colours.
set -- $COLORS
[ $# -eq 3 ] || test_result_finish FAIL "--colors takes three 0xRRGGBBFF colours (got '$COLORS')"
for color in "$@"; do
  printf '%s\n' "$color" | grep -Eq "^0x($hex2){3}FF\$" ||
    test_result_finish FAIL "--colors takes opaque 0xRRGGBBFF colours, a translucent box is blended with the background (got '$color')"
done
[ -n "$CASES" ] || test_result_finish FAIL "--cases must not be empty"
for kase in $CASES; do
  printf '%s\n' "$kase" | grep -Eq '^[0-9]+x[0-9]+:[0-9]+,[0-9]+,[0-9]+,[0-9]+(\+[0-9]+,[0-9]+,[0-9]+,[0-9]+){0,2}$' ||
    test_result_finish FAIL "--cases takes WIDTHxHEIGHT:X,Y,W,H[+X,Y,W,H...] entries with one to three boxes (got '$kase')"
done

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "${OUT_DIR:?}/.write_test"

bg_rgb=$(gstreamer_hex_rgb "$BACKGROUND")
log_info "=== $TESTNAME ==="
log_info "Cases: $CASES"
log_info "Box colours: $COLORS, background $BACKGROUND (R/G/B $bg_rgb), $FRAMES frames, outline band $BAND pixels, timeout ${TIMEOUT}s"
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
gstreamer_inspect_has_property "$OUT_DIR/qtivoverlay.inspect.txt" bboxes ||
  test_result_finish FAIL "qtivoverlay has no bboxes property, see $OUT_DIR/qtivoverlay.inspect.txt"
gstreamer_need_elements "install gst-plugins-base (videotestsrc, videoconvert) and gst-plugins-imsdk-oss (qtivtransform)" videotestsrc videoconvert qtivtransform filesink
command -v od >/dev/null 2>&1 ||
  test_result_finish SKIP "Reading frame pixels needs od (coreutils or BusyBox), it is not installed"
# Warnings of the element (a buffer it cannot write, a failed blit) go to
# the pipeline log.
# The converter engine names the call that failed (a frame that is not
# dma-buf memory, a surface it cannot create).
GST_DEBUG="${GST_DEBUG:-qtivoverlay:3,video-converter-engine:3}"
GST_DEBUG_NO_COLOR=1
export GST_DEBUG GST_DEBUG_NO_COLOR

index=0
for kase in $CASES; do
  index=$((index + 1))
  size=${kase%%:*}
  width=${size%x*}
  height=${size#*x}
  boxes=$(printf '%s' "${kase#*:}" | tr '+' ' ')
  case_id="case${index}_${size}_$(printf '%s' "$boxes" | wc -w | tr -d ' ')box"
  if ! is_decimal_in_range "$width" 64 7680 || ! is_decimal_in_range "$height" 64 4320 || [ $((width % 2)) -ne 0 ] || [ $((height % 2)) -ne 0 ]; then
    test_result_record FAIL "$case_id: frame size $size must be even, 64x64 to 7680x4320"
    continue
  fi
  # bboxes property, the shapes for the inside/outside check and the edge
  # bands that must hold the outline.
  prop=""
  shapes=""
  edges=""
  n=0
  bad_box=""
  for box in $boxes; do
    n=$((n + 1))
    bx=$(field_get , "$box" 1); by=$(field_get , "$box" 2)
    bw=$(field_get , "$box" 3); bh=$(field_get , "$box" 4)
    if [ "$bx" -ge "$width" ] || [ "$by" -ge "$height" ] || [ "$bw" -le $((2 * BAND + 2)) ] || [ "$bh" -le $((2 * BAND + 2)) ]; then
      bad_box="$box"
      break
    fi
    # shellcheck disable=SC2086 # COLORS is a list of colours.
    set -- $COLORS
    shift $((n - 1))
    color=$1
    rgb=$(gstreamer_hex_rgb "$color")
    prop="$prop${prop:+,}(structure)\"Box$n,position=<$bx,$by>,dimensions=<$bw,$bh>,color=$color;\""
    # The band along the edges may hold the outline and is not checked,
    # inside it the box must keep the background.
    shapes="$shapes rect:$bx,$by,$bw,$bh=- rect:$((bx + BAND)),$((by + BAND)),$((bw - 2 * BAND)),$((bh - 2 * BAND))=$bg_rgb"
    # Visible part of each edge, without the corners.
    vx1=$((bx + bw)); [ "$vx1" -gt "$width" ] && vx1=$width
    vy1=$((by + bh)); [ "$vy1" -gt "$height" ] && vy1=$height
    ex=$((bx + BAND)); ew=$((vx1 - BAND - ex)); ey=$((by + BAND)); eh=$((vy1 - BAND - ey))
    edges="$edges top:$n:$rgb:$ex,$by,$ew,$BAND left:$n:$rgb:$bx,$ey,$BAND,$eh"
    [ $((bx + bw)) -le "$width" ] && edges="$edges right:$n:$rgb:$((bx + bw - BAND)),$ey,$BAND,$eh"
    [ $((by + bh)) -le "$height" ] && edges="$edges bottom:$n:$rgb:$ex,$((by + bh - BAND)),$ew,$BAND"
  done
  if [ -n "$bad_box" ]; then
    test_result_record FAIL "$case_id: box $bad_box must start inside the ${size} frame and be larger than twice the band ($BAND) plus 2 in both dimensions"
    continue
  fi
  out="$OUT_DIR/$case_id.rgba"
  rm -f "${out:?}"
  log_info "--- $case_id: ${size} background $BACKGROUND, boxes $boxes"
  caps="video/x-raw,format=RGBA,width=$width,height=$height,framerate=30/1"
  pipe="videotestsrc num-buffers=$FRAMES pattern=solid-color foreground-color=0xFF$(printf '%s' "$BACKGROUND" | cut -c3-8) ! $caps ! $GSTREAMER_VOVERLAY_FEED ! $caps ! qtivoverlay name=dut bboxes={$prop} ! video/x-raw,format=RGBA ! $GSTREAMER_VOVERLAY_PACK ! filesink location=$out"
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
    # shellcheck disable=SC2086 # shapes is a list of shape arguments.
    if ! gstreamer_rgba_shape_check "$out" "$frame" "$width" "$height" 24 1 "$bg_rgb" $shapes; then
      failed="frame $frame: the inside of a box or the area outside the boxes is not the background: $GSTREAMER_SHAPE_REASON"
      break
    fi
    for edge in $edges; do
      name=$(field_get : "$edge" 1); n=$(field_get : "$edge" 2)
      rgb=$(field_get : "$edge" 3); rect=$(field_get : "$edge" 4)
      # A pixel counts as outline when it is closer to the box colour than
      # to the background, so an outline blended by scaling still counts.
      tol=$(gstreamer_rgb_midpoint_tolerance "$rgb" "$bg_rgb")
      if ! cov=$(gstreamer_rgba_color_coverage "$out" "$frame" "$width" "$height" "$tol" "$rgb" "$rect"); then
        failed="frame $frame: cannot read the $name edge band $rect of box $n"
        break
      fi
      # shellcheck disable=SC2086 # cov is six numbers.
      set -- $cov
      ew=$(field_get , "$rect" 3); eh=$(field_get , "$rect" 4)
      case "$name" in
        top|bottom) span=$(($5 - $3 + 1)); want=$ew ;;
        *) span=$(($6 - $4 + 1)); want=$eh ;;
      esac
      [ "$3" -lt 0 ] && span=0
      log_info "$case_id frame $frame: box $n $name edge band $rect: $1 of $2 pixels within $tol of R/G/B $rgb, spanning $span of $want pixels"
      # The outline is at least two pixels wide, so at least a quarter of
      # the band holds it, and it runs along the whole visible edge.
      if [ $(($1 * 4)) -lt "$2" ] || [ $((span * 10)) -lt $((want * 9)) ]; then
        failed="frame $frame: box $n has no $(printf '%s' "$rgb" | tr '/' ' ') outline along its $name edge ($rect): $1 of $2 band pixels hold the colour, spanning $span of $want pixels"
        break
      fi
    done
    [ -n "$failed" ] && break
  done
  if [ -n "$failed" ]; then
    test_result_record FAIL "$case_id: $failed, see $out"
    continue
  fi
  test_result_record PASS "$case_id: $FRAMES frames ${size}, every visible box edge outlined in its colour, box insides and the area outside the boxes unchanged"
  rm -f "${out:?}"
done

test_result_finish
