#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Camera_QMMF_Dynamic_Stream_Validation: adds video streams to a running
# qtiqmmfsrc element and removes them again, while PLAYING, over several
# cycles. A base stream runs for the whole test. Every added stream must
# negotiate its caps and deliver at its requested rate, every pad request,
# link and release must succeed without a bus error, and the base stream must
# keep delivering without a long gap while the camera is reconfigured.
# A static pipeline with the same streams runs first, so a failure is
# attributable to the run-time changes. Config 2/overlay image only.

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

TESTNAME="Camera_QMMF_Dynamic_Stream_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CAMERA=0
FORMAT=NV12
# Nominal streams, fitted to the sizes and the rate the camera offers when
# --base-stream or --streams is auto (gstreamer_qmmf_fit_streams).
NOMINAL_BASE_STREAM="1280x720@30"
NOMINAL_STREAMS="1920x1080@30 640x480@30"
BASE_STREAM=auto
STREAMS=auto
CYCLES=3
HOLD=6
FPS_TOLERANCE=10
MAX_GAP_MS=1000
SERVER_SOCKET=/run/cam_server/le_cam_socket
# Time allowed for a stream to start, not counted in its frame floor.
STARTUP_SECONDS=3
WARMUP=3
SERVER_WAIT=10
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --camera ID           Camera id passed to qtiqmmfsrc (default $CAMERA)
  --format FMT          Format of every stream, NV12 or NV12_Q08C (UBWC) (default $FORMAT)
  --base-stream SPEC    Stream WIDTHxHEIGHT@FPS that runs for the whole test, or auto for
                        $NOMINAL_BASE_STREAM fitted to the camera range (default $BASE_STREAM)
  --streams LIST        1 to 3 streams WIDTHxHEIGHT@FPS added and removed while PLAYING, or
                        auto for "$NOMINAL_STREAMS" fitted to the camera range (default $STREAMS)
  --cycles N            Add and remove cycles, 1 to 50 (default $CYCLES)
  --hold SEC            Time the added streams run, and the base stream alone after
                        they are removed, 5 to 600 (default $HOLD)
  --fps-tolerance PCT   Allowed deviation of the measured rate (default $FPS_TOLERANCE)
  --max-gap-ms MS       Longest allowed gap between two frames of a stream, the base
                        stream included while the others are added and removed (default $MAX_GAP_MS)
  --server-socket PATH  Camera service socket that must be listening (default $SERVER_SOCKET)
  --server-wait SEC     Time allowed for that socket to listen (default $SERVER_WAIT)
  --require 0|1         1 = FAIL instead of SKIP when qtiqmmfsrc, camera-service or the
                        python3 GStreamer bindings are missing
  --install 0|1         0 = never install IMSDK packages on Debian/Ubuntu (default 1)
  --out-dir DIR         Evidence directory without spaces (default ./logs_$TESTNAME)
USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=gstreamer_qmmf_camera_restore
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --camera|--format|--base-stream|--streams|--cycles|--hold|--fps-tolerance|--max-gap-ms|--server-socket|--server-wait|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --camera) CAMERA="$2" ;;
        --format) FORMAT="$2" ;;
        --base-stream) BASE_STREAM="$2" ;;
        --streams) STREAMS="$2" ;;
        --cycles) CYCLES="$2" ;;
        --hold) HOLD="$2" ;;
        --fps-tolerance) FPS_TOLERANCE="$2" ;;
        --max-gap-ms) MAX_GAP_MS="$2" ;;
        --server-socket) SERVER_SOCKET="$2" ;;
        --server-wait) SERVER_WAIT="$2" ;;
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

is_decimal_in_range "$CAMERA" 0 32 || test_result_finish FAIL "--camera takes 0 to 32 (got '$CAMERA')"
is_decimal_in_range "$CYCLES" 1 50 || test_result_finish FAIL "--cycles takes 1 to 50 (got '$CYCLES')"
is_decimal_in_range "$HOLD" 5 600 || test_result_finish FAIL "--hold takes 5 to 600 seconds (got '$HOLD')"
is_decimal_in_range "$FPS_TOLERANCE" 1 50 || test_result_finish FAIL "--fps-tolerance takes 1 to 50 percent (got '$FPS_TOLERANCE')"
is_decimal_in_range "$MAX_GAP_MS" 1 60000 || test_result_finish FAIL "--max-gap-ms takes 1 to 60000 (got '$MAX_GAP_MS')"
is_unsigned_number "$SERVER_WAIT" || test_result_finish FAIL "--server-wait takes a non-negative integer (got '$SERVER_WAIT')"
case "$FORMAT" in
  NV12|NV12_Q08C) ;;
  *) test_result_finish FAIL "--format takes NV12 or NV12_Q08C (got '$FORMAT')" ;;
