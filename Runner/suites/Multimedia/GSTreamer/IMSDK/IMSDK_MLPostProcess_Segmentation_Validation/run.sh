#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_MLPostProcess_Segmentation_Validation: chains qtimlvconverter
# into qtimlpostprocess with the deeplab-argmax segmentation module and
# checks the drawn mask. A solid colour becomes a FLOAT32 tensor of its
# three channel values, so every tensor element has the same class, the
# index of the largest channel in tensor order. The mask frame has the
# tensor size and must hold the colour of that class from the labels file
# over the image region of the tensor and stay transparent over the
# padding. The subpixel-layout reverse case moves the class to another
# label, and a 2:1 input with top-left and centre dispositions checks that
# the padding is not segmented and that the mask sits on the image.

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

TESTNAME="IMSDK_MLPostProcess_Segmentation_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CASES="0xC04020:regular:top-left:4x3 0x30B050:regular:top-left:4x3 0x2050D0:regular:top-left:4x3 0xC04020:reverse:top-left:4x3 0x2050D0:regular:top-left:2x1 0x2050D0:regular:centre:2x1"
LABEL_COLORS="0x20C0A0FF 0xD04080FF 0x6020E0FF"
FRAMES=4
TOLERANCE=4
BORDER=2
TIMEOUT=60
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --cases "c1 c2"        COLOR:SUBPIXEL:DISPOSITION:ASPECT entries: COLOR 0xRRGGBB, SUBPIXEL
                         regular or reverse, DISPOSITION top-left or centre, ASPECT 4x3
                         (320x240 into a 256x192 tensor) or 2x1 (320x160 into 256x256)
                         (default "$CASES")
  --label-colors "c0 c1 c2"
                         0xRRGGBBAA colours of classes 0, 1 and 2 (default "$LABEL_COLORS")
  --frames N             Frames per pipeline (default $FRAMES)
  --tolerance N          Largest channel difference of a mask pixel (default $TOLERANCE)
  --border N             Unchecked pixels at the inner mask edge (default $BORDER)
  --timeout SEC          Bound for each pipeline (default $TIMEOUT)
  --require 0|1          1 = FAIL instead of SKIP when an element or the module is missing
  --install 0|1          0 = never install IMSDK packages on Debian/Ubuntu (default 1)
  --out-dir DIR          Evidence directory without spaces (default ./logs_$TESTNAME)
USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --cases|--label-colors|--frames|--tolerance|--border|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --cases) CASES="$2" ;;
        --label-colors) LABEL_COLORS="$2" ;;
        --frames) FRAMES="$2" ;;
        --tolerance) TOLERANCE="$2" ;;
        --border) BORDER="$2" ;;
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
is_decimal_in_range "$BORDER" 0 16 || test_result_finish FAIL "--border takes 0 to 16 pixels (got '$BORDER')"
is_decimal_in_range "$TOLERANCE" 0 60 || test_result_finish FAIL "--tolerance takes 0 to 60 (got '$TOLERANCE')"
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
[ -n "$CASES" ] || test_result_finish FAIL "--cases must not be empty"
hex2='[0-9A-Fa-f][0-9A-Fa-f]'
for kase in $CASES; do
  printf '%s\n' "$kase" | grep -Eq "^0x($hex2){3}:(regular|reverse):(top-left|centre):(4x3|2x1)\$" ||
    test_result_finish FAIL "--cases takes 0xRRGGBB:regular|reverse:top-left|centre:4x3|2x1 entries (got '$kase')"
  # The class is the largest channel, so the two largest channels must be
  # clearly apart or rounding in the conversion could pick the other one.
  gap=$(printf '%d %d %d\n' "0x$(printf '%s' "$kase" | cut -c3-4)" "0x$(printf '%s' "$kase" | cut -c5-6)" "0x$(printf '%s' "$kase" | cut -c7-8)" |
    awk '{ a = $1; b = $2; c = $3; if (b > a) { t = a; a = b; b = t } if (c > a) { t = a; a = c; c = t } if (c > b) b = c; print a - b }')
  [ "$gap" -gt 16 ] ||
    test_result_finish FAIL "--cases colour in '$kase': the largest channel must exceed the second largest by more than 16 (difference $gap), so the class is unambiguous"
