#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_MetaMux_Detection_Roundtrip_Validation: qtimetamux in async mode
# attaches one line of serialized detection boxes to each video frame, in
# order, and qtimlmetaextractor serializes the attached boxes again. Every
# frame must come out with its own boxes: the label, id, confidence and
# colour unchanged and the rectangle scaled to pixels, clamped to the frame
# and back, with the frame timestamp. Once the metadata stream has ended
# the remaining frames must carry no boxes.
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

TESTNAME="IMSDK_MetaMux_Detection_Roundtrip_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
# One entry per frame, boxes joined with '+': two boxes, a dotted label,
# three boxes, a box that runs past the right and bottom frame edge.
META="person:1:90:0xE03040FF:0.1,0.2,0.3,0.25 person:1:91.5:0xE03040FF:0.12,0.21,0.3,0.25+car:2:70:0x30D0C0FF:0.55,0.5,0.2,0.15 traffic.light:3:55.25:0xF0C020FF:0.8,0.05,0.07,0.2 car:2:72:0x30D0C0FF:0.6,0.52,0.2,0.15+bus:4:66:0x4030E0FF:0.03,0.6,0.35,0.3+dog:5:40:0x20E020FF:0.45,0.1,0.1,0.1 edge:6:99:0xE03040FF:0.85,0.8,0.3,0.4 person:1:88:0xE03040FF:0.14,0.22,0.3,0.25"
CASES="640x480:RGBA 1920x1080:NV12"
EXTRA_FRAMES=2
TIMEOUT=60
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --meta "f0 f1 ..."     Boxes of each frame, LABEL:ID:CONFIDENCE:0xRRGGBBAA:X,Y,W,H joined with
                         '+', LABEL starting with a letter, the rectangle relative to the frame
                         (default: 6 frames of 1 to 3
                         boxes, a dotted label and a box past the frame edge)
  --cases "c1 c2"        WIDTHxHEIGHT:FORMAT video cases, FORMAT RGBA or NV12 (default "$CASES")
  --extra-frames N       Frames after the metadata stream ended, they must carry no boxes (default $EXTRA_FRAMES)
  --timeout SEC          Bound for each pipeline (default $TIMEOUT)
  --require 0|1          1 = FAIL instead of SKIP when qtimetamux or qtimlmetaextractor is not installed
  --install 0|1          0 = never install IMSDK packages on Debian/Ubuntu (default 1)
  --out-dir DIR          Evidence directory without spaces (default ./logs_$TESTNAME)
USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --meta|--cases|--extra-frames|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --meta) META="$2" ;;
        --cases) CASES="$2" ;;
        --extra-frames) EXTRA_FRAMES="$2" ;;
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
is_decimal_in_range "$EXTRA_FRAMES" 0 1000 || test_result_finish FAIL "--extra-frames takes 0 to 1000 (got '$EXTRA_FRAMES')"
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
[ -n "$META" ] || test_result_finish FAIL "--meta must not be empty"
meta_frames=0
for entry in $META; do
  meta_frames=$((meta_frames + 1))
  for box in $(printf '%s' "$entry" | tr '+' ' '); do
    gstreamer_mlmeta_box_valid "$box" ||
      test_result_finish FAIL "--meta takes LABEL:ID:CONFIDENCE:0xRRGGBBAA:X,Y,W,H boxes joined with '+' (got '$box')"
  done
done
[ -n "$CASES" ] || test_result_finish FAIL "--cases must not be empty"
for kase in $CASES; do
  printf '%s\n' "$kase" | grep -Eq '^[0-9]+x[0-9]+:(RGBA|NV12)$' ||
    test_result_finish FAIL "--cases takes WIDTHxHEIGHT:RGBA or WIDTHxHEIGHT:NV12 (got '$kase')"
done
frames=$((meta_frames + EXTRA_FRAMES))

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
log_info "Cases: $CASES, $meta_frames frames with metadata and $EXTRA_FRAMES without, timeout ${TIMEOUT}s"
log_info "Metadata per frame: $META"
log_info "Evidence: $OUT_DIR"

for element in qtimetamux qtimlmetaextractor; do
  gstreamer_imsdk_element_ready "$element" "$INSTALL" "$OUT_DIR/$element.inspect.txt" "" "" ""
  case $? in
    0) ;;
    1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
    *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
  esac
