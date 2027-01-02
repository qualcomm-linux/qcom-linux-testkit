#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Camera_QMMF_MultiStream_Validation: requests several video streams with
# different sizes and frame rates from one camera through one qtiqmmfsrc
# element. Every stream must negotiate its own caps and deliver frames at its
# own requested rate for the whole run, measured from the buffer timestamps.
# Config 2/overlay image (camera-service) only.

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

TESTNAME="Camera_QMMF_MultiStream_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CAMERA=0
FORMAT=NV12
# Nominal list, fitted to the sizes and the rate the camera offers when
# --streams is auto (gstreamer_qmmf_fit_streams).
NOMINAL_STREAMS="1920x1080@30 1280x720@15"
STREAMS=auto
DURATION=10
FPS_TOLERANCE=10
MAX_GAP_MS=1000
SERVER_SOCKET=/run/cam_server/le_cam_socket
# Time allowed for the camera to start streaming, not counted in the frame floor.
STARTUP_SECONDS=3
SERVER_WAIT=10
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --camera ID           Camera id passed to qtiqmmfsrc (default $CAMERA)
  --format FMT          Format of every stream, NV12 or NV12_Q08C (UBWC) (default $FORMAT)
  --streams LIST|auto   2 to 4 streams WIDTHxHEIGHT@FPS.
                        auto (default) fits "$NOMINAL_STREAMS" to the range the camera offers
  --duration SEC        Run time of each pipeline, at least 5 (default $DURATION)
  --fps-tolerance PCT   Allowed deviation of the measured rate (default $FPS_TOLERANCE)
  --max-gap-ms MS       Longest allowed gap between two frames of a stream (default $MAX_GAP_MS)
  --server-socket PATH  Camera service socket that must be listening (default $SERVER_SOCKET)
  --server-wait SEC     Time allowed for that socket to listen (default $SERVER_WAIT)
  --require 0|1         1 = FAIL instead of SKIP when qtiqmmfsrc or camera-service is missing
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
    --camera|--format|--streams|--duration|--fps-tolerance|--max-gap-ms|--server-socket|--server-wait|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --camera) CAMERA="$2" ;;
        --format) FORMAT="$2" ;;
        --streams) STREAMS="$2" ;;
        --duration) DURATION="$2" ;;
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
is_decimal_in_range "$DURATION" 5 3600 || test_result_finish FAIL "--duration takes 5 to 3600 seconds (got '$DURATION')"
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
STREAMS_MODE=explicit
if [ "$STREAMS" = auto ]; then
  STREAMS_MODE=auto
  STREAMS=$NOMINAL_STREAMS
fi
stream_count=0
for spec in $STREAMS; do
  gstreamer_parse_stream_spec "$spec" || test_result_finish FAIL "--streams entry '$spec' is not WIDTHxHEIGHT@FPS"
  stream_count=$((stream_count + 1))
done
if [ "$stream_count" -lt 2 ] || [ "$stream_count" -gt 4 ]; then
  test_result_finish FAIL "--streams takes 2 to 4 streams (got $stream_count)"
fi

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "$OUT_DIR/.write_test"

log_info "=== $TESTNAME ==="
log_info "Camera $CAMERA, format $FORMAT, streams: $STREAMS, ${DURATION}s per run"
stream_seconds=$((DURATION - STARTUP_SECONDS))
log_info "Checks: rate within ${FPS_TOLERANCE}% of the request, gaps <= ${MAX_GAP_MS} ms, at least half the frames of ${stream_seconds}s (${STARTUP_SECONDS}s start-up allowed)"
log_info "Evidence: $OUT_DIR"


gstreamer_qmmf_need_camera "$REQUIRE" "$INSTALL" "$OUT_DIR/qtiqmmfsrc.inspect.txt" "$SERVER_SOCKET" "$SERVER_WAIT" "$FORMAT"
gstreamer_need_elements "install the GStreamer core plugins" queue identity fakesink
if ! gstreamer_qmmf_fit_streams "$STREAMS_MODE" 1 "$STREAMS"; then
  test_result_finish_unavailable "$REQUIRE" "--streams: $GSTREAMER_QMMF_FIT_REASON"