done
# shellcheck disable=SC2086 # LABEL_COLORS is a list of colours.
set -- $LABEL_COLORS
if [ $# -ne 3 ]; then
  test_result_finish FAIL "--label-colors takes three 0xRRGGBBAA colours, one per class (got '$LABEL_COLORS')"
fi
for color in "$@"; do
  printf '%s\n' "$color" | grep -Eq "^0x($hex2){3}FF\$" ||
    test_result_finish FAIL "--label-colors takes opaque 0xRRGGBBFF colours, a translucent mask is blended with the cleared frame (got '$color')"
done
if [ "$1" = "$2" ] || [ "$1" = "$3" ] || [ "$2" = "$3" ]; then
  test_result_finish FAIL "--label-colors must be three different colours, otherwise a wrong class could match (got '$LABEL_COLORS')"
fi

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
log_info "Class colours 0/1/2: $LABEL_COLORS, $FRAMES frames, tolerance $TOLERANCE, unchecked mask edge $BORDER pixels, timeout ${TIMEOUT}s"
log_info "Evidence: $OUT_DIR"

# Seed the clock before the first step: the target can boot at 1970 or at the
# image build date, and wall-clock stamps are what ties this log to the rest.
ensure_reasonable_clock || log_warn "System clock is still implausible: $(date 2>/dev/null)"
wait_for_time_sync 20 || log_warn "Continuing with an unsynchronized clock: $(date -u 2>/dev/null)"

for elem in qtimlvconverter qtimlpostprocess; do
  gstreamer_imsdk_element_ready "$elem" "$INSTALL" "$OUT_DIR/$elem.inspect.txt" "" "" ""
  case $? in
    0) ;;
    1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
    *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
  esac
done
modules=" $(gstreamer_inspect_enum_nicks "$OUT_DIR/qtimlpostprocess.inspect.txt" module | tr '\n' ' ') "
log_info "qtimlpostprocess modules:$modules"
module_files=$(gstreamer_imsdk_module_files qtimlpostprocess)
if [ -n "$module_files" ]; then
  log_info "qtimlpostprocess module files:"
  printf '%s\n' "$module_files" | sed 's/^/  /'
else
  log_info "qtimlpostprocess module files: none under <libdir>/imsdk/qtimlpostprocess/modules"
fi
# none and embeddings are built into the element (ml-post-process-engine.cc),
# every other module is a file in the modules directory. A plugin with no
# module file is installed but cannot post-process any tensor. The check
# needs the parsed enum, which always lists none.
if [ "${modules#* none }" != "$modules" ] &&
  ! printf '%s\n' "$modules" | tr ' ' '\n' | grep -q -v -x -e '' -e none -e embeddings; then
  test_result_finish FAIL "qtimlpostprocess is installed but has no post-processing module (it offers only the built-in entries '$(printf '%s' "$modules" | tr -s ' ' | sed 's/^ //; s/ $//')' and no module file is under <libdir>/imsdk/qtimlpostprocess/modules), so it cannot post-process any tensor: the modules package of the plugin is not installed (Yocto: gst-plugins-imsdk-oss-qtimlpostprocess-modules)"
fi
case "$modules" in
  *" deeplab-argmax "*) ;;
  *) test_result_finish_unavailable "$REQUIRE" "qtimlpostprocess on this image has no deeplab-argmax module (offers:$modules), it is built from gst-plugin-mlpostprocess/modules/image-segmentation into imsdk/qtimlpostprocess/modules" ;;
esac
layouts=" $(gstreamer_inspect_enum_nicks "$OUT_DIR/qtimlvconverter.inspect.txt" subpixel-layout | tr '\n' ' ') "
dispositions=" $(gstreamer_inspect_enum_nicks "$OUT_DIR/qtimlvconverter.inspect.txt" image-disposition | tr '\n' ' ') "
gstreamer_need_elements "install gst-plugins-base (videotestsrc)" videotestsrc filesink
command -v od >/dev/null 2>&1 ||
  test_result_finish SKIP "Reading mask pixels needs od (coreutils or BusyBox), it is not installed"

labels="$OUT_DIR/labels.json"
# shellcheck disable=SC2086 # LABEL_COLORS is a list of colours.
gstreamer_ml_labels_write "$labels" $LABEL_COLORS ||
  test_result_finish FAIL "Cannot write the labels file $labels"
log_info "Labels file $labels: $(cat "$labels")"

