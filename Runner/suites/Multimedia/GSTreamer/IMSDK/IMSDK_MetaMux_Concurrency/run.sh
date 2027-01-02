#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_MetaMux_Concurrency: runs several qtimetamux and qtimlmetaextractor
# pipelines at the same time in separate processes, each muxing its own
# metadata stream (a detection box per frame with a stream-specific label,
# id, colour and position) into video played at 30 fps. Every instance must
# overlap the others, finish, and give back on every frame its own box,
# never another instance's, with the frame timestamp.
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

TESTNAME="IMSDK_MetaMux_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
INSTANCES=4
FRAMES=150
TIMEOUT=120
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --instances N         Concurrent pipelines, 2 to 9 (default $INSTANCES). Odd instances run NV12,
                        even ones RGBA, all 640x480
  --frames N            Frames per pipeline at 30 fps, at least 30 (default $FRAMES)
  --timeout SEC         Bound for each pipeline (default $TIMEOUT)
  --require 0|1         1 = FAIL instead of SKIP when qtimetamux or qtimlmetaextractor is not installed
  --install 0|1         0 = never install IMSDK packages on Debian/Ubuntu (default 1)
  --out-dir DIR         Evidence directory without spaces (default ./logs_$TESTNAME)
USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
pids=""
# stop_instances: cleanup callback, stops the background pipelines and their
# gst-launch-1.0 children when the test is interrupted.
stop_instances() {
  [ -n "$pids" ] || return 0
  # shellcheck disable=SC2086 # pids is a list of process ids.
  stop_saved=$(process_descendants $pids 2>/dev/null)
  # shellcheck disable=SC2086 # pids is a list of process ids.
  kill $pids 2>/dev/null
  process_kill_saved TERM "$stop_saved"
  return 0
}
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=stop_instances
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --instances|--frames|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --instances) INSTANCES="$2" ;;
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

is_decimal_in_range "$INSTANCES" 2 9 || test_result_finish FAIL "--instances takes 2 to 9 (got '$INSTANCES')"
is_decimal_in_range "$FRAMES" 30 100000 || test_result_finish FAIL "--frames takes 30 or more, one second at 30 fps (got '$FRAMES')"
is_decimal_in_range "$TIMEOUT" 1 100000 || test_result_finish FAIL "--timeout takes a positive integer (got '$TIMEOUT')"
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "${OUT_DIR:?}/.write_test"

log_info "=== $TESTNAME ==="
log_info "Instances: $INSTANCES, 640x480 at 30 fps, frames=$FRAMES, one stream-specific box per frame, timeout ${TIMEOUT}s"
log_info "Evidence: $OUT_DIR"

for element in qtimetamux qtimlmetaextractor; do
  gstreamer_imsdk_element_ready "$element" "$INSTALL" "$OUT_DIR/$element.inspect.txt" "" "" ""
  case $? in
    0) ;;
    1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
    *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
  esac
done
gstreamer_need_elements "install gst-plugins-base (videotestsrc) and the GStreamer core elements" videotestsrc identity filesrc filesink

i=1
while [ "$i" -le "$INSTANCES" ]; do
  gstreamer_mlmeta_sequence_write "$OUT_DIR/instance$i.meta.txt" "$FRAMES" "$i" ||
    test_result_finish FAIL "Cannot write the metadata stream $OUT_DIR/instance$i.meta.txt"
  i=$((i + 1))
done
log_info "Metadata streams written, instance 1 frame 0: $(gstreamer_mlmeta_sequence_box 0 1)"

# Durations below are read from /proc/uptime. Seed the wall clock and wait
# for the time sync once first, so an NTP step lands before the measurement.
ensure_reasonable_clock || log_warn "System clock is still implausible: $(date 2>/dev/null)"
wait_for_time_sync 20 || log_warn "Continuing with an unsynchronized clock: $(date -u 2>/dev/null)"

# ------------------------------------------------------- concurrent run
i=1
while [ "$i" -le "$INSTANCES" ]; do
  fmt=NV12
  [ $((i % 2)) -eq 0 ] && fmt=RGBA
  rm -f "$OUT_DIR/instance$i.txt"
  # identity sync=true plays the frames at 30 fps and keeps their timestamps.
  dut_pipe="videotestsrc num-buffers=$FRAMES ! video/x-raw,format=$fmt,width=640,height=480,framerate=30/1 ! identity sync=true ! qtimetamux name=mux mode=async ! qtimlmetaextractor ! text/x-raw,format=utf8 ! filesink location=$OUT_DIR/instance$i.txt filesrc location=$OUT_DIR/instance$i.meta.txt ! text/x-raw,format=utf8 ! mux.data_0"
  log_info "instance $i ($fmt): gst-launch-1.0 $dut_pipe"
  (
    monotonic_ms_now
    printf '%s\n' "$MONOTONIC_MS" >"$OUT_DIR/instance$i.start"
    gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/instance$i.log" "$dut_pipe"
    printf '%s %s\n' "$?" "$GSTREAMER_RUN_REASON" >"$OUT_DIR/instance$i.rc"
    monotonic_ms_now
    printf '%s\n' "$MONOTONIC_MS" >"$OUT_DIR/instance$i.end"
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
while [ "$i" -le "$INSTANCES" ]; do
  start=$(cat "$OUT_DIR/instance$i.start" 2>/dev/null)
  end=$(cat "$OUT_DIR/instance$i.end" 2>/dev/null)
  log_info "instance $i: started ${start:-?} ms, ended ${end:-?} ms (monotonic)"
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
min_overlap=$((FRAMES * 1000 / 30 / 2))
log_info "All $INSTANCES instances ran together for $overlap ms (needs at least $min_overlap ms, half of the ${FRAMES}-frame stream at 30 fps)"

i=1
while [ "$i" -le "$INSTANCES" ]; do
  read -r rc reason <"$OUT_DIR/instance$i.rc" || rc=1
  id="instance$i"
  if [ "$rc" != 0 ]; then
    tail -n 15 "$OUT_DIR/instance$i.log" | sed "s/^/[$id] /"
    test_result_record FAIL "$id: pipeline failed while $INSTANCES instances ran: ${reason:-no status}, see $OUT_DIR/instance$i.log"
    i=$((i + 1))
    continue
  fi
  if ! gstreamer_mlmeta_detection_parse "$OUT_DIR/instance$i.txt" >"$OUT_DIR/instance$i.parsed.txt"; then
    test_result_record FAIL "$id: qtimlmetaextractor wrote no output file $OUT_DIR/instance$i.txt"
    i=$((i + 1))
    continue
  fi
  if ! gstreamer_mlmeta_sequence_check "$OUT_DIR/instance$i.parsed.txt" "$FRAMES" "$i"; then
    test_result_record FAIL "$id: $GSTREAMER_MLMETA_REASON while $INSTANCES instances ran, see $OUT_DIR/instance$i.txt"
    i=$((i + 1))
    continue
  fi
  test_result_record PASS "$id: $FRAMES frames, each with its own box of stream $i and the frame timestamp"
  i=$((i + 1))
done

# The instances are started together: pipelines that ran one after
# another tested nothing concurrent, which is a FAIL.
if [ "$overlap" -lt "$min_overlap" ]; then
  test_result_record FAIL "The $INSTANCES instances ran together for only $overlap ms, less than half of the ${FRAMES}-frame stream (last start $last_start ms, first end ${first_end:-?} ms): the pipelines did not stream at the same time, see the instance logs in $OUT_DIR"
fi
test_result_finish