esac
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
BASE_MODE=explicit
if [ "$BASE_STREAM" = auto ]; then
  BASE_MODE=auto
  BASE_STREAM=$NOMINAL_BASE_STREAM
fi
STREAMS_MODE=explicit
if [ "$STREAMS" = auto ]; then
  STREAMS_MODE=auto
  STREAMS=$NOMINAL_STREAMS
fi
gstreamer_parse_stream_spec "$BASE_STREAM" || test_result_finish FAIL "--base-stream '$BASE_STREAM' is not WIDTHxHEIGHT@FPS"
stream_count=0
for spec in $STREAMS; do
  gstreamer_parse_stream_spec "$spec" || test_result_finish FAIL "--streams entry '$spec' is not WIDTHxHEIGHT@FPS"
  stream_count=$((stream_count + 1))
done
if [ "$stream_count" -lt 1 ] || [ "$stream_count" -gt 3 ]; then
  test_result_finish FAIL "--streams takes 1 to 3 streams, the base stream makes up to 4 (got $stream_count)"
fi

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "$OUT_DIR/.write_test"

added_seconds=$((HOLD - STARTUP_SECONDS))
log_info "=== $TESTNAME ==="
log_info "Camera $CAMERA, format $FORMAT, base stream $BASE_STREAM ($BASE_MODE) for the whole run, added and removed while PLAYING: $STREAMS ($STREAMS_MODE)"
log_info "Checks: rate within ${FPS_TOLERANCE}% of the request, gaps <= ${MAX_GAP_MS} ms, at least half the frames (${STARTUP_SECONDS}s start-up allowed per stream)"
log_info "Evidence: $OUT_DIR"

gstreamer_qmmf_need_camera "$REQUIRE" "$INSTALL" "$OUT_DIR/qtiqmmfsrc.inspect.txt" "$SERVER_SOCKET" "$SERVER_WAIT" "$FORMAT"
gstreamer_need_elements "install the GStreamer core plugins" queue identity fakesink
# Streams given explicitly are checked as they are (they may share a size).
# Streams on auto are fitted around them, each with its own size.
case "$BASE_MODE:$STREAMS_MODE" in
  explicit:explicit)
    if ! gstreamer_qmmf_fit_streams explicit 0 "$BASE_STREAM $STREAMS"; then
      test_result_finish_unavailable "$REQUIRE" "--base-stream/--streams: $GSTREAMER_QMMF_FIT_REASON"
    fi
    ;;
  auto:explicit)
    if ! gstreamer_qmmf_fit_streams explicit 0 "$STREAMS"; then
      test_result_finish_unavailable "$REQUIRE" "--streams: $GSTREAMER_QMMF_FIT_REASON"
    fi
    STREAMS=$GSTREAMER_QMMF_STREAMS
    # The explicit streams claim their sizes first (one entry per size), the
    # base takes a size none of them uses.
    explicit_sizes=""
    for spec in $STREAMS; do
      case " $explicit_sizes " in
        *" ${spec%@*}@"*) ;;
        *) explicit_sizes="${explicit_sizes:+$explicit_sizes }$spec" ;;
      esac
    done
    fitted_base=""
    if gstreamer_qmmf_fit_streams auto 1 "$explicit_sizes $BASE_STREAM"; then
      head=""
      last=""
      for spec in $GSTREAMER_QMMF_STREAMS; do
        [ -n "$last" ] && head="${head:+$head }$last"
        last=$spec
      done
      [ "$head" = "$explicit_sizes" ] && fitted_base=$last
    fi
    if [ -z "$fitted_base" ]; then
      # Every size of the range is taken by an explicit stream: the base shares.
      if ! gstreamer_qmmf_fit_streams auto 0 "$BASE_STREAM"; then
        test_result_finish_unavailable "$REQUIRE" "--base-stream: $GSTREAMER_QMMF_FIT_REASON"
      fi
      fitted_base=$GSTREAMER_QMMF_STREAMS
    fi
    if [ "$fitted_base" != "$BASE_STREAM" ]; then
      log_info "base stream fitted to the qtiqmmfsrc video range next to $STREAMS: $BASE_STREAM -> $fitted_base"
      BASE_STREAM=$fitted_base
    fi
    ;;
  *)
    # The base comes first and keeps its size. With --streams auto, a camera
    # too small for that many different sizes runs fewer added streams (at
    # least one), and the last one shares the base size when no other fits.
    if [ "$BASE_MODE" = explicit ] && ! gstreamer_qmmf_fit_streams explicit 0 "$BASE_STREAM"; then
      test_result_finish_unavailable "$REQUIRE" "--base-stream: $GSTREAMER_QMMF_FIT_REASON"
    fi
    while ! gstreamer_qmmf_fit_streams auto 1 "$BASE_STREAM $STREAMS"; do
      kept=""
      last=""
      for spec in $STREAMS; do
        [ -n "$last" ] && kept="${kept:+$kept }$last"
        last=$spec
      done
      if [ -z "$kept" ]; then
        if gstreamer_qmmf_fit_streams auto 0 "$BASE_STREAM $STREAMS"; then
          log_info "the qtiqmmfsrc video range has no second size, the added stream shares the base stream size"
          break
        fi
        test_result_finish_unavailable "$REQUIRE" "--base-stream/--streams: $GSTREAMER_QMMF_FIT_REASON"
      fi
      log_info "the qtiqmmfsrc video range has no distinct size for $last next to $BASE_STREAM $kept, leaving it out"
      STREAMS=$kept
    done
    fitted_base=""
    fitted_streams=""
    for spec in $GSTREAMER_QMMF_STREAMS; do
      if [ -z "$fitted_base" ]; then
        fitted_base=$spec
      else
        fitted_streams="${fitted_streams:+$fitted_streams }$spec"
      fi
    done
    if [ "$fitted_base $fitted_streams" != "$BASE_STREAM $STREAMS" ]; then
      log_info "streams fitted to the qtiqmmfsrc video range: base $BASE_STREAM -> $fitted_base, added $STREAMS -> $fitted_streams"
      BASE_STREAM=$fitted_base
      STREAMS=$fitted_streams
    fi
    ;;