index=0
for kase in $CASES; do
  index=$((index + 1))
  # Split COLOR:SUBPIXEL:DISPOSITION:ASPECT, without touching IFS
  set -- "$(field_get : "$kase" 1)" "$(field_get : "$kase" 2)" "$(field_get : "$kase" 3)" "$(field_get : "$kase" 4)"
  color=$1; subpixel=$2; disposition=$3; aspect=$4
  case_id="case${index}_${color}_${subpixel}_${disposition}_$aspect"
  case "$layouts" in
    *" $subpixel "*) ;;
    *) test_result_record SKIP "$case_id: qtimlvconverter has no subpixel-layout '$subpixel' (offers:$layouts)"; continue ;;
  esac
  case "$dispositions" in
    *" $disposition "*) ;;
    *) test_result_record SKIP "$case_id: qtimlvconverter has no image-disposition '$disposition' (offers:$dispositions)"; continue ;;
  esac
  # Tensor and mask sizes and the image region in the mask frame.
  if [ "$aspect" = 4x3 ]; then
    in_w=320; in_h=240; t_w=256; t_h=192
    region="0,0,$t_w,$t_h"
  else
    in_w=320; in_h=160; t_w=256; t_h=256
    top=0
    [ "$disposition" = centre ] && top=$((t_h / 4))
    region="0,$top,$t_w,$((t_h / 2))"
  fi
  r=$(printf '%d' "0x$(printf '%s' "$color" | cut -c3-4)")
  g=$(printf '%d' "0x$(printf '%s' "$color" | cut -c5-6)")
  b=$(printf '%d' "0x$(printf '%s' "$color" | cut -c7-8)")
  if [ "$subpixel" = regular ]; then
    class=$(gstreamer_ml_argmax "$r/$g/$b")
  else
    class=$(gstreamer_ml_argmax "$b/$g/$r")
  fi
  # shellcheck disable=SC2086 # LABEL_COLORS is a list of colours.
  set -- $LABEL_COLORS
  shift "$class"
  label_rgba=$(printf '%d/%d/%d/%d' "0x$(printf '%s' "$1" | cut -c3-4)" "0x$(printf '%s' "$1" | cut -c5-6)" "0x$(printf '%s' "$1" | cut -c7-8)" "0x$(printf '%s' "$1" | cut -c9-10)")
  out="$OUT_DIR/$case_id.rgba"
  rm -f "${out:?}"
  log_info "--- $case_id: ${in_w}x$in_h colour R G B $r $g $b, tensor channels $subpixel, class $class (colour $1 = R/G/B/A $label_rgba) over $region of the ${t_w}x$t_h mask, transparent elsewhere"
  pipe="videotestsrc num-buffers=$FRAMES pattern=solid-color foreground-color=0xFF$(printf '%s' "$color" | cut -c3-8) ! video/x-raw,format=RGBA,width=$in_w,height=$in_h,framerate=30/1 ! qtimlvconverter name=conv subpixel-layout=$subpixel image-disposition=$disposition ! neural-network/tensors,type=FLOAT32,dimensions=<<1,$t_h,$t_w,3>> ! qtimlpostprocess name=dut module=deeplab-argmax labels=$labels ! video/x-raw,format=RGBA ! filesink location=$out"
  log_info "$case_id: gst-launch-1.0 $pipe"
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$case_id.log" "$pipe"; then
    tail -n 15 "$OUT_DIR/$case_id.log" | sed "s/^/[$case_id] /"
    test_result_record FAIL "$case_id: qtimlvconverter ! qtimlpostprocess pipeline failed: $GSTREAMER_RUN_REASON, see $OUT_DIR/$case_id.log"
    continue
  fi
  caps=$(gstreamer_log_pad_caps "$OUT_DIR/$case_id.log" dut src)
  log_info "$case_id: qtimlpostprocess src caps: ${caps:-none reported}"
  if [ -n "$caps" ]; then
    caps_w=$(gstreamer_caps_field "$caps" width)
    caps_h=$(gstreamer_caps_field "$caps" height)
    if [ "$caps_w" != "$t_w" ] || [ "$caps_h" != "$t_h" ]; then
      test_result_record FAIL "$case_id: the mask frame is ${caps_w:-?}x${caps_h:-?}, not the ${t_w}x$t_h tensor size: $caps"
      continue
    fi
  else
    log_warn "$case_id: the mask caps were not reported, the frame size is checked from the file size only"
  fi
  gstreamer_tensor_regions_check "$out" u8 nhwc "$t_w" "$t_h" 4 1 all "$TOLERANCE" "$BORDER" 0/0/0/0 "$region=$label_rgba"
  check_rc=$?
  if [ "$check_rc" -eq 0 ] && [ "$GSTREAMER_TENSOR_FRAMES" -ne "$FRAMES" ]; then
    test_result_record FAIL "$case_id: $GSTREAMER_TENSOR_FRAMES mask frames written for $FRAMES input frames, see $OUT_DIR/$case_id.log"
    continue
  fi
  case $check_rc in
    0) ;;
    2)
      test_result_record FAIL "$case_id: the mask is not class $class ($1) over $region and transparent elsewhere: $GSTREAMER_TENSOR_REASON, see $out"
      continue
      ;;
    *)
      test_result_record FAIL "$case_id: $GSTREAMER_TENSOR_REASON"
      continue
      ;;
  esac
  test_result_record PASS "$case_id: $FRAMES mask frames ${t_w}x$t_h, class $class colour over $region, transparent elsewhere ($GSTREAMER_TENSOR_REASON)"
  rm -f "${out:?}"
done

test_result_finish
