#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Functional rate-control validation: camera frames from libcamerasrc encoded by v4l2h264enc/v4l2h265enc in CBR, VBR and MBR; judges bitrate, frame count, delivery gaps and profile.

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
  echo "Camera_Encode_RateControl_Libcamera FAIL" >"$SCRIPT_DIR/Camera_Encode_RateControl_Libcamera.res" 2>/dev/null || true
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

TESTNAME="Camera_Encode_RateControl_Libcamera"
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


printf 'case\tverdict\tfps\tavg_bps\terr_pct\tmax_gap_ms\tprofile\treason\n' >"$TABLE"
lcr_case_list "$LCR_CASES" >"$RESULTS_DIR/cases.list"
[ -s "$RESULTS_DIR/cases.list" ] || test_result_finish FAIL "no cases selected (--cases '$LCR_CASES')"
idx=0
while IFS= read -r spec; do
  idx=$((idx + 1))
  name=$(lcr_case_name "$idx" "$spec")
  if ! lcr_split_case "$spec"; then
    test_result_record FAIL "$name: malformed case '$spec', expected codec:mode:res:bitrate[:profile]"
    continue
  fi
  lcr_run_case "$name" "$LCS_CODEC" "$LCS_MODE" "$LCS_RES" "$LCR_FPS" "$LCS_RATE" "$LCS_PROF" "$LCR_DURATION" "$RESULTS_DIR"
  crc=$?
  case "$crc" in
    0) verdict=PASS ;;
    2) verdict=SKIP ;;
    *) verdict=FAIL ;;
  esac
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$verdict" "$LCR_FPS_OBS" "$LCR_AVG_BPS" "$LCR_ERR_PCT" "$LCR_MAXGAP_MS" "${LCR_PROFILE:-}" "$LCR_REASON" >>"$TABLE"
  test_result_record "$verdict" "$LCR_REASON"
done <"$RESULTS_DIR/cases.list"
log_info "$TESTNAME: result table $TABLE"
cat "$TABLE"

test_result_finish
