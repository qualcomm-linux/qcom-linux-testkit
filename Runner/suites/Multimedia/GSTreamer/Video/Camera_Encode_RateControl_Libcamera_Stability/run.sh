#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Stability: repeated camera rate-control encode iterations with per-iteration verdict and resource trend.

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
  echo "Camera_Encode_RateControl_Libcamera_Stability FAIL" >"$SCRIPT_DIR/Camera_Encode_RateControl_Libcamera_Stability.res" 2>/dev/null || true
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

TESTNAME="Camera_Encode_RateControl_Libcamera_Stability"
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

LEAK_KB="${LCR_LEAK_KB:-32768}"
SERIES="$RESULTS_DIR/resources.series"
: >"$SERIES"
[ -n "$first_spec" ] || test_result_finish FAIL "no cases selected"
lcr_split_case "$first_spec" || test_result_finish FAIL "malformed case '$first_spec'"
printf 'iteration\tverdict\tframes\tfps\tavg_bps\tmax_gap_ms\tgst_left\treason\n' >"$TABLE"
log_info "$TESTNAME: case '$first_spec' x $LCR_ITERATIONS iterations (leak limit ${LEAK_KB} kB over the run)"
i=0
ran=0
while [ "$i" -lt "$LCR_ITERATIONS" ]; do
  i=$((i + 1))
  lcr_run_case "iter$i" "$LCS_CODEC" "$LCS_MODE" "$LCS_RES" "$LCR_FPS" "$LCS_RATE" "$LCS_PROF" "$LCR_DURATION" "$RESULTS_DIR"
  crc=$?
  left=$(lcr_count_gst)
  snap=$(system_resource_snapshot)
  printf '%s %s\n' "$i" "$snap" >>"$SERIES"
  log_info "iteration $i resources: $snap gst-launch left=$left"
  case "$crc" in
    0) verdict=PASS ;;
    2) verdict=SKIP ;;
    *) verdict=FAIL ;;
  esac
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$i" "$verdict" "$LCR_FRAMES" "$LCR_FPS_OBS" "$LCR_AVG_BPS" "$LCR_MAXGAP_MS" "$left" "$LCR_REASON" >>"$TABLE"
  if [ "$crc" -eq 2 ]; then
    # Only the first iteration decides SKIP; a later one turning inapplicable is a FAIL.
    if [ "$i" -eq 1 ]; then
      test_result_record SKIP "$LCR_REASON"
    else
      test_result_record FAIL "iteration $i of $LCR_ITERATIONS became inapplicable after $ran iteration(s) ran: $LCR_REASON"
    fi
    break
  fi
  ran=$((ran + 1))
  if [ "$crc" -ne 0 ]; then
    test_result_record FAIL "first failing iteration $i of $LCR_ITERATIONS: $LCR_REASON"
    break
  fi
  if [ "$left" -ne 0 ]; then
    test_result_record FAIL "iteration $i left $left gst-launch-1.0 process(es) running"
    break
  fi
done
cat "$TABLE"
if [ "$ran" -eq "$LCR_ITERATIONS" ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
  test_result_record PASS "$ran of $LCR_ITERATIONS iterations delivered the requested rate, bitrate, profile and no gap"
  for counter in kernel_kb sunreclaim_kb; do
    if trend=$(system_resource_trend_growth "$counter" "$SERIES" "$LEAK_KB" iteration); then
      log_info "$counter trend within ${LEAK_KB} kB: $trend"
    else
      trc=$?
      if [ "$trc" -eq 1 ]; then
        test_result_record FAIL "$counter grows steadily across iterations: $trend (limit ${LEAK_KB} kB)"
      else
        log_warn "$counter trend not judged (rc=$trc, need >= 3 iterations)"
      fi
    fi
  done
fi

test_result_finish
