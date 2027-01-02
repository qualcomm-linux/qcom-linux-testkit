#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# KPI: delivered fps, average bitrate, bitrate error and frame gap of the camera rate-control encode, median/min/max of several samples.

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
  echo "Camera_Encode_RateControl_Libcamera_KPI FAIL" >"$SCRIPT_DIR/Camera_Encode_RateControl_Libcamera_KPI.res" 2>/dev/null || true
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

TESTNAME="Camera_Encode_RateControl_Libcamera_KPI"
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

[ -n "$first_spec" ] || test_result_finish FAIL "no cases selected"
lcr_split_case "$first_spec" || test_result_finish FAIL "malformed case '$first_spec'"
log_info "$TESTNAME: workload camera -> $LCS_CODEC $LCS_MODE ${LCS_RES}@${LCR_FPS} target ${LCS_RATE}bps, warm-up $LCR_WARMUP, samples $LCR_SAMPLES, build $(uname -r)"
printf 'sample\tfps\tavg_bps\tbitrate_err_pct\tmax_gap_ms\tframes\n' >"$TABLE"
w=0
while [ "$w" -lt "$LCR_WARMUP" ]; do
  w=$((w + 1))
  lcr_run_case "warmup$w" "$LCS_CODEC" "$LCS_MODE" "$LCS_RES" "$LCR_FPS" "$LCS_RATE" "$LCS_PROF" "$LCR_DURATION" "$RESULTS_DIR"
  wrc=$?
  log_info "warm-up $w (discarded): rc=$wrc $LCR_REASON"
  # SKIP is decided by the first run only; later, the same case turning
  # inapplicable is a FAIL.
  if [ "$wrc" -eq 2 ]; then
    [ "$w" -eq 1 ] && test_result_finish SKIP "$LCR_REASON"
    test_result_finish FAIL "warm-up $w became inapplicable after warm-up 1 ran: $LCR_REASON"
  fi
done
fps_l=""; bps_l=""; err_l=""; gap_l=""
s=0
bad=0
while [ "$s" -lt "$LCR_SAMPLES" ]; do
  s=$((s + 1))
  lcr_run_case "sample$s" "$LCS_CODEC" "$LCS_MODE" "$LCS_RES" "$LCR_FPS" "$LCS_RATE" "$LCS_PROF" "$LCR_DURATION" "$RESULTS_DIR"
  src=$?
  if [ "$src" -eq 2 ]; then
    if [ "$s" -eq 1 ] && [ "$LCR_WARMUP" -eq 0 ]; then
      test_result_finish SKIP "$LCR_REASON"
    fi
    bad=$((bad + 1))
    test_result_record FAIL "sample $s became inapplicable after an earlier run of the same case: $LCR_REASON"
    continue
  fi
  log_info "sample $s: rc=$src $LCR_REASON"
  if [ "$src" -ne 0 ]; then
    bad=$((bad + 1))
    test_result_record FAIL "sample $s is not a valid measurement: $LCR_REASON"
    continue
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$s" "$LCR_FPS_OBS" "$LCR_AVG_BPS" "$LCR_ERR_PCT" "$LCR_MAXGAP_MS" "$LCR_FRAMES" >>"$TABLE"
  fps_l="$fps_l $LCR_FPS_OBS"; bps_l="$bps_l $LCR_AVG_BPS"; err_l="$err_l $LCR_ERR_PCT"; gap_l="$gap_l $LCR_MAXGAP_MS"
done
cat "$TABLE"
if [ "$bad" -eq 0 ]; then
  # shellcheck disable=SC2086
  fps_med=$(lcr_stat median $fps_l)
  # shellcheck disable=SC2086
  bps_med=$(lcr_stat median $bps_l)
  # shellcheck disable=SC2086
  err_abs=$(for e in $err_l; do awk -v e="$e" 'BEGIN { if (e < 0) e = -e; print e }'; done)
  # shellcheck disable=SC2086
  err_med=$(lcr_stat median $err_abs)
  {
    printf 'metric\tunit\tmin\tmedian\tmax\n'
    # shellcheck disable=SC2086
    printf 'delivered_fps\tfps\t%s\t%s\t%s\n' "$(lcr_stat min $fps_l)" "$fps_med" "$(lcr_stat max $fps_l)"
    # shellcheck disable=SC2086
    printf 'average_bitrate\tbps\t%s\t%s\t%s\n' "$(lcr_stat min $bps_l)" "$bps_med" "$(lcr_stat max $bps_l)"
    # shellcheck disable=SC2086
    printf 'abs_bitrate_error\tpercent\t%s\t%s\t%s\n' "$(lcr_stat min $err_abs)" "$err_med" "$(lcr_stat max $err_abs)"
    # shellcheck disable=SC2086
    printf 'max_frame_gap\tms\t%s\t%s\t%s\n' "$(lcr_stat min $gap_l)" "$(lcr_stat median $gap_l)" "$(lcr_stat max $gap_l)"
  } >"$RESULTS_DIR/$TESTNAME.summary.tsv"
  log_info "$TESTNAME KPI summary ($LCS_CODEC $LCS_MODE $LCS_RES@$LCR_FPS, $LCR_SAMPLES samples):"
  cat "$RESULTS_DIR/$TESTNAME.summary.tsv"
  test_result_record PASS "measured $LCR_SAMPLES samples: median ${fps_med} fps, ${bps_med} bps, abs bitrate error median ${err_med}%"
  if [ -n "$LCR_MIN_FPS" ]; then
    if [ "$(awk -v m="$fps_med" -v g="$LCR_MIN_FPS" 'BEGIN { print (m + 0 < g + 0) ? 1 : 0 }')" = 1 ]; then
      test_result_record FAIL "median delivered ${fps_med} fps is below the goal $LCR_MIN_FPS fps"
    fi
  fi
  if [ -n "$LCR_MAX_BITRATE_ERR_PCT" ]; then
    if [ "$(awk -v m="$err_med" -v g="$LCR_MAX_BITRATE_ERR_PCT" 'BEGIN { print (m + 0 > g + 0) ? 1 : 0 }')" = 1 ]; then
      test_result_record FAIL "median bitrate error ${err_med}% exceeds the goal ${LCR_MAX_BITRATE_ERR_PCT}%"
    fi
  fi
fi

test_result_finish
