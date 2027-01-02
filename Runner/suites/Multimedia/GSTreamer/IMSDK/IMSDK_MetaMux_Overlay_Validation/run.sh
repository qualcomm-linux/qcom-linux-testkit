#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_MetaMux_Overlay_Validation: detection boxes muxed into a video
# stream by qtimetamux must be drawn by qtivoverlay on their own frame,
# at the position the relative rectangle gives in pixels: every box edge
# outlined in the box colour, the inside of the box unchanged, the label
# drawn as a filled tag of the box colour above the box (below it when the
# box touches the top of the frame), and nothing drawn anywhere else.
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

TESTNAME="IMSDK_MetaMux_Overlay_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
# One entry per frame, boxes joined with '+'. The third frame's box
# touches the top edge, so its label goes below it.
META="car:1:90:0xE03040FF:0.1,0.25,0.3,0.25 person:2:80:0x30D0C0FF:0.5,0.4,0.25,0.4+car:3:70:0xF0C020FF:0.05,0.1,0.2,0.2 bus:4:60:0x4030E0FF:0.6,0,0.3,0.3"
CASES="640x480 1280x720 1920x1080"
BACKGROUND="0x307050"
BAND=4
TIMEOUT=60
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --meta "f0 f1 ..."     Boxes of each frame, LABEL:ID:CONFIDENCE:0xRRGGBBFF:X,Y,W,H joined with
                         '+', LABEL starting with a letter, the rectangle relative to the frame
                         and inside it (default: three
                         frames of one or two boxes, one touching the top edge)
  --cases "WxH ..."      Frame sizes (default "$CASES")
  --background 0xRRGGBB  Background colour (default $BACKGROUND)
  --band N               Pixels along a box edge that may hold the outline (default $BAND)
  --timeout SEC          Bound for each pipeline (default $TIMEOUT)
  --require 0|1          1 = FAIL instead of SKIP when qtimetamux or qtivoverlay is not installed
  --install 0|1          0 = never install IMSDK packages on Debian/Ubuntu (default 1)
  --out-dir DIR          Evidence directory without spaces (default ./logs_$TESTNAME)
USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --meta|--cases|--background|--band|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --meta) META="$2" ;;
        --cases) CASES="$2" ;;
        --background) BACKGROUND="$2" ;;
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

is_decimal_in_range "$TIMEOUT" 1 100000 || test_result_finish FAIL "--timeout takes a positive integer (got '$TIMEOUT')"
is_decimal_in_range "$BAND" 1 32 || test_result_finish FAIL "--band takes 1 to 32 (got '$BAND')"
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
if [ ${#BACKGROUND} -ne 8 ] || ! bg_rgb=$(gstreamer_hex_rgb "$BACKGROUND"); then
  test_result_finish FAIL "--background takes 0xRRGGBB (got '$BACKGROUND')"
fi
[ -n "$META" ] || test_result_finish FAIL "--meta must not be empty"
meta_frames=0
for entry in $META; do
  meta_frames=$((meta_frames + 1))
  for box in $(printf '%s' "$entry" | tr '+' ' '); do
    if ! gstreamer_mlmeta_box_valid "$box" || ! printf '%s\n' "$box" | grep -Eq ':0x[0-9A-Fa-f]{6}[Ff]{2}:'; then
      test_result_finish FAIL "--meta takes LABEL:ID:CONFIDENCE:0xRRGGBBFF:X,Y,W,H boxes with opaque colours joined with '+' (got '$box')"
    fi
  done
done
[ -n "$CASES" ] || test_result_finish FAIL "--cases must not be empty"
for size in $CASES; do
  printf '%s\n' "$size" | grep -Eq '^[0-9]+x[0-9]+$' || test_result_finish FAIL "--cases takes WIDTHxHEIGHT sizes (got '$size')"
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
# Seed the wall clock and wait for the time sync once, so console
# timestamps can be correlated with the job.
ensure_reasonable_clock || log_warn "System clock is still implausible: $(date 2>/dev/null)"
wait_for_time_sync 20 || log_warn "Continuing with an unsynchronized clock: $(date -u 2>/dev/null)"
log_info "Cases: $CASES, $meta_frames frames, background $BACKGROUND (R/G/B $bg_rgb), box band $BAND, timeout ${TIMEOUT}s"
log_info "Metadata per frame: $META"
log_info "Evidence: $OUT_DIR"

gstreamer_imsdk_element_ready qtimetamux "$INSTALL" "$OUT_DIR/qtimetamux.inspect.txt" "" "" ""
case $? in
  0) ;;
  1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
  *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
esac
gstreamer_imsdk_element_ready qtivoverlay "$INSTALL" "$OUT_DIR/qtivoverlay.inspect.txt" "" "RGBA" "RGBA"
case $? in
  0) ;;
  1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
  *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
