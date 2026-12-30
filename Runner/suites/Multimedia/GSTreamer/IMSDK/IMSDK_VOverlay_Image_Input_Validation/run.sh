#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VOverlay_Image_Input_Validation: qtivoverlay on a still image. A
# PNG image is decoded, run through qtivoverlay with bounding boxes and
# masks, and encoded as PNG again. The output PNG is decoded and every
# shape must be in place in its colour, with the rest of the image
# unchanged. A PNG round trip without the element is the control.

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

TESTNAME="IMSDK_VOverlay_Image_Input_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CASES="640x480:fill:box:40,40,200,150+poly:380,60,600,120,560,400,400,300 1920x1080:fill:circle:1400,540,300+box:100,100,640,480+rect:200,700,500,300 1280x720:inv:poly:300,100,900,150,1000,600,200,500"
COLORS="0xE03040FF 0x30D0C0FF 0xF0C020FF"
BACKGROUND="0x307050"
BAND=4
TOLERANCE=24
TIMEOUT=60
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --cases "c1 c2"        WIDTHxHEIGHT:MODE:SHAPE[+SHAPE...] entries. MODE fill or inv (inverse
                         mask, one shape). SHAPE box:X,Y,W,H (bounding box), rect:X,Y,W,H,
                         circle:CX,CY,R or poly:X0,Y0,X1,Y1,... (masks, 3 to 20 points)
                         (default: a box and a polygon at 640x480, a circle, a box and a
                         rectangle at 1920x1080, an inverse polygon at 1280x720)
  --colors "c1 c2 c3"    Opaque 0xRRGGBBFF colours of the first, second and third shape (default "$COLORS")
  --background 0xRRGGBB  Colour of the input image (default $BACKGROUND)
  --band N               Pixels along a box edge that may hold the outline (default $BAND)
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
    --cases|--colors|--background|--band|--tolerance|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --cases) CASES="$2" ;;
        --colors) COLORS="$2" ;;
        --background) BACKGROUND="$2" ;;
        --band) BAND="$2" ;;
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

is_decimal_in_range "$TIMEOUT" 1 100000 || test_result_finish FAIL "--timeout takes a positive integer (got '$TIMEOUT')"
is_decimal_in_range "$BAND" 1 32 || test_result_finish FAIL "--band takes 1 to 32 (got '$BAND')"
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
    test_result_finish FAIL "--colors takes opaque 0xRRGGBBFF colours (got '$color')"
done
[ -n "$CASES" ] || test_result_finish FAIL "--cases must not be empty"
shape_ere='((box|rect):[0-9]+(,[0-9]+){3}|circle:[0-9]+(,[0-9]+){2}|poly:[0-9]+(,[0-9]+){5,39})'
for kase in $CASES; do
  printf '%s\n' "$kase" | grep -Eq "^[0-9]+x[0-9]+:(fill|inv):$shape_ere(\\+$shape_ere){0,2}\$" ||
    test_result_finish FAIL "--cases takes WIDTHxHEIGHT:fill|inv:SHAPE[+SHAPE...] entries with one to three shapes (got '$kase')"
  case "$kase" in
    *:inv:*+*|*:inv:box:*) test_result_finish FAIL "--cases: an inverse case takes one mask shape and no box (got '$kase')" ;;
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
log_info "Shape colours: $COLORS, image colour $BACKGROUND (R/G/B $bg_rgb), box band $BAND, tolerance $TOLERANCE, timeout ${TIMEOUT}s"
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
for prop in bboxes masks; do
  gstreamer_inspect_has_property "$OUT_DIR/qtivoverlay.inspect.txt" "$prop" ||
    test_result_finish FAIL "qtivoverlay has no $prop property, see $OUT_DIR/qtivoverlay.inspect.txt"
