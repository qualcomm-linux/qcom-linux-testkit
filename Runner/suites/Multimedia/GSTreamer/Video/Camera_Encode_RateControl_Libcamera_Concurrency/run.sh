#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Concurrency: camera rate-control encode while parallel hardware decode clients play back; the solo run is logged as a reference only, the verdict applies the same absolute thresholds to both runs.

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
  echo "Camera_Encode_RateControl_Libcamera_Concurrency FAIL" >"$SCRIPT_DIR/Camera_Encode_RateControl_Libcamera_Concurrency.res" 2>/dev/null || true
  exit 0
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
. "$TOOLS/camera/lib_camera.sh"
# shellcheck disable=SC1091
. "$TOOLS/camera/lib_camera_rdi.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_camera_ratecontrol.sh"

TESTNAME="Camera_Encode_RateControl_Libcamera_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
RESULTS_DIR="$SCRIPT_DIR/results/$TESTNAME"
# shellcheck disable=SC2034 # Not every suite writes a table.
TABLE="$RESULTS_DIR/$TESTNAME.tsv"
test_result_init "$TESTNAME" "$RES_FILE" || exit 0
mkdir -p "$RESULTS_DIR" || test_result_finish FAIL "cannot create $RESULTS_DIR"

# cleanup: stop test-owned processes and files; restores nothing else because
# the suite changes no system state.
suite_cleanup() {
  lcr_kill_active
  if command -v stop_workers >/dev/null 2>&1; then
    stop_workers
  fi
  return 0
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=suite_cleanup

on_signal() {
  test_result_finalize FAIL "interrupted by signal"
  exit 0
}
trap on_signal HUP INT TERM

lcr_parse_opts "$@"
rc=$?
if [ "$rc" -eq 1 ]; then
  lcr_usage
  exit 0
elif [ "$rc" -ne 0 ]; then
  lcr_usage
  test_result_finish FAIL "invalid options: $LCR_REASON"
fi

log_info "$TESTNAME: cases='$LCR_CASES' duration=${LCR_DURATION}s fps=$LCR_FPS cbr_tol=$LCR_CBR_TOL_PCT vbr_tol=$LCR_VBR_TOL_PCT mbr_tol=$LCR_MBR_TOL_PCT fps_tol=$LCR_FPS_TOL_PCT min_frame_pct=$LCR_MIN_FRAME_PCT gap_factor=$LCR_GAP_FACTOR"
log_info "$TESTNAME: kernel $(uname -r) results in $RESULTS_DIR"
# Seed the clock before the first case so console timestamps are real; an NTP
# step can still follow, so durations stay on the monotonic uptime clock.
ensure_reasonable_clock || log_warn "$TESTNAME: system clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "$TESTNAME: system clock is not synchronized; durations stay monotonic"

first_spec=$(lcr_case_list "$LCR_CASES" | head -n 1)

CLIP=""
STOP_FILE="$RESULTS_DIR/stop"
WORKER_PIDS=""
stop_workers() {
  : >"$STOP_FILE" 2>/dev/null || true
  for wp in $WORKER_PIDS; do
    wait "$wp" 2>/dev/null || true
  done
  WORKER_PIDS=""
}

# decode_worker <index> <codec>: decodes the clip in a loop until the stop file
# exists. One line per run in decode<index>.rc: the gst-launch exit status. The
# log of the first failing run is kept as decode<index>.fail.log.
decode_worker() {
  case "$2" in
    h264) dw_dec=v4l2h264dec; dw_par=h264parse ;;
    *) dw_dec=v4l2h265dec; dw_par=h265parse ;;
  esac
  log_info "[CMD] decode client $1, repeated until the stop file exists: gst-launch-1.0 -q filesrc location=$CLIP ! $dw_par ! $dw_dec ! fakesink sync=false  (bounded 60s per run, log $RESULTS_DIR/decode$1.log)"
  while [ ! -e "$STOP_FILE" ]; do
    gstreamer_run_bounded 60 TERM gst-launch-1.0 -q filesrc location="$CLIP" ! "$dw_par" ! "$dw_dec" ! fakesink sync=false >"$RESULTS_DIR/decode$1.log" 2>&1
    dw_rc=$?
    echo "$dw_rc" >>"$RESULTS_DIR/decode$1.rc"
    if [ "$dw_rc" -ne 0 ] && [ ! -e "$RESULTS_DIR/decode$1.fail.log" ]; then
      cp "$RESULTS_DIR/decode$1.log" "$RESULTS_DIR/decode$1.fail.log" 2>/dev/null || true
    fi
  done
}

[ -n "$first_spec" ] || test_result_finish FAIL "no cases selected"
lcr_split_case "$first_spec" || test_result_finish FAIL "malformed case '$first_spec'"
case "$LCS_CODEC" in
  h264) dec_el=v4l2h264dec ;;
  *) dec_el=v4l2h265dec ;;
