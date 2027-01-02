#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Camera_QMMF_Concurrency: runs several camera clients at the same time, each
# a separate gst-launch-1.0 process with its own qtiqmmfsrc element and
# stream, on one camera or on several cameras. Every client must overlap the
# others and deliver its own caps and frame rate for the whole run, and the
# camera service must still be listening afterwards.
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

TESTNAME="Camera_QMMF_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
# Nominal list, fitted to the sizes and the rate the camera offers when
# --clients is auto (gstreamer_qmmf_fit_streams).
NOMINAL_CLIENTS="0:1280x720@30 0:640x480@30"
CLIENTS=auto
FORMAT=NV12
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
  --clients LIST|auto   2 to 4 clients CAMERA:WIDTHxHEIGHT@FPS, one process each.
                        The same camera id twice tests multi-client, different ids
                        test multi-camera. auto (default) fits "$NOMINAL_CLIENTS"
                        to the range the camera offers
  --format FMT          Format of every client, NV12 or NV12_Q08C (UBWC) (default $FORMAT)
  --duration SEC        Run time of the clients, at least 5 (default $DURATION)
  --fps-tolerance PCT   Allowed deviation of the measured rate (default $FPS_TOLERANCE)
  --max-gap-ms MS       Longest allowed gap between two frames of a client (default $MAX_GAP_MS)
  --server-socket PATH  Camera service socket that must be listening (default $SERVER_SOCKET)
  --server-wait SEC     Time allowed for that socket to listen (default $SERVER_WAIT)
  --require 0|1         1 = FAIL instead of SKIP when qtiqmmfsrc or camera-service is missing
  --install 0|1         0 = never install IMSDK packages on Debian/Ubuntu (default 1)
  --out-dir DIR         Evidence directory without spaces (default ./logs_$TESTNAME)
USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
pids=""
# stop_clients_and_restore: cleanup callback, stops background clients left
# by an interrupted run and the camera service again when this test started it.
stop_clients_and_restore() {
  if [ -n "$pids" ]; then
    # shellcheck disable=SC2086 # pids is a list of process ids.
    stop_saved=$(process_descendants $pids 2>/dev/null)
    # shellcheck disable=SC2086 # pids is a list of process ids.
    kill $pids 2>/dev/null
    # The timeout and gst-launch-1.0 processes of the clients must be gone
    # before the camera service is stopped.
    if ! process_stop_saved "$stop_saved" 5; then
      log_warn "Client processes still run after TERM and KILL, stopping the camera service anyway"
    elif [ "$PROCESS_STOP_LEFTOVER" -gt 0 ]; then
      log_warn "$PROCESS_STOP_LEFTOVER client processes needed KILL after 5s"
    fi
    for pid in $pids; do
      wait "$pid" 2>/dev/null
    done
    pids=""
  fi
  gstreamer_qmmf_camera_restore
}
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=stop_clients_and_restore
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --clients|--format|--duration|--fps-tolerance|--max-gap-ms|--server-socket|--server-wait|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --clients) CLIENTS="$2" ;;
        --format) FORMAT="$2" ;;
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
CLIENTS_MODE=explicit
if [ "$CLIENTS" = auto ]; then
  CLIENTS_MODE=auto
  CLIENTS=$NOMINAL_CLIENTS
fi
client_count=0
for client in $CLIENTS; do
  case "$client" in
    *:*) ;;
    *) test_result_finish FAIL "--clients entry '$client' is not CAMERA:WIDTHxHEIGHT@FPS" ;;
  esac
  is_decimal_in_range "${client%%:*}" 0 32 || test_result_finish FAIL "--clients entry '$client' needs a camera id 0 to 32"
  gstreamer_parse_stream_spec "${client#*:}" || test_result_finish FAIL "--clients entry '$client' is not CAMERA:WIDTHxHEIGHT@FPS"
  client_count=$((client_count + 1))
done
if [ "$client_count" -lt 2 ] || [ "$client_count" -gt 4 ]; then
  test_result_finish FAIL "--clients takes 2 to 4 clients (got $client_count)"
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
log_info "Clients: $CLIENTS, format $FORMAT, ${DURATION}s together"
log_info "Checks: rate within ${FPS_TOLERANCE}% of the request, gaps <= ${MAX_GAP_MS} ms, at least half the frames of ${stream_seconds}s (${STARTUP_SECONDS}s start-up allowed)"
log_info "Evidence: $OUT_DIR"


gstreamer_qmmf_need_camera "$REQUIRE" "$INSTALL" "$OUT_DIR/qtiqmmfsrc.inspect.txt" "$SERVER_SOCKET" "$SERVER_WAIT" "$FORMAT"
gstreamer_need_elements "install the GStreamer core plugins" queue identity fakesink
if ! gstreamer_qmmf_fit_streams "$CLIENTS_MODE" 1 "$CLIENTS"; then
  test_result_finish_unavailable "$REQUIRE" "--clients: $GSTREAMER_QMMF_FIT_REASON"
fi
if [ "$GSTREAMER_QMMF_STREAMS" != "$CLIENTS" ]; then
  log_info "--clients fitted to the qtiqmmfsrc video range: $CLIENTS -> $GSTREAMER_QMMF_STREAMS"
  CLIENTS=$GSTREAMER_QMMF_STREAMS
fi

# ----------------------------------------------- per-client pipelines
i=1
for client in $CLIENTS; do
  gstreamer_parse_stream_spec "${client#*:}"
  caps=$(gstreamer_qmmf_stream_caps "$FORMAT" "$GSTREAMER_SPEC_W" "$GSTREAMER_SPEC_H" "$GSTREAMER_SPEC_FPS")
  printf '%s\n' "qtiqmmfsrc camera=${client%%:*} ! $caps ! queue ! identity name=client$i silent=false ! fakesink sync=false" >"$OUT_DIR/client$i.pipeline"
  i=$((i + 1))
