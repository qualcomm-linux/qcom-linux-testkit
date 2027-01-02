#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Camera_QMMF_Stability: starts and stops a multi-stream qtiqmmfsrc pipeline
# many times. Every iteration must deliver each stream with its caps and
# frame rate. Afterwards the camera service must still be listening, the
# live dma-buf object count sampled after every cycle must not grow
# steadily and the kernel log must be free of faults in the camera driver
# and dma-buf code.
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
# shellcheck disable=SC1091
. "$TOOLS/lib_dmabuf.sh"

TESTNAME="Camera_QMMF_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CAMERA=0
FORMAT=NV12
# Nominal list, fitted to the sizes and the rate the camera offers when
# --streams is auto (gstreamer_qmmf_fit_streams).
NOMINAL_STREAMS="1280x720@30 640x480@30"
STREAMS=auto
ITERATIONS=20
DURATION=6
MAX_SECONDS=900
LEAK_TOLERANCE=16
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
  --streams LIST|auto   1 to 4 streams WIDTHxHEIGHT@FPS of one qtiqmmfsrc.
                        auto (default) fits "$NOMINAL_STREAMS" to the range the camera offers
  --iterations N        Start and stop cycles after a warm-up run (default $ITERATIONS)
  --duration SEC        Streaming time of each cycle, at least 5 (default $DURATION)
  --max-seconds N       Stop starting cycles after this time, 0 = no limit (default $MAX_SECONDS)
  --leak-tolerance N    Allowed steady growth of live dma-buf objects over the run (default $LEAK_TOLERANCE)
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
    --camera|--format|--streams|--iterations|--duration|--max-seconds|--leak-tolerance|--fps-tolerance|--max-gap-ms|--server-socket|--server-wait|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --camera) CAMERA="$2" ;;
        --format) FORMAT="$2" ;;
        --streams) STREAMS="$2" ;;
        --iterations) ITERATIONS="$2" ;;
        --duration) DURATION="$2" ;;
        --max-seconds) MAX_SECONDS="$2" ;;
        --leak-tolerance) LEAK_TOLERANCE="$2" ;;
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
is_decimal_in_range "$ITERATIONS" 1 100000 || test_result_finish FAIL "--iterations takes a positive integer (got '$ITERATIONS')"
is_decimal_in_range "$DURATION" 5 3600 || test_result_finish FAIL "--duration takes 5 to 3600 seconds (got '$DURATION')"
is_unsigned_number "$MAX_SECONDS" || test_result_finish FAIL "--max-seconds takes a non-negative integer (got '$MAX_SECONDS')"
is_unsigned_number "$LEAK_TOLERANCE" || test_result_finish FAIL "--leak-tolerance takes a non-negative integer (got '$LEAK_TOLERANCE')"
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
if [ "$stream_count" -lt 1 ] || [ "$stream_count" -gt 4 ]; then
  test_result_finish FAIL "--streams takes 1 to 4 streams (got $stream_count)"
fi

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "$OUT_DIR/.write_test"

stream_seconds=$((DURATION - STARTUP_SECONDS))
log_info "=== $TESTNAME ==="
log_info "Camera $CAMERA, format $FORMAT, streams: $STREAMS, $ITERATIONS cycles of ${DURATION}s, budget ${MAX_SECONDS}s"
log_info "Checks: rate within ${FPS_TOLERANCE}% of the request, gaps <= ${MAX_GAP_MS} ms, at least half the frames of ${stream_seconds}s, dma-buf growth <= $LEAK_TOLERANCE"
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

pipe="qtiqmmfsrc name=cam camera=$CAMERA"
index=0
for spec in $STREAMS; do
  gstreamer_parse_stream_spec "$spec"
  caps=$(gstreamer_qmmf_stream_caps "$FORMAT" "$GSTREAMER_SPEC_W" "$GSTREAMER_SPEC_H" "$GSTREAMER_SPEC_FPS")
  pipe="$pipe cam.video_$index ! $caps ! queue ! identity name=stream$index silent=false ! fakesink sync=false"
  index=$((index + 1))
done
log_info "pipeline: gst-launch-1.0 $pipe"

# run_cycle <log>: one start/stop cycle, sets CYCLE_REASON on failure.
run_cycle() {
  CYCLE_REASON=""
  if ! gstreamer_run_live_pipeline "$DURATION" "$1" "$pipe"; then
    CYCLE_REASON="$GSTREAMER_RUN_REASON"
    return 1
  fi
  rc_index=0
  for rc_spec in $STREAMS; do
    gstreamer_parse_stream_spec "$rc_spec"
    if ! gstreamer_check_stream "$1" "stream$rc_index" "$FORMAT" "$GSTREAMER_SPEC_W" "$GSTREAMER_SPEC_H" "$GSTREAMER_SPEC_FPS" "$stream_seconds" "$FPS_TOLERANCE" "$MAX_GAP_MS"; then
      CYCLE_REASON="stream$rc_index $rc_spec: $GSTREAMER_STREAM_REASON ($GSTREAMER_STREAM_SUMMARY)"
      return 1
    fi
    rc_index=$((rc_index + 1))
  done
  return 0
}