esac
stream_count=0
for spec in $STREAMS; do
  stream_count=$((stream_count + 1))
done
run_seconds=$((WARMUP + CYCLES * HOLD * 2 + CYCLES * stream_count))
log_info "streams: base $BASE_STREAM, added $STREAMS; $CYCLES cycles of ${HOLD}s with the added streams and ${HOLD}s without, about ${run_seconds}s in all"
if ! gstreamer_python_gi_ready "$OUT_DIR/python-gi.txt"; then
  test_result_finish_unavailable "$REQUIRE" "Streams cannot be added at run time from a shell pipeline: $GSTREAMER_READY_REASON"
fi

# ---------------------------------------------- static baseline
# The base and added streams together in one gst-launch-1.0 pipeline show
# that the camera can run this combination at all, so a failure below is
# attributable to adding and removing streams while PLAYING.
gstreamer_parse_stream_spec "$BASE_STREAM"
base_caps=$(gstreamer_qmmf_stream_caps "$FORMAT" "$GSTREAMER_SPEC_W" "$GSTREAMER_SPEC_H" "$GSTREAMER_SPEC_FPS")
pipe="qtiqmmfsrc name=cam camera=$CAMERA cam.video_0 ! $base_caps ! queue ! identity name=base silent=false ! fakesink sync=false"
index=1
for spec in $STREAMS; do
  gstreamer_parse_stream_spec "$spec"
  caps=$(gstreamer_qmmf_stream_caps "$FORMAT" "$GSTREAMER_SPEC_W" "$GSTREAMER_SPEC_H" "$GSTREAMER_SPEC_FPS")
  pipe="$pipe cam.video_$index ! $caps ! queue ! identity name=static$index silent=false ! fakesink sync=false"
  index=$((index + 1))
done
log_info "static baseline: gst-launch-1.0 $pipe"
if ! gstreamer_run_live_pipeline "$HOLD" "$OUT_DIR/static.log" "$pipe"; then
  tail -n 15 "$OUT_DIR/static.log" | sed 's/^/[static] /'
  gstreamer_qmmf_open_evidence "$OUT_DIR/camera-open.txt"
  test_result_finish FAIL "Camera $CAMERA did not run $BASE_STREAM with $STREAMS in one static pipeline: $GSTREAMER_RUN_REASON; $GSTREAMER_QMMF_OPEN_EVIDENCE. Check that this stream combination is supported, see $OUT_DIR/static.log"
fi
static_ok=1
gstreamer_parse_stream_spec "$BASE_STREAM"
if ! gstreamer_check_stream "$OUT_DIR/static.log" base "$FORMAT" "$GSTREAMER_SPEC_W" "$GSTREAMER_SPEC_H" "$GSTREAMER_SPEC_FPS" "$added_seconds" "$FPS_TOLERANCE" "$MAX_GAP_MS"; then
  log_fail "static baseline $BASE_STREAM: $GSTREAMER_STREAM_REASON ($GSTREAMER_STREAM_SUMMARY)"
  static_ok=0