done

# The first client alone shows that the camera streams at all, so a failure
# below is attributable to the concurrent clients.
for first_client in $CLIENTS; do
  break
done
gstreamer_parse_stream_spec "${first_client#*:}"
pipe=$(cat "$OUT_DIR/client1.pipeline")
log_info "baseline: gst-launch-1.0 $pipe"
if ! gstreamer_run_live_pipeline "$DURATION" "$OUT_DIR/baseline.log" "$pipe"; then
  tail -n 15 "$OUT_DIR/baseline.log" | sed 's/^/[baseline] /'
  gstreamer_qmmf_open_evidence "$OUT_DIR/camera-open.txt"
  test_result_finish FAIL "Client $first_client alone did not stream: $GSTREAMER_RUN_REASON; $GSTREAMER_QMMF_OPEN_EVIDENCE, see $OUT_DIR/baseline.log"
fi
if gstreamer_check_stream "$OUT_DIR/baseline.log" client1 "$FORMAT" "$GSTREAMER_SPEC_W" "$GSTREAMER_SPEC_H" "$GSTREAMER_SPEC_FPS" "$stream_seconds" "$FPS_TOLERANCE" "$MAX_GAP_MS"; then
  log_info "baseline $first_client: $GSTREAMER_STREAM_SUMMARY"
else
  test_result_finish FAIL "baseline $first_client alone: $GSTREAMER_STREAM_REASON ($GSTREAMER_STREAM_SUMMARY), see $OUT_DIR/baseline.log"
fi

# ---------------------------------------------------- concurrent run
i=1
while [ "$i" -le "$client_count" ]; do
  # Results of an earlier run in the same evidence directory must not be
  # read for a client that was killed before it wrote its own.
  rm -f "$OUT_DIR/client$i.start" "$OUT_DIR/client$i.rc" "$OUT_DIR/client$i.end"
  pipe=$(cat "$OUT_DIR/client$i.pipeline")
  log_info "client $i: gst-launch-1.0 $pipe"
  (
    monotonic_ms_now
    printf '%s\n' "$MONOTONIC_MS" >"$OUT_DIR/client$i.start"
    gstreamer_run_live_pipeline "$DURATION" "$OUT_DIR/client$i.log" "$pipe"
    printf '%s %s\n' "$?" "$GSTREAMER_RUN_REASON" >"$OUT_DIR/client$i.rc"
    monotonic_ms_now
    printf '%s\n' "$MONOTONIC_MS" >"$OUT_DIR/client$i.end"
  ) &
  pids="$pids $!"
  i=$((i + 1))
done
for pid in $pids; do
  wait "$pid"
done
# All waited for, their ids may be reused from here on.
pids=""

last_start=0
first_end=""
i=1
while [ "$i" -le "$client_count" ]; do
  start=$(cat "$OUT_DIR/client$i.start" 2>/dev/null)
  end=$(cat "$OUT_DIR/client$i.end" 2>/dev/null)
  log_info "client $i: started ${start:-?} ms, ended ${end:-?} ms (monotonic)"
  if is_unsigned_number "$start" && [ "$start" -gt "$last_start" ]; then
    last_start=$start
  fi
  if is_unsigned_number "$end" && { [ -z "$first_end" ] || [ "$end" -lt "$first_end" ]; }; then
    first_end=$end
  fi
  i=$((i + 1))
done
overlap=0
if [ -n "$first_end" ] && [ "$last_start" -lt "$first_end" ]; then
  overlap=$((first_end - last_start))
fi
# Process start and end include plugin loading, camera start-up and
# teardown, so the overlap must cover at least half of the run time.
min_overlap=$((DURATION * 1000 / 2))
log_info "All $client_count clients ran together for $overlap ms (needs at least $min_overlap ms, half of the ${DURATION}s run)"

i=1
for client in $CLIENTS; do
  gstreamer_parse_stream_spec "${client#*:}"
  id="client${i}_camera${client%%:*}_${client#*:}"
  read -r rc reason <"$OUT_DIR/client$i.rc" || rc=1
  if [ "$rc" != 0 ]; then
    tail -n 15 "$OUT_DIR/client$i.log" | sed "s/^/[$id] /"
    test_result_record FAIL "$id: pipeline failed while $client_count clients ran: ${reason:-no status}, see $OUT_DIR/client$i.log"
  elif gstreamer_check_stream "$OUT_DIR/client$i.log" "client$i" "$FORMAT" "$GSTREAMER_SPEC_W" "$GSTREAMER_SPEC_H" "$GSTREAMER_SPEC_FPS" "$stream_seconds" "$FPS_TOLERANCE" "$MAX_GAP_MS"; then
    test_result_record PASS "$id: $GSTREAMER_STREAM_SUMMARY"
  else
    test_result_record FAIL "$id while $client_count clients ran: $GSTREAMER_STREAM_REASON ($GSTREAMER_STREAM_SUMMARY), see $OUT_DIR/client$i.log"
  fi
  i=$((i + 1))
done

if ! gstreamer_qmmf_server_healthy "$SERVER_SOCKET"; then
  test_result_record FAIL "After $client_count concurrent clients: $GSTREAMER_SERVER_REASON"
fi

if [ "$overlap" -lt "$min_overlap" ]; then
  test_result_finish_skip_unless_failed "The $client_count clients ran together for only $overlap ms, less than half of the ${DURATION}s run (last start $last_start ms, first end ${first_end:-?} ms)"
fi
test_result_finish
