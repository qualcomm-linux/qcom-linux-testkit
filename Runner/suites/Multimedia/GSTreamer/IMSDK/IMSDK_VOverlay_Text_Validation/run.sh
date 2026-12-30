#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VOverlay_Text_Validation: qtivoverlay draws the text strings set
# through its strings property on a solid RGBA background. Each string must
# be drawn in its colour at its position, as glyphs that span most of the
# string length at the requested font size, and nothing may be drawn
# outside the text areas, on the first and the last frame. A string too
# long for the text blit at the requested size is drawn smaller and scaled
# back, so it must still cover the same area.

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

TESTNAME="IMSDK_VOverlay_Text_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CASES="640x480:40,40,32,TESTKIT 1280x720:100,300,48,QUALCOMM+700,520,32,Overlay2 1920x1080:200,100,64,LINUX+1100,800,40,IMSDK2026 640x480:20,300,80,LONGERSTRINGTEXT"
COLORS="0xE03040FF 0x30D0C0FF"
BACKGROUND="0x307050"
FRAMES=4
TIMEOUT=90
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --cases "c1 c2"        WIDTHxHEIGHT:X,Y,FONTSIZE,TEXT[+X,Y,FONTSIZE,TEXT] entries, one or two
                         strings of letters and digits per frame (default "$CASES")
  --colors "c1 c2"       Opaque 0xRRGGBBFF colours of the first and second string (default "$COLORS")
  --background 0xRRGGBB  Background colour (default $BACKGROUND)
  --frames N             Frames per pipeline (default $FRAMES)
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
    --cases|--colors|--background|--frames|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --cases) CASES="$2" ;;
        --colors) COLORS="$2" ;;
        --background) BACKGROUND="$2" ;;
        --frames) FRAMES="$2" ;;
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
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
if [ ${#BACKGROUND} -ne 8 ] || ! bg_rgb=$(gstreamer_hex_rgb "$BACKGROUND"); then
  test_result_finish FAIL "--background takes 0xRRGGBB (got '$BACKGROUND')"
fi
# shellcheck disable=SC2086 # COLORS is a list of colours.
set -- $COLORS
[ $# -eq 2 ] || test_result_finish FAIL "--colors takes two 0xRRGGBBFF colours (got '$COLORS')"
for color in "$@"; do
  printf '%s\n' "$color" | grep -Eq '^0x[0-9A-Fa-f]{6}FF$' ||
    test_result_finish FAIL "--colors takes opaque 0xRRGGBBFF colours, translucent text is blended with the background (got '$color')"
done
[ -n "$CASES" ] || test_result_finish FAIL "--cases must not be empty"
for kase in $CASES; do
  printf '%s\n' "$kase" | grep -Eq '^[0-9]+x[0-9]+:[0-9]+,[0-9]+,[0-9]+,[A-Za-z0-9]{2,32}(\+[0-9]+,[0-9]+,[0-9]+,[A-Za-z0-9]{2,32})?$' ||
    test_result_finish FAIL "--cases takes WIDTHxHEIGHT:X,Y,FONTSIZE,TEXT[+X,Y,FONTSIZE,TEXT] entries, TEXT 2 to 32 letters or digits (got '$kase')"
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
log_info "String colours: $COLORS, background $BACKGROUND (R/G/B $bg_rgb), $FRAMES frames, timeout ${TIMEOUT}s"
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
gstreamer_inspect_has_property "$OUT_DIR/qtivoverlay.inspect.txt" strings ||
  test_result_finish FAIL "qtivoverlay has no strings property, see $OUT_DIR/qtivoverlay.inspect.txt"
gstreamer_need_elements "install gst-plugins-base (videotestsrc, videoconvert) and gst-plugins-imsdk-oss (qtivtransform)" videotestsrc videoconvert qtivtransform filesink
command -v od >/dev/null 2>&1 ||
  test_result_finish SKIP "Reading frame pixels needs od (coreutils or BusyBox), it is not installed"
if command -v fc-list >/dev/null 2>&1; then
  log_info "Fonts known to fontconfig: $(fc-list 2>/dev/null | wc -l | tr -d ' '), first: $(fc-list 2>/dev/null | head -n 1)"
else
  log_info "fc-list is not installed, the font qtivoverlay uses is not listed"
fi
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
  strings=$(printf '%s' "${kase#*:}" | tr '+' ' ')
  case_id="case${index}_${size}_$(printf '%s' "$strings" | wc -w | tr -d ' ')str"
  if ! is_decimal_in_range "$width" 64 7680 || ! is_decimal_in_range "$height" 64 4320 || [ $((width % 2)) -ne 0 ] || [ $((height % 2)) -ne 0 ]; then
    test_result_record FAIL "$case_id: frame size $size must be even, 64x64 to 7680x4320"
    continue
  fi
  prop=""
  shapes=""
  areas=""
  n=0
  bad_str=""
  for str in $strings; do
    n=$((n + 1))
    tx=$(field_get , "$str" 1); ty=$(field_get , "$str" 2)
    fs=$(field_get , "$str" 3); text=$(field_get , "$str" 4)
    len=${#text}
    # The glyphs of a string of len characters at font size fs fit in
    # len x fs by 1.25 x fs from the position (cairo draws the baseline at
    # 4/5 of the font size, descenders stay above 1.25 x fs).
    aw=$((len * fs)); ah=$((fs * 5 / 4))
    [ $((tx + aw)) -gt "$width" ] && aw=$((width - tx))
    [ $((ty + ah)) -gt "$height" ] && ah=$((height - ty))
    if ! is_decimal_in_range "$fs" 8 256 || [ "$aw" -lt "$fs" ] || [ "$ah" -lt $((fs * 9 / 10)) ]; then
      bad_str="$str"
      break
    fi
    # shellcheck disable=SC2086 # COLORS is a list of colours.
    set -- $COLORS
    shift $((n - 1))
    color=$1
    rgb=$(gstreamer_hex_rgb "$color")
    prop="$prop${prop:+,}(structure)\"Text$n,contents=\\\"$text\\\",fontsize=$fs,position=<$tx,$ty>,color=$color;\""
    shapes="$shapes rect:$tx,$ty,$aw,$ah=-"
    areas="$areas $n:$rgb:$len:$fs:$tx,$ty,$aw,$ah"
  done
  if [ -n "$bad_str" ]; then
    test_result_record FAIL "$case_id: string $bad_str needs a font size of 8 to 256 and room in the ${size} frame for one character width and 0.9 x the font size"
    continue
  fi
  out="$OUT_DIR/$case_id.rgba"
  rm -f "${out:?}"
  log_info "--- $case_id: ${size} background $BACKGROUND, strings $strings"
  caps="video/x-raw,format=RGBA,width=$width,height=$height,framerate=30/1"
  pipe="videotestsrc num-buffers=$FRAMES pattern=solid-color foreground-color=0xFF$(printf '%s' "$BACKGROUND" | cut -c3-8) ! $caps ! $GSTREAMER_VOVERLAY_FEED ! $caps ! qtivoverlay name=dut strings={$prop} ! video/x-raw,format=RGBA ! $GSTREAMER_VOVERLAY_PACK ! filesink location=$out"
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
      failed="frame $frame: pixels outside the text areas are not the background: $GSTREAMER_SHAPE_REASON"
      break
    fi
    for area in $areas; do
      n=$(field_get : "$area" 1); rgb=$(field_get : "$area" 2)
      len=$(field_get : "$area" 3); fs=$(field_get : "$area" 4); rect=$(field_get : "$area" 5)
      tol=$(gstreamer_rgb_midpoint_tolerance "$rgb" "$bg_rgb")
      if ! cov=$(gstreamer_rgba_color_coverage "$out" "$frame" "$width" "$height" "$tol" "$rgb" "$rect"); then
        failed="frame $frame: cannot read the text area $rect of string $n"
        break
      fi
      # shellcheck disable=SC2086 # cov is six numbers.
      set -- $cov
      span=0; rows=0
      if [ "$3" -ge 0 ]; then
        span=$(($5 - $3 + 1)); rows=$(($6 - $4 + 1))
      fi
      # Every glyph stroke is at least fs/8 wide and tall, so the string
      # holds at least len x fs x fs / 16 pixels of its colour; its glyphs
      # run over more than (len - 1) x 0.4 x fs, and at least half the
      # font size high. The first glyph starts at the position: within
      # fs/4 to the right (its side bearing) and 3/10 fs down (the
      # baseline is at 4/5 of the font size, capitals are about 0.7 fs).
      min_px=$((len * fs * fs / 16)); min_span=$(((len - 1) * fs * 2 / 5)); min_rows=$((fs / 2))
      ax=$(field_get , "$rect" 1); ay=$(field_get , "$rect" 2)
      dx=$(($3 - ax)); dy=$(($4 - ay))
      log_info "$case_id frame $frame: string $n area $rect: $1 of $2 pixels within $tol of R/G/B $rgb (needs $min_px), glyphs span ${span}x$rows pixels (needs ${min_span}x$min_rows) from offset $dx,$dy (needs up to $((fs / 4)),$((fs * 3 / 10)))"
      if [ "$1" -lt "$min_px" ] || [ "$span" -lt "$min_span" ] || [ "$rows" -lt "$min_rows" ]; then
        failed="frame $frame: string $n is not drawn in $(printf '%s' "$rgb" | tr '/' ' ') at $rect: $1 pixels of its colour (needs $min_px), glyphs ${span}x$rows (needs ${min_span}x$min_rows)"
        break
      fi
      if [ "$dx" -gt $((fs / 4)) ] || [ "$dy" -gt $((fs * 3 / 10)) ]; then
        failed="frame $frame: string $n starts at offset $dx,$dy from its position <$ax,$ay>, more than $((fs / 4)),$((fs * 3 / 10)) pixels away for font size $fs"
        break
      fi
    done
    [ -n "$failed" ] && break
  done
  if [ -n "$failed" ]; then
    test_result_record FAIL "$case_id: $failed, see $out"
    continue
  fi
  test_result_record PASS "$case_id: $FRAMES frames ${size}, every string drawn in its colour across its length, nothing drawn outside the text areas"
  rm -f "${out:?}"
done

test_result_finish