# The warm-up cycle is not counted. It brings up the camera pipeline once so
# that the dma-buf baseline below includes buffers the service keeps.
if ! run_cycle "$OUT_DIR/warmup.log"; then
  tail -n 15 "$OUT_DIR/warmup.log" | sed 's/^/[warmup] /'
  gstreamer_qmmf_open_evidence "$OUT_DIR/camera-open.txt"
  test_result_finish FAIL "Warm-up cycle failed: $CYCLE_REASON; $GSTREAMER_QMMF_OPEN_EVIDENCE, see $OUT_DIR/warmup.log"
fi
log_info "Warm-up cycle passed"

# The live dma-buf count is sampled after the warm-up and after every cycle.
# Other users of dma-buf change it in steps, a leak raises it in every
# cycle, so the trend of the series is judged, not the endpoints.
series="$OUT_DIR/dmabuf_series.txt"
: >"$series"
if dmabuf_count=$(dmabuf_total_objects 2>/dev/null); then
  printf '0 dmabuf_objects=%s\n' "$dmabuf_count" >>"$series"
  log_info "Live dma-buf objects after the warm-up: $dmabuf_count"
else
  log_warn "debugfs dma_buf/bufinfo is not readable, the dma-buf trend is not checked (needs root and a mounted debugfs)"
fi
kernel_mark=$(kernel_log_mark 2>/dev/null || true)

failed=0
first_failure=""
: >"$OUT_DIR/cycle_ms.txt"
monotonic_ms_now
run_start=$MONOTONIC_MS
ran=0
n=1
while [ "$n" -le "$ITERATIONS" ]; do
  monotonic_ms_now
  t0=$MONOTONIC_MS
  if [ "$MAX_SECONDS" -gt 0 ] && [ $((t0 - run_start)) -ge $((MAX_SECONDS * 1000)) ]; then
    log_warn "Time budget of ${MAX_SECONDS}s reached after $ran of $ITERATIONS cycles, no further cycle is started"
    break
  fi
  ran=$n
  run_cycle "$OUT_DIR/cycle$n.log"
  cycle_ok=$?
  if [ -s "$series" ] && dmabuf_count=$(dmabuf_total_objects 2>/dev/null); then
    printf '%s dmabuf_objects=%s\n' "$n" "$dmabuf_count" >>"$series"
  fi
  if [ "$cycle_ok" -eq 0 ]; then
    monotonic_ms_now
    printf '%s\n' "$((MONOTONIC_MS - t0))" >>"$OUT_DIR/cycle_ms.txt"
    log_info "cycle $n/$ITERATIONS: PASS in $((MONOTONIC_MS - t0)) ms"
    rm -f "$OUT_DIR/cycle$n.log"
  else
    failed=$((failed + 1))
    [ -n "$first_failure" ] || first_failure="cycle $n: $CYCLE_REASON"
    log_fail "cycle $n/$ITERATIONS: $CYCLE_REASON, see $OUT_DIR/cycle$n.log"
  fi
  n=$((n + 1))
done

if summary=$(numeric_min_median_max "$OUT_DIR/cycle_ms.txt"); then
  # shellcheck disable=SC2086 # split the count, min, median and max fields
  set -- $summary
  log_info "Passing cycles: $1, duration min=$2 ms median=$3 ms max=$4 ms"
fi

if ! gstreamer_qmmf_server_healthy "$SERVER_SOCKET"; then
  test_result_record FAIL "After $ran start and stop cycles: $GSTREAMER_SERVER_REASON"
fi

leak_note="dma-buf trend not checked (debugfs dma_buf/bufinfo not readable)"
if [ -s "$series" ]; then
  log_info "Live dma-buf objects per cycle: $(system_resource_series_field "$series" dmabuf_objects)"
  trend=$(system_resource_count_trend_growth dmabuf_objects "$series" "$LEAK_TOLERANCE" cycle)
  case $? in
    0) leak_note="dma-buf objects $trend"
       log_info "dma-buf trend within $LEAK_TOLERANCE objects: $trend" ;;
    1) leak_note="dma-buf objects grow steadily, see the dma-buf FAIL"
       test_result_record FAIL "Live dma-buf objects grow steadily across $ran camera start and stop cycles, $trend (limit $LEAK_TOLERANCE over the run), buffers are leaked, see $series" ;;
    *) leak_note="dma-buf trend not judged (fewer than 2 increments)" ;;
  esac
fi

# The pipeline exercises the CAMX camera drivers and dma-buf, not the GPU.
gstreamer_kernel_window_faults "$kernel_mark" "$OUT_DIR" "$ran camera start and stop cycles" '(^|[^[:alnum:]_])cam_[a-z0-9_]+|camera|dma_buf|dma-buf|dma_heap'
case $? in
  0) test_result_record FAIL "$GSTREAMER_FAULT_REASON, see $OUT_DIR/kernel_window.log" ;;
  1) log_info "Kernel log: no camera driver or dma-buf fault during the run" ;;
  *) log_warn "Kernel log window unavailable (dmesg not readable), camera driver fault check not performed" ;;
esac

if [ "$failed" -gt 0 ]; then
  test_result_record FAIL "$failed of $ran cycles failed, first: $first_failure"
else
  budget_note=""
  [ "$ran" -lt "$ITERATIONS" ] && budget_note=", stopped at the ${MAX_SECONDS}s budget"
  test_result_record PASS "$ran of $ITERATIONS start and stop cycles with $stream_count streams passed$budget_note, $leak_note"
fi
test_result_finish
