#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_MetaMux_Stability: runs qtimetamux and qtimlmetaextractor pipelines
# back to back for many iterations, alternating NV12 and RGBA video and
# cycling through nine metadata streams. Every iteration must finish and
# give back on every frame its own detection box with the frame timestamp.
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

TESTNAME="IMSDK_MetaMux_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=100
MAX_SECONDS=900
FRAMES=30
TIMEOUT=60
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --iterations N        Pipelines to run, 1 to 100000 (default $ITERATIONS). Iteration i uses
                        metadata stream ((i-1) mod 9)+1, NV12 video on odd and RGBA on even ones
  --max-seconds N       Stop starting iterations after this time, 0 = no limit (default $MAX_SECONDS)
  --frames N            Frames per pipeline (default $FRAMES)
  --timeout SEC         Bound for each pipeline (default $TIMEOUT)
  --require 0|1         1 = FAIL instead of SKIP when qtimetamux or qtimlmetaextractor is not installed
  --install 0|1         0 = never install IMSDK packages on Debian/Ubuntu (default 1)
  --out-dir DIR         Evidence directory without spaces (default ./logs_$TESTNAME)
USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --iterations|--max-seconds|--frames|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --iterations) ITERATIONS="$2" ;;
        --max-seconds) MAX_SECONDS="$2" ;;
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

is_decimal_in_range "$ITERATIONS" 1 100000 || test_result_finish FAIL "--iterations takes 1 to 100000 (got '$ITERATIONS')"
is_unsigned_number "$MAX_SECONDS" || test_result_finish FAIL "--max-seconds takes a non-negative integer (got '$MAX_SECONDS')"
for value in "$FRAMES" "$TIMEOUT"; do
  is_decimal_in_range "$value" 1 100000 ||
    test_result_finish FAIL "--frames and --timeout take positive integers (got '$value')"
done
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
log_info "Iterations: $ITERATIONS, 640x480, frames=$FRAMES, nine metadata streams, timeout ${TIMEOUT}s, time budget ${MAX_SECONDS}s"
log_info "Evidence: $OUT_DIR"

for element in qtimetamux qtimlmetaextractor; do
  gstreamer_imsdk_element_ready "$element" "$INSTALL" "$OUT_DIR/$element.inspect.txt" "" "" ""
  case $? in
    0) ;;
    1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
    *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
  esac
done
gstreamer_need_elements "install gst-plugins-base (videotestsrc) and the GStreamer core elements" videotestsrc filesrc filesink

s=1
while [ "$s" -le 9 ]; do
  gstreamer_mlmeta_sequence_write "$OUT_DIR/stream$s.meta.txt" "$FRAMES" "$s" ||
    test_result_finish FAIL "Cannot write the metadata stream $OUT_DIR/stream$s.meta.txt"
  s=$((s + 1))
done

# run_iteration <n>: one pipeline of iteration <n>, bound to this suite's
# evidence names. Sets ITERATION_WHAT and ITERATION_REASON.
run_iteration() {
  ri_s=$(( ($1 - 1) % 9 + 1 ))
  ri_fmt=NV12
  [ $(($1 % 2)) -eq 0 ] && ri_fmt=RGBA
  ITERATION_WHAT="stream $ri_s, $ri_fmt"
  ITERATION_REASON=""
  ri_out="$OUT_DIR/iteration.txt"
  rm -f "${ri_out:?}"
  ITERATION_PIPE="videotestsrc num-buffers=$FRAMES ! video/x-raw,format=$ri_fmt,width=640,height=480,framerate=30/1 ! qtimetamux name=mux mode=async ! qtimlmetaextractor ! text/x-raw,format=utf8 ! filesink location=$ri_out filesrc location=$OUT_DIR/stream$ri_s.meta.txt ! text/x-raw,format=utf8 ! mux.data_0"
  [ "$1" -eq 1 ] && log_info "iteration 1 ($ITERATION_WHAT): gst-launch-1.0 $ITERATION_PIPE"
  if ! gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/iteration.log" "$ITERATION_PIPE"; then
    ITERATION_REASON="pipeline failed: $GSTREAMER_RUN_REASON"
    return 1
  fi
  if ! gstreamer_mlmeta_detection_parse "$ri_out" >"$OUT_DIR/iteration.parsed.txt"; then
    ITERATION_REASON="qtimlmetaextractor wrote no output file"
    return 1
  fi
  if ! gstreamer_mlmeta_sequence_check "$OUT_DIR/iteration.parsed.txt" "$FRAMES" "$ri_s"; then
    ITERATION_REASON=$GSTREAMER_MLMETA_REASON
    return 1
  fi
  return 0
}

# Durations below are read from /proc/uptime. Seed the wall clock and wait
# for the time sync once first, so an NTP step lands before the measurement.
ensure_reasonable_clock || log_warn "System clock is still implausible: $(date 2>/dev/null)"
wait_for_time_sync 20 || log_warn "Continuing with an unsynchronized clock: $(date -u 2>/dev/null)"

: >"$OUT_DIR/iteration_ms.txt"
failed=0
first_failure=""
monotonic_ms_now
run_start=$MONOTONIC_MS
ran=0
n=1
while [ "$n" -le "$ITERATIONS" ]; do
  monotonic_ms_now
  t0=$MONOTONIC_MS
  if [ "$MAX_SECONDS" -gt 0 ] && [ $((t0 - run_start)) -ge $((MAX_SECONDS * 1000)) ]; then
    log_warn "Time budget of ${MAX_SECONDS}s reached after $ran of $ITERATIONS iterations, no further iteration is started"
    break
  fi
  ran=$n
  if run_iteration "$n"; then
    monotonic_ms_now
    printf '%s\n' $((MONOTONIC_MS - t0)) >>"$OUT_DIR/iteration_ms.txt"
    log_info "iteration $n/$ITERATIONS ($ITERATION_WHAT): PASS in $((MONOTONIC_MS - t0)) ms"
  else
    failed=$((failed + 1))
    cp "$OUT_DIR/iteration.log" "$OUT_DIR/iteration$n.log" 2>/dev/null
    [ -f "$OUT_DIR/iteration.txt" ] && mv "$OUT_DIR/iteration.txt" "$OUT_DIR/iteration$n.txt"
    log_info "iteration $n: gst-launch-1.0 $ITERATION_PIPE"
    tail -n 15 "$OUT_DIR/iteration$n.log" 2>/dev/null | sed "s/^/[iteration $n] /"
    log_fail "iteration $n/$ITERATIONS ($ITERATION_WHAT): $ITERATION_REASON, see $OUT_DIR/iteration$n.log"
    [ -n "$first_failure" ] || first_failure="iteration $n ($ITERATION_WHAT): $ITERATION_REASON"
  fi
  n=$((n + 1))
done
rm -f "$OUT_DIR/iteration.txt"

if summary=$(numeric_min_median_max "$OUT_DIR/iteration_ms.txt"); then
  # shellcheck disable=SC2086 # split the count, min, median and max fields
  set -- $summary
  log_info "Passing iterations: $1, duration min=$2 ms median=$3 ms max=$4 ms"
fi
if [ "$failed" -gt 0 ]; then
  test_result_record FAIL "$failed of $ran iterations failed, first: $first_failure"
else
  budget_note=""
  [ "$ran" -lt "$ITERATIONS" ] && budget_note=", stopped at the ${MAX_SECONDS}s budget"
  test_result_record PASS "$ran of $ITERATIONS iterations passed$budget_note, every frame carried its own box with the frame timestamp"
fi
test_result_finish