esac
gstreamer_need_elements "install gst-plugins-base (videotestsrc) and the GStreamer core elements" videotestsrc filesrc filesink
command -v od >/dev/null 2>&1 ||
  test_result_finish SKIP "Reading frame pixels needs od (coreutils or BusyBox), it is not installed"

meta_file="$OUT_DIR/metadata.txt"
: >"$meta_file"
k=0
for entry in $META; do
  # shellcheck disable=SC2046 # the boxes of one frame are separate arguments.
  if ! gstreamer_mlmeta_detection_line "$(gstreamer_frame_pts_ns "$k" 30 1)" $(printf '%s' "$entry" | tr '+' ' ') >>"$meta_file"; then
    test_result_finish FAIL "Cannot build the metadata line of frame $k from '$entry'"
  fi
  k=$((k + 1))
done

index=0
for size in $CASES; do
  index=$((index + 1))
  width=${size%x*}
  height=${size#*x}
  case_id="case${index}_$size"
  out="$OUT_DIR/$case_id.rgba"
  rm -f "${out:?}"
  pipe="videotestsrc num-buffers=$meta_frames pattern=solid-color foreground-color=0xFF$(printf '%s' "$BACKGROUND" | cut -c3-8) ! video/x-raw,format=RGBA,width=$width,height=$height,framerate=30/1 ! qtimetamux name=mux mode=async ! qtivoverlay name=dut ! video/x-raw,format=RGBA ! filesink location=$out filesrc location=$meta_file ! text/x-raw,format=utf8 ! mux.data_0"
  log_info "--- $case_id: gst-launch-1.0 $pipe"
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$case_id.log" "$pipe"; then
    tail -n 15 "$OUT_DIR/$case_id.log" | sed "s/^/[$case_id] /"
    test_result_record FAIL "$case_id: the metamux and overlay pipeline failed: $GSTREAMER_RUN_REASON, see $OUT_DIR/$case_id.log"
    continue
  fi
  grep -E 'WARN|ERROR' "$OUT_DIR/$case_id.log" | grep -iE 'metamux|overlay' | head -n 5 | sed "s/^/[$case_id] /"
  frames=$(gstreamer_raw_frame_count "$out" $((width * height * 4)))
  if [ "${frames:-0}" != "$meta_frames" ]; then
    test_result_record FAIL "$case_id: $out holds ${frames:-no whole} ${size} RGBA frames, expected $meta_frames ($(gstreamer_file_size_bytes "$out" 2>/dev/null || echo 0) bytes)"
    continue
  fi
  failed=""
  k=0
  for entry in $META; do
    shapes=""
    edges=""
    labels=""
    for box in $(printf '%s' "$entry" | tr '+' ' '); do
      # Pixel rectangle of the box as qtimetamux attaches it, label size as
      # qtivoverlay draws it: 40 px high and 24 px per character at 1080
      # lines, scaled to the frame height, above the box or below it when
      # there is no room above.
      expected=$(gstreamer_mlmeta_expected_box "$width" "$height" "$box")
      # shellcheck disable=SC2086 # expected is the eight box fields.
      set -- $expected
      label=$1; id=$2; color=$(printf '%s' "$box" | cut -d: -f4)
      geo=$(awk -v W="$width" -v H="$height" -v x="$5" -v y="$6" -v w="$7" -v h="$8" -v n="${#label}" 'BEGIN {
        bx = int(x * W + 0.5); by = int(y * H + 0.5); bw = int(w * W + 0.5); bh = int(h * H + 0.5)
        lh = int(40 * H / 1080); lw = int(int(n * 24 + 0.999) * H / 1080)
        ly = by - lh; if (ly < 0) ly = by + bh
        lx = bx; if (lx + lw > W) lx = bx + bw - lw
        printf "%d %d %d %d %d %d %d %d\n", bx, by, bw, bh, lx, ly, lw, lh }')
      # shellcheck disable=SC2086 # geo is eight numbers.
      set -- $geo
      bx=$1; by=$2; bw=$3; bh=$4; lx=$5; ly=$6; lw=$7; lh=$8
      rgb=$(gstreamer_hex_rgb "$color")
      # The outline may reach BAND pixels on both sides of an edge, the
      # label tag and a margin around it are checked for colour only.
      ox=$((bx - BAND)); [ "$ox" -lt 0 ] && ox=0
      oy=$((by - BAND)); [ "$oy" -lt 0 ] && oy=0
      shapes="$shapes rect:$ox,$oy,$((bw + 2 * BAND)),$((bh + 2 * BAND))=- rect:$((bx + BAND)),$((by + BAND)),$((bw - 2 * BAND)),$((bh - 2 * BAND))=$bg_rgb"
      tx=$((lx - BAND)); [ "$tx" -lt 0 ] && tx=0
      ty=$((ly - BAND)); [ "$ty" -lt 0 ] && ty=0
      shapes="$shapes rect:$tx,$ty,$((lw + 2 * BAND)),$((lh + 2 * BAND))=-"
      ex=$((bx + BAND)); ew=$((bw - 2 * BAND)); ey=$((by + BAND)); eh=$((bh - 2 * BAND))
      edges="$edges top:$id:$rgb:$ex,$by,$ew,$BAND bottom:$id:$rgb:$ex,$((by + bh - BAND)),$ew,$BAND left:$id:$rgb:$bx,$ey,$BAND,$eh right:$id:$rgb:$((bx + bw - BAND)),$ey,$BAND,$eh"
      # The middle half of the tag, where the tag colour shows between the glyphs.
      labels="$labels $label:$id:$rgb:$((lx + lw / 4)),$((ly + lh / 4)),$((lw / 2)),$((lh / 2))"
    done
    # shellcheck disable=SC2086 # shapes is a list of shape arguments.
    if ! gstreamer_rgba_shape_check "$out" "$k" "$width" "$height" 24 1 "$bg_rgb" $shapes; then
      failed="the inside of a box or the frame outside the boxes and labels changed: $GSTREAMER_SHAPE_REASON"
      break
    fi
    for edge in $edges; do
      if ! gstreamer_rgba_edge_band_check "$out" "$k" "$width" "$height" "$bg_rgb" "$edge" "$case_id frame $k"; then
        failed="frame $k: $GSTREAMER_EDGE_REASON (box from the metadata)"
        break
      fi
    done
    [ -n "$failed" ] && break
    for tag in $labels; do
      label=$(field_get : "$tag" 1); id=$(field_get : "$tag" 2)
      rgb=$(field_get : "$tag" 3); rect=$(field_get : "$tag" 4)
      tol=$(gstreamer_rgb_midpoint_tolerance "$rgb" "$bg_rgb")
      cov=$(gstreamer_rgba_color_coverage "$out" "$k" "$width" "$height" "$tol" "$rgb" "$rect") || cov="0 0"
      # shellcheck disable=SC2086 # cov is six numbers.
      set -- $cov
      log_info "$case_id frame $k: label '$label' of box $id, middle of the tag $rect: $1 of $2 pixels within $tol of R/G/B $rgb"
      if [ "$2" -eq 0 ] || [ $(($1 * 5)) -lt "$2" ]; then
        failed="frame $k: the label tag of box $id ('$label') is missing at $rect: $1 of $2 pixels hold the box colour R/G/B $rgb, expected at least a fifth"
        break
      fi
    done
    [ -n "$failed" ] && break
    k=$((k + 1))
  done
  if [ -n "$failed" ]; then
    test_result_record FAIL "$case_id: $failed, see $out"
    continue
  fi
  test_result_record PASS "$case_id: $meta_frames frames, every box from the metadata outlined in its colour with its label tag on its own frame, box insides and the rest of the frame unchanged"
  rm -f "${out:?}"
done

test_result_finish