done
gstreamer_need_elements "install gst-plugins-base (videotestsrc, videoconvert), gst-plugins-good (pngenc, pngdec) and gst-plugins-imsdk-oss (qtivtransform)" \
  videotestsrc videoconvert pngenc pngdec qtivtransform filesrc filesink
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
  case_id="case${index}_${size}_${mode}_$(printf '%s' "$shapes_in" | wc -w | tr -d ' ')shape"
  if ! is_decimal_in_range "$width" 64 7680 || ! is_decimal_in_range "$height" 64 4320 || [ $((width % 2)) -ne 0 ] || [ $((height % 2)) -ne 0 ]; then
    test_result_record FAIL "$case_id: image size $size must be even, 64x64 to 7680x4320"
    continue
  fi
  inverse=0
  [ "$mode" = inv ] && inverse=1
  boxes=""
  masks=""
  checks=""
  edges=""
  border=1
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
    case "$shape" in
      box:*)
        geo=${shape#box:}
        bx=$(field_get , "$geo" 1); by=$(field_get , "$geo" 2)
        bw=$(field_get , "$geo" 3); bh=$(field_get , "$geo" 4)
        if [ $((bx + bw)) -gt "$width" ] || [ $((by + bh)) -gt "$height" ] || [ "$bw" -le $((2 * BAND + 2)) ] || [ "$bh" -le $((2 * BAND + 2)) ]; then
          bad_shape=$shape
          break
        fi
        boxes="$boxes${boxes:+,}(structure)\"Box$n,position=<$bx,$by>,dimensions=<$bw,$bh>,color=$color;\""
        # The band may hold the outline, inside it the image is unchanged.
        checks="$checks rect:$geo=- rect:$((bx + BAND)),$((by + BAND)),$((bw - 2 * BAND)),$((bh - 2 * BAND))=$bg_rgb"
        ex=$((bx + BAND)); ew=$((bw - 2 * BAND)); ey=$((by + BAND)); eh=$((bh - 2 * BAND))
        edges="$edges top:$n:$rgb:$ex,$by,$ew,$BAND bottom:$n:$rgb:$ex,$((by + bh - BAND)),$ew,$BAND left:$n:$rgb:$bx,$ey,$BAND,$eh right:$n:$rgb:$((bx + bw - BAND)),$ey,$BAND,$eh"
        ;;
      *)
        if ! gstreamer_voverlay_mask_entry "Mask$n" "$color" "$shape" "$inverse"; then
          bad_shape=$shape
          break
        fi
        masks="$masks${masks:+,}$VO_MASK_ENTRY"
        b=$(gstreamer_voverlay_mask_border "$width" "$height" "$inverse" "$VO_MASK_W" "$VO_MASK_H")
        [ "$b" -gt "$border" ] && border=$b
        if [ "$inverse" = 1 ]; then
          outside=$rgb
          checks="$checks $shape=$bg_rgb"
        else
          checks="$checks $shape=$rgb"
        fi
        ;;
    esac
  done
  if [ -n "$bad_shape" ]; then
    test_result_record FAIL "$case_id: shape $bad_shape is malformed or a box does not fit the $size image with room for the band"
    continue
  fi
  props=""
  [ -n "$boxes" ] && props="bboxes={$boxes}"
  [ -n "$masks" ] && props="$props${props:+ }masks={$masks}"
  in_png="$OUT_DIR/$case_id.in.png"
  out_png="$OUT_DIR/$case_id.out.png"
  in_raw="$OUT_DIR/$case_id.in.rgba"
  out_raw="$OUT_DIR/$case_id.out.rgba"
  rm -f "${in_png:?}" "${out_png:?}" "${in_raw:?}" "${out_raw:?}"
  log_info "--- $case_id: ${size} PNG image of colour $BACKGROUND, $mode $shapes_in, mask outline band $border pixels"

  # 1. The input image, encoded as PNG.
  pipe="videotestsrc num-buffers=1 pattern=solid-color foreground-color=0xFF$(printf '%s' "$BACKGROUND" | cut -c3-8) ! video/x-raw,format=RGBA,width=$width,height=$height,framerate=1/1 ! pngenc ! filesink location=$in_png"
  log_info "$case_id: input image: gst-launch-1.0 $pipe"
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$case_id.encode.log" "$pipe"; then
    tail -n 15 "$OUT_DIR/$case_id.encode.log" | sed "s/^/[$case_id] /"
    test_result_record FAIL "$case_id: cannot encode the input PNG image: $GSTREAMER_RUN_REASON, see $OUT_DIR/$case_id.encode.log"
    continue
  fi
  # 2. Control: the PNG round trip alone keeps every pixel, so a change in
  # the overlay output is the element's.
  pipe="filesrc location=$in_png ! pngdec ! videoconvert ! video/x-raw,format=RGBA ! filesink location=$in_raw"
  log_info "$case_id: control decode: gst-launch-1.0 $pipe"
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$case_id.control.log" "$pipe"; then
    tail -n 15 "$OUT_DIR/$case_id.control.log" | sed "s/^/[$case_id] /"
    test_result_record FAIL "$case_id: cannot decode the input PNG image $in_png: $GSTREAMER_RUN_REASON, see $OUT_DIR/$case_id.control.log"
    continue
  fi
  GSTREAMER_SHAPE_REASON=""
  if [ "$(gstreamer_raw_frame_count "$in_raw" $((width * height * 4)))" != 1 ] ||
    ! gstreamer_rgba_shape_check "$in_raw" 0 "$width" "$height" "$TOLERANCE" 0 "$bg_rgb"; then
    test_result_record FAIL "$case_id: the PNG round trip without qtivoverlay does not give back one ${size} image of R/G/B $bg_rgb (${GSTREAMER_SHAPE_REASON:-$(gstreamer_file_size_bytes "$in_raw" 2>/dev/null || echo 0) bytes}), the image path is broken before the overlay, see $in_raw"
    continue
  fi
  rm -f "${in_raw:?}"
  # 3. The decoded image through qtivoverlay, encoded as PNG again. pngenc
  # reads the dma-buf frame through its video meta, so no packing is needed.
  caps="video/x-raw,format=RGBA,width=$width,height=$height"
  pipe="filesrc location=$in_png ! pngdec ! videoconvert ! $caps ! $GSTREAMER_VOVERLAY_FEED ! $caps ! qtivoverlay name=dut $props ! video/x-raw,format=RGBA ! pngenc ! filesink location=$out_png"
  log_info "$case_id: overlay: gst-launch-1.0 $pipe"
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$case_id.log" "$pipe"; then
    tail -n 15 "$OUT_DIR/$case_id.log" | sed "s/^/[$case_id] /"
    err=$(gstreamer_voverlay_error "$OUT_DIR/$case_id.log")
    test_result_record FAIL "$case_id: qtivoverlay did not process the decoded image: $GSTREAMER_RUN_REASON${err:+, first element error: $err}, see $OUT_DIR/$case_id.log"
    continue
  fi
  grep -E 'qtivoverlay|overlay' "$OUT_DIR/$case_id.log" | grep -E 'WARN|ERROR' | head -n 5 | sed "s/^/[$case_id] /"
  # 4. The output PNG decoded for the pixel checks.
  pipe="filesrc location=$out_png ! pngdec ! videoconvert ! video/x-raw,format=RGBA ! filesink location=$out_raw"
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$case_id.decode.log" "$pipe"; then
    tail -n 15 "$OUT_DIR/$case_id.decode.log" | sed "s/^/[$case_id] /"
    test_result_record FAIL "$case_id: the PNG written after qtivoverlay does not decode: $GSTREAMER_RUN_REASON, see $OUT_DIR/$case_id.decode.log"
    continue
  fi
  frames=$(gstreamer_raw_frame_count "$out_raw" $((width * height * 4)))
  if [ "${frames:-0}" != 1 ]; then
    test_result_record FAIL "$case_id: the output PNG decodes to ${frames:-no whole} ${size} RGBA images, expected 1 ($(gstreamer_file_size_bytes "$out_raw" 2>/dev/null || echo 0) bytes), see $out_png"
    continue
  fi
  # shellcheck disable=SC2086 # checks is a list of shape arguments.
  if ! gstreamer_rgba_shape_check "$out_raw" 0 "$width" "$height" "$TOLERANCE" "$border" "$outside" $checks; then
    test_result_record FAIL "$case_id: the overlay output image does not hold the expected shapes: $GSTREAMER_SHAPE_REASON, see $out_png"
    continue
  fi
  failed=""
  for edge in $edges; do
    name=$(field_get : "$edge" 1); n=$(field_get : "$edge" 2)
    rgb=$(field_get : "$edge" 3); rect=$(field_get : "$edge" 4)
    tol=$(gstreamer_rgb_midpoint_tolerance "$rgb" "$bg_rgb")
    if ! cov=$(gstreamer_rgba_color_coverage "$out_raw" 0 "$width" "$height" "$tol" "$rgb" "$rect"); then
      failed="cannot read the $name edge band $rect of box $n"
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
    log_info "$case_id: box $n $name edge band $rect: $1 of $2 pixels within $tol of R/G/B $rgb, spanning $span of $want pixels"
    if [ $(($1 * 4)) -lt "$2" ] || [ $((span * 10)) -lt $((want * 9)) ]; then
      failed="box $n has no $(printf '%s' "$rgb" | tr '/' ' ') outline along its $name edge ($rect): $1 of $2 band pixels hold the colour, spanning $span of $want pixels"
      break
    fi
  done
  if [ -n "$failed" ]; then
    test_result_record FAIL "$case_id: $failed, see $out_png"
    continue
  fi
  test_result_record PASS "$case_id: ${size} PNG image through qtivoverlay: every shape drawn in its colour and the rest of the image unchanged after decoding the output PNG"
  rm -f "${out_raw:?}"
done

test_result_finish
