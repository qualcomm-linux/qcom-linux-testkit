#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_MetaMux_Sync_Validation: qtimetamux in sync mode matches metadata
# to frames by timestamp. Detection boxes are sent for frames 0, 3 and 6
# only, with a stale entry stamped between frames 3 and 4. A frame whose
# timestamp matches an entry within 1 ms must carry that entry's boxes; a
# frame without a matching entry must keep the boxes of the last matched
# entry (the metadata stays until it is updated); the stale entry is older
# than the next frame and must be dropped, never attached. The boxes come
# back through qtimlmetaextractor with the frame timestamp.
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

TESTNAME="IMSDK_MetaMux_Sync_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
BOX_A="person:1:90:0xE03040FF:0.1,0.2,0.3,0.25"
BOX_B="car:2:70:0x30D0C0FF:0.55,0.5,0.2,0.15"
BOX_STALE="stale:9:10:0xF0C020FF:0.8,0.05,0.07,0.2"
BOX_C="bus:4:66:0x4030E0FF:0.03,0.6,0.35,0.3"
FRAMES=9
CASES="640x480:RGBA 1920x1080:NV12"
LATENCY_MS=1000
TIMEOUT=60
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --cases "c1 c2"        WIDTHxHEIGHT:FORMAT video cases, FORMAT RGBA or NV12 (default "$CASES")
  --latency-ms N         qtimetamux latency: how long a frame may wait for its metadata beyond
                         its due time (default $LATENCY_MS)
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
    --cases|--latency-ms|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --cases) CASES="$2" ;;
        --latency-ms) LATENCY_MS="$2" ;;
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
is_decimal_in_range "$LATENCY_MS" 0 60000 || test_result_finish FAIL "--latency-ms takes 0 to 60000 (got '$LATENCY_MS')"
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
[ -n "$CASES" ] || test_result_finish FAIL "--cases must not be empty"
for kase in $CASES; do
  printf '%s\n' "$kase" | grep -Eq '^[0-9]+x[0-9]+:(RGBA|NV12)$' ||
    test_result_finish FAIL "--cases takes WIDTHxHEIGHT:RGBA or WIDTHxHEIGHT:NV12 (got '$kase')"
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
log_info "Cases: $CASES, $FRAMES frames at 30 fps, metadata for frames 0, 3 and 6 and a stale entry 10 ms after frame 3, latency ${LATENCY_MS} ms, timeout ${TIMEOUT}s"
log_info "Evidence: $OUT_DIR"

for element in qtimetamux qtimlmetaextractor; do
  gstreamer_imsdk_element_ready "$element" "$INSTALL" "$OUT_DIR/$element.inspect.txt" "" "" ""
  case $? in
    0) ;;
    1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
    *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
  esac
done
for prop in mode latency; do
  gstreamer_inspect_has_property "$OUT_DIR/qtimetamux.inspect.txt" "$prop" ||
    test_result_finish FAIL "qtimetamux has no $prop property, see $OUT_DIR/qtimetamux.inspect.txt"
done
gstreamer_need_elements "install gst-plugins-base (videotestsrc) and the GStreamer core elements" videotestsrc filesrc filesink

ts0=$(gstreamer_frame_pts_ns 0 30 1)
ts3=$(gstreamer_frame_pts_ns 3 30 1)
ts6=$(gstreamer_frame_pts_ns 6 30 1)
meta_file="$OUT_DIR/metadata.txt"
if ! { gstreamer_mlmeta_detection_line "$ts0" "$BOX_A" &&
    gstreamer_mlmeta_detection_line "$ts3" "$BOX_B" &&
    gstreamer_mlmeta_detection_line $((ts3 + 10000000)) "$BOX_STALE" &&
    gstreamer_mlmeta_detection_line "$ts6" "$BOX_C"; } >"$meta_file"; then
  test_result_finish FAIL "Cannot build the metadata stream $meta_file"
fi
log_info "Metadata stream ($meta_file): entries at $ts0, $ts3, $((ts3 + 10000000)) (stale) and $ts6 ns"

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
  pipe="videotestsrc num-buffers=$FRAMES ! video/x-raw,format=$fmt,width=$width,height=$height,framerate=30/1 ! qtimetamux name=mux mode=sync latency=$((LATENCY_MS * 1000000)) ! qtimlmetaextractor ! text/x-raw,format=utf8 ! filesink location=$out filesrc location=$meta_file ! text/x-raw,format=utf8 ! mux.data_0"
  log_info "--- $case_id: gst-launch-1.0 $pipe"
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/$case_id.log" "$pipe"; then
    tail -n 15 "$OUT_DIR/$case_id.log" | sed "s/^/[$case_id] /"
    test_result_record FAIL "$case_id: the sync metamux and extractor pipeline failed: $GSTREAMER_RUN_REASON, see $OUT_DIR/$case_id.log"
    continue
  fi
  grep -E 'WARN|ERROR' "$OUT_DIR/$case_id.log" | grep -iE 'metamux|metaextractor' | head -n 5 | sed "s/^/[$case_id] /"
  if ! gstreamer_mlmeta_detection_parse "$out" >"$parsed"; then
    test_result_record FAIL "$case_id: qtimlmetaextractor wrote no output file $out"
    continue
  fi
  lines=$(grep -c '^[FX] ' "$parsed")
  if [ "$lines" != "$FRAMES" ]; then
    grep -E '^[FX] ' "$parsed" | head -n 20 | sed "s/^/[$case_id] got: /"
    test_result_record FAIL "$case_id: qtimlmetaextractor wrote $lines lines for $FRAMES frames, see $out"
    continue
  fi
  failed=""
  k=0
  while [ "$k" -lt "$FRAMES" ]; do
    if [ "$k" -lt 3 ]; then
      box=$BOX_A; why="entry of frame 0"
    elif [ "$k" -lt 6 ]; then
      box=$BOX_B; why="entry of frame 3, the stale entry dropped"
    else
      box=$BOX_C; why="entry of frame 6"
    fi
    [ "$k" = 0 ] || [ "$k" = 3 ] || [ "$k" = 6 ] || why="$why, kept until the next entry"
    want_ts=$(gstreamer_frame_pts_ns "$k" 30 1)
    got_ts=$(awk -v f="$k" '$1 == "F" && $2 == f { print $3 }' "$parsed")
    if ! gstreamer_mlmeta_boxes_match "$parsed" "$k" "$width" "$height" "$box"; then
      failed="frame $k must carry the $why: $GSTREAMER_MLMETA_REASON"
      break
    fi
    if [ "$got_ts" != "$want_ts" ]; then
      failed="frame $k carries timestamp ${got_ts:-none}, expected the frame timestamp $want_ts"
      break
    fi
    log_info "$case_id frame $k: timestamp $got_ts, $(grep "^B $k " "$parsed" | cut -d' ' -f3-4 | tr '\n' ' ')($why)"
    k=$((k + 1))
  done
  if [ -n "$failed" ]; then
    grep -E "^[FBX] $k " "$parsed" | sed "s/^/[$case_id] got: /"
    test_result_record FAIL "$case_id: $failed, see $out"
    continue
  fi
  test_result_record PASS "$case_id: $FRAMES frames, each carries the entry matching its timestamp or the last matched one, the stale entry was dropped"
done

test_result_finish