fi
if [ "$GSTREAMER_QMMF_STREAMS" != "$STREAMS" ]; then
  log_info "--streams fitted to the qtiqmmfsrc video range: $STREAMS -> $GSTREAMER_QMMF_STREAMS"
  STREAMS=$GSTREAMER_QMMF_STREAMS
fi

# ---------------------------------------------- single-stream baseline
# The first stream alone shows that the camera streams at all, so a failure
# of the multi-stream run below is attributable to the extra streams.
for first_spec in $STREAMS; do
  break
done
gstreamer_parse_stream_spec "$first_spec"
base_caps=$(gstreamer_qmmf_stream_caps "$FORMAT" "$GSTREAMER_SPEC_W" "$GSTREAMER_SPEC_H" "$GSTREAMER_SPEC_FPS")
pipe="qtiqmmfsrc name=cam camera=$CAMERA ! $base_caps ! queue ! identity name=stream0 silent=false ! fakesink sync=false"
log_info "baseline: gst-launch-1.0 $pipe"
if ! gstreamer_run_live_pipeline "$DURATION" "$OUT_DIR/baseline.log" "$pipe"; then
  tail -n 15 "$OUT_DIR/baseline.log" | sed 's/^/[baseline] /'
  gstreamer_qmmf_open_evidence "$OUT_DIR/camera-open.txt"
  test_result_finish FAIL "Camera $CAMERA did not stream a single $first_spec $FORMAT stream: $GSTREAMER_RUN_REASON; $GSTREAMER_QMMF_OPEN_EVIDENCE, see $OUT_DIR/baseline.log"
fi
if gstreamer_check_stream "$OUT_DIR/baseline.log" stream0 "$FORMAT" "$GSTREAMER_SPEC_W" "$GSTREAMER_SPEC_H" "$GSTREAMER_SPEC_FPS" "$stream_seconds" "$FPS_TOLERANCE" "$MAX_GAP_MS"; then
  log_info "baseline $first_spec: $GSTREAMER_STREAM_SUMMARY"
else
  test_result_finish FAIL "baseline $first_spec alone: $GSTREAMER_STREAM_REASON ($GSTREAMER_STREAM_SUMMARY), see $OUT_DIR/baseline.log"
fi

# ------------------------------------------------- multi-stream run
pipe="qtiqmmfsrc name=cam camera=$CAMERA"
index=0
for spec in $STREAMS; do
  gstreamer_parse_stream_spec "$spec"
  caps=$(gstreamer_qmmf_stream_caps "$FORMAT" "$GSTREAMER_SPEC_W" "$GSTREAMER_SPEC_H" "$GSTREAMER_SPEC_FPS")
  pipe="$pipe cam.video_$index ! $caps ! queue ! identity name=stream$index silent=false ! fakesink sync=false"
  index=$((index + 1))
done
log_info "multi-stream: gst-launch-1.0 $pipe"
if ! gstreamer_run_live_pipeline "$DURATION" "$OUT_DIR/multistream.log" "$pipe"; then
  tail -n 15 "$OUT_DIR/multistream.log" | sed 's/^/[multistream] /'
  test_result_finish FAIL "$stream_count streams from camera $CAMERA: $GSTREAMER_RUN_REASON, see $OUT_DIR/multistream.log"
fi
index=0
for spec in $STREAMS; do
  gstreamer_parse_stream_spec "$spec"
  id="stream${index}_${spec}"
  if gstreamer_check_stream "$OUT_DIR/multistream.log" "stream$index" "$FORMAT" "$GSTREAMER_SPEC_W" "$GSTREAMER_SPEC_H" "$GSTREAMER_SPEC_FPS" "$stream_seconds" "$FPS_TOLERANCE" "$MAX_GAP_MS"; then
    test_result_record PASS "$id: $GSTREAMER_STREAM_SUMMARY"
  else
    test_result_record FAIL "$id with $stream_count streams: $GSTREAMER_STREAM_REASON ($GSTREAMER_STREAM_SUMMARY), see $OUT_DIR/multistream.log"
  fi
  index=$((index + 1))
done

test_result_finish