done
gstreamer_inspect_has_property "$OUT_DIR/qtimetamux.inspect.txt" mode ||
  test_result_finish FAIL "qtimetamux has no mode property, see $OUT_DIR/qtimetamux.inspect.txt"
gstreamer_need_elements "install gst-plugins-base (videotestsrc) and the GStreamer core elements" videotestsrc filesrc filesink

# The metadata stream: one line per frame with the timestamp of the frame
# at 30 fps. Async mode attaches the lines in order, whatever the stamps.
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
log_info "Metadata stream ($meta_file), first line: $(head -n 1 "$meta_file")"

index=0
for kase in $CASES; do
  index=$((index + 1))
  size=${kase%%:*}
  fmt=${kase#*:}
  width=${size%x*}
  height=${size#*x}
  case_id="case${index}_${size}_$fmt"
  out="$OUT_DIR/$case_id.txt"
  parsed="$OUT_DIR/$case_id.parsed.txt"
  rm -f "${out:?}" "${parsed:?}"
  pipe="videotestsrc num-buffers=$frames ! video/x-raw,format=$fmt,width=$width,height=$height,framerate=30/1 ! qtimetamux name=mux mode=async ! qtimlmetaextractor ! text/x-raw,format=utf8 ! filesink location=$out filesrc location=$meta_file ! text/x-raw,format=utf8 ! mux.data_0"
  log_info "--- $case_id: gst-launch-1.0 $pipe"
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$case_id.log" "$pipe"; then
    tail -n 15 "$OUT_DIR/$case_id.log" | sed "s/^/[$case_id] /"
    test_result_record FAIL "$case_id: the metamux and extractor pipeline failed: $GSTREAMER_RUN_REASON, see $OUT_DIR/$case_id.log"
    continue
  fi
  grep -E 'WARN|ERROR' "$OUT_DIR/$case_id.log" | grep -iE 'metamux|metaextractor' | head -n 5 | sed "s/^/[$case_id] /"
  if ! gstreamer_mlmeta_detection_parse "$out" >"$parsed"; then
    test_result_record FAIL "$case_id: qtimlmetaextractor wrote no output file $out"
    continue
  fi
  lines=$(grep -c '^[FX] ' "$parsed")
  if [ "$lines" != "$frames" ]; then
    grep -E '^[FX] ' "$parsed" | head -n 20 | sed "s/^/[$case_id] got: /"
    test_result_record FAIL "$case_id: qtimlmetaextractor wrote $lines lines for $frames frames, see $out"
    continue
  fi
  failed=""
  k=0
  while [ "$k" -lt "$frames" ]; do
    boxes=""
    if [ "$k" -lt "$meta_frames" ]; then
      # shellcheck disable=SC2086 # META is a list of frame entries.
      set -- $META
      shift "$k"
      boxes=$(printf '%s' "$1" | tr '+' ' ')
    fi
    want_ts=$(gstreamer_frame_pts_ns "$k" 30 1)
    got_ts=$(awk -v f="$k" '$1 == "F" && $2 == f { print $3 }' "$parsed")
    # shellcheck disable=SC2086 # boxes is a list of box arguments.
    if ! gstreamer_mlmeta_boxes_match "$parsed" "$k" "$width" "$height" $boxes; then
      failed=$GSTREAMER_MLMETA_REASON
      break
    fi
    if [ "$got_ts" != "$want_ts" ]; then
      failed="frame $k carries timestamp ${got_ts:-none}, expected the frame timestamp $want_ts"
      break
    fi
    log_info "$case_id frame $k: timestamp $got_ts, $(grep -c "^B $k " "$parsed") boxes as expected: $(grep "^B $k " "$parsed" | cut -d' ' -f3- | tr '\n' ';')"
    k=$((k + 1))
  done
  if [ -n "$failed" ]; then
    grep -E "^[FBX] $k " "$parsed" | sed "s/^/[$case_id] got: /"
    test_result_record FAIL "$case_id: $failed, see $out"
    continue
  fi
  test_result_record PASS "$case_id: $frames frames, the boxes of each of the $meta_frames metadata lines came back on their own frame with the frame timestamp, the $EXTRA_FRAMES frames after the metadata ended carry none"
done

test_result_finish