fi
index=1
for spec in $STREAMS; do
  gstreamer_parse_stream_spec "$spec"
  if ! gstreamer_check_stream "$OUT_DIR/static.log" "static$index" "$FORMAT" "$GSTREAMER_SPEC_W" "$GSTREAMER_SPEC_H" "$GSTREAMER_SPEC_FPS" "$added_seconds" "$FPS_TOLERANCE" "$MAX_GAP_MS"; then
    log_fail "static baseline $spec: $GSTREAMER_STREAM_REASON ($GSTREAMER_STREAM_SUMMARY)"
    static_ok=0
  fi
  index=$((index + 1))
done
if [ "$static_ok" -ne 1 ]; then
  test_result_finish FAIL "Camera $CAMERA does not deliver $BASE_STREAM with $STREAMS in one static pipeline (see the lines above and $OUT_DIR/static.log), so adding them at run time cannot be judged"
fi
log_info "static baseline: $BASE_STREAM with $STREAMS deliver as requested"

# ---------------------------------------------- run-time add and remove
set -- --pipeline "qtiqmmfsrc name=cam camera=$CAMERA cam.video_0 ! $base_caps ! queue ! identity name=base silent=false ! fakesink sync=false" \
  --element cam --template 'video_%u' --cycles "$CYCLES" --warmup "$WARMUP" --hold "$HOLD" --state-timeout 10
for spec in $STREAMS; do
  gstreamer_parse_stream_spec "$spec"
  caps=$(gstreamer_qmmf_stream_caps "$FORMAT" "$GSTREAMER_SPEC_W" "$GSTREAMER_SPEC_H" "$GSTREAMER_SPEC_FPS")
  set -- "$@" --branch "$caps ! queue ! identity name=dyn_{id} silent=false ! fakesink sync=false"
done
log_info "run-time: python3 gst_dynamic_pads.py $*"
dyn_log="$OUT_DIR/dynamic.log"
if gstreamer_run_dynamic_pads "$((run_seconds + 60))" "$dyn_log" "$@"; then
  test_result_record PASS "pad operations: $GSTREAMER_DYNPAD_REQUESTED streams requested, linked and released while PLAYING over $CYCLES cycles, no bus error, drained to EOS"
else
  grep '^DYNPAD ' "$dyn_log" | tail -n 8 | sed 's/^/[dynamic] /'
  test_result_record FAIL "adding and removing streams while PLAYING: $GSTREAMER_RUN_REASON, see $dyn_log"
fi
grep '^DYNPAD ' "$dyn_log" | sed 's/^/[dynamic] /'

gstreamer_parse_stream_spec "$BASE_STREAM"
if gstreamer_check_stream "$dyn_log" base "$FORMAT" "$GSTREAMER_SPEC_W" "$GSTREAMER_SPEC_H" "$GSTREAMER_SPEC_FPS" "$((run_seconds - STARTUP_SECONDS))" "$FPS_TOLERANCE" "$MAX_GAP_MS"; then
  test_result_record PASS "base_$BASE_STREAM: kept streaming while the others were added and removed, $GSTREAMER_STREAM_SUMMARY"
else
  test_result_record FAIL "base_$BASE_STREAM while streams were added and removed: $GSTREAMER_STREAM_REASON ($GSTREAMER_STREAM_SUMMARY), see $dyn_log"
fi

cycle=1
while [ "$cycle" -le "$CYCLES" ]; do
  index=0
  for spec in $STREAMS; do
    gstreamer_parse_stream_spec "$spec"
    id="c${cycle}s$index"
    if ! grep -q "^DYNPAD .* action=link id=$id .* ok=1" "$dyn_log"; then
      test_result_record FAIL "cycle${cycle}_$spec: the stream was not requested and linked while PLAYING, see $dyn_log"
    elif gstreamer_check_stream "$dyn_log" "dyn_$id" "$FORMAT" "$GSTREAMER_SPEC_W" "$GSTREAMER_SPEC_H" "$GSTREAMER_SPEC_FPS" "$added_seconds" "$FPS_TOLERANCE" "$MAX_GAP_MS"; then
      test_result_record PASS "cycle${cycle}_$spec: added while PLAYING, $GSTREAMER_STREAM_SUMMARY"
    else
      test_result_record FAIL "cycle${cycle}_$spec added while PLAYING: $GSTREAMER_STREAM_REASON ($GSTREAMER_STREAM_SUMMARY), see $dyn_log"
    fi
    index=$((index + 1))
  done
  cycle=$((cycle + 1))
done

test_result_finish