esac
lcr_prereq "$LCS_CODEC"
case $? in
  0) ;;
  1) test_result_finish FAIL "$LCR_REASON" ;;
  *) test_result_finish SKIP "$LCR_REASON" ;;
esac
lcr_element_check "$dec_el" "$RESULTS_DIR"
case $? in
  0) ;;
  1) test_result_finish FAIL "parallel playback decoder: $LCR_REASON" ;;
  *) test_result_finish SKIP "parallel playback decoder: $LCR_REASON" ;;
esac
CLIP="$RESULTS_DIR/decode_clip.$LCS_CODEC"
lcr_make_decode_clip "$LCS_CODEC" "$CLIP"
mrc=$?
case "$mrc" in
  2) test_result_finish SKIP "v4l2 encoder element for $LCS_CODEC is not available; cannot generate the decode clip" ;;
  3) test_result_finish SKIP "timeout(1) is not available; cannot generate the decode clip" ;;
esac
if [ "$mrc" -ne 0 ] || [ ! -s "$CLIP" ]; then
  log_info "decode clip generation log tail:"
  tail -n 20 "$CLIP.log" 2>/dev/null
  test_result_finish FAIL "decode clip generation with the present v4l2 encoder failed (rc=$mrc, $(wc -c <"$CLIP" 2>/dev/null || echo 0) bytes)"
fi
log_info "$TESTNAME: decode clip $CLIP $(wc -c <"$CLIP") bytes, $LCR_DECODE_CLIENTS parallel decode client(s)"

# Solo run: reference for the camera encode without a competing decoder.
name=solo
lcr_run_case "$name" "$LCS_CODEC" "$LCS_MODE" "$LCS_RES" "$LCR_FPS" "$LCS_RATE" "$LCS_PROF" "$LCR_DURATION" "$RESULTS_DIR"
src=$?
solo_fps="$LCR_FPS_OBS"; solo_bps="$LCR_AVG_BPS"
case "$src" in
  0) test_result_record PASS "solo reference: $LCR_REASON" ;;
  2) test_result_finish SKIP "$LCR_REASON" ;;
  *) test_result_record FAIL "solo reference encode failed, no concurrency verdict is possible: $LCR_REASON"
     test_result_finish ;;
esac

rm -f "$STOP_FILE" "$RESULTS_DIR"/decode*.rc "$RESULTS_DIR"/decode*.fail.log
w=1
while [ "$w" -le "$LCR_DECODE_CLIENTS" ]; do
  decode_worker "$w" "$LCS_CODEC" &
  WORKER_PIDS="$WORKER_PIDS $!"
  w=$((w + 1))
done
sleep 2
lcr_run_case concurrent "$LCS_CODEC" "$LCS_MODE" "$LCS_RES" "$LCR_FPS" "$LCS_RATE" "$LCS_PROF" "$LCR_DURATION" "$RESULTS_DIR"
crc=$?
stop_workers
case "$crc" in
  0) test_result_record PASS "camera encode with $LCR_DECODE_CLIENTS parallel decode client(s): $LCR_REASON" ;;
  2) test_result_record FAIL "camera encode under parallel decode became inapplicable after the solo run of the same case ran: $LCR_REASON" ;;
  *) test_result_record FAIL "camera encode under parallel decode: $LCR_REASON" ;;
esac
log_info "solo: ${solo_fps}fps ${solo_bps}bps; concurrent: ${LCR_FPS_OBS}fps ${LCR_AVG_BPS}bps"

w=1
while [ "$w" -le "$LCR_DECODE_CLIENTS" ]; do
  rcf="$RESULTS_DIR/decode$w.rc"
  runs=0; bad=0
  if [ -s "$rcf" ]; then
    runs=$(wc -l <"$rcf" | tr -d ' ')
    bad=$(grep -vc '^0$' "$rcf")
  fi
  log_info "decode client $w: runs=$runs failed=$bad rc=[$(tr '\n' ' ' <"$rcf" 2>/dev/null)]"
  if [ "$runs" -lt 1 ]; then
    log_info "decode client $w: log tail of the unfinished run:"
    tail -n 20 "$RESULTS_DIR/decode$w.log" 2>/dev/null
    test_result_record FAIL "decode client $w never completed a playback run during the camera encode"
  elif [ "$bad" -gt 0 ]; then
    log_info "decode client $w: log tail of the first failing playback run (exit $(grep -v '^0$' "$rcf" | head -n 1)):"
    tail -n 20 "$RESULTS_DIR/decode$w.fail.log" 2>/dev/null
    test_result_record FAIL "decode client $w: $bad of $runs playback runs failed (first failure log tail above)"
  else
    test_result_record PASS "decode client $w: $runs playback runs, all exit 0"
  fi
  w=$((w + 1))
done

test_result_finish
