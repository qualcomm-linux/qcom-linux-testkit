#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# KPI of camera-sourced rate-control encode: delivered camera fps, encoded bitrate and its deviation from target, largest timestamp step; warm-up, median/min/max.
# Standalone: ./run.sh [options] (see --help); same verdict as under LAVA.
# PASS/FAIL/SKIP is written to Camera_Encode_RateControl_QMMF_KPI.res. Always exits 0.

SCRIPT_DIR="$(
  cd "$(dirname "$0")" || exit 1
  pwd
)"
TESTNAME="Camera_Encode_RateControl_QMMF_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
RESULTS_DIR="$SCRIPT_DIR/results"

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
  echo "$TESTNAME FAIL" >"$RES_FILE" 2>/dev/null || true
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
. "$TOOLS/lib_video.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_qmmf_ratecontrol.sh"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# shellcheck disable=SC2317
cleanup() {
  # Only pipelines writing under this results dir; never a name-wide kill.
  qrc_leftover_kill "$RESULTS_DIR"
  return 0
}
# shellcheck disable=SC2034
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Camera_Encode_RateControl_QMMF_KPI interrupted"' HUP INT TERM

SAMPLES="${SAMPLES:-5}"
WARMUPS="${WARMUPS:-1}"
CASE="${CASE:-h264:cbr:1080p:30:high:8000000:nv12}"
MIN_FPS_PCT="${MIN_FPS_PCT:-}"
MAX_BR_DEV_PCT="${MAX_BR_DEV_PCT:-}"
QRC_DURATION="${DURATION:-10}"
export QRC_MEASURE_ONLY=1

usage() {
  cat <<EOF
Usage: $0 [options]
  --samples N          measured runs (SAMPLES, default 5)
  --warmups N          discarded warm-up runs (WARMUPS, default 1)
  --case S             codec:mode:res:fps:profile:bitrate:format (CASE, default h264:cbr:1080p:30:high:8000000:nv12)
  --duration N         stream seconds per run (DURATION, default 10)
  --min-fps-pct N      optional goal: median delivered fps >= N% of requested (MIN_FPS_PCT)
  --max-br-dev-pct N   optional goal: median |bitrate deviation| <= N% (MAX_BR_DEV_PCT)
  --camera-id N        qtiqmmfsrc camera index (CAMERA_ID, default 0)
  --keep-output 0|1    keep the encoded files (KEEP_OUTPUT, default 0)
  --fps-min-pct N      delivered fps >= N% of requested (default 95)
  --frame-min-pct N    encoded frames >= N% of camera frames (default 95)
  --gap-factor N       camera timestamp step above N frame periods is a gap (default 2)
  --warmup-frames N    camera steps not judged for gaps at start (default 5)
  --br-high-pct N      average bitrate <= target + N% (default 30)
  --cbr-low-pct N      CBR average bitrate >= target - N% (default 50)
  --startup-secs N     camera start allowance added to the duration (default 15)
  --probe-secs N       bound of each probe pipeline (default 10)
  --fit-range MODE     auto: fit a stream outside the camera range (qtiqmmfsrc video_%u
                       template) to the largest standard size that fits, bitrate scaled;
                       explicit: SKIP it naming the range (FIT_RANGE, default auto)
  --lava-testcase-id S result name
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --samples)
      if [ $# -lt 2 ] || ! qrc_is_uint "$2"; then
        test_result_finish FAIL "option --samples needs a number"
      fi
      SAMPLES="$2"
      shift 2
      ;;
    --warmups)
      if [ $# -lt 2 ] || ! qrc_is_uint "$2"; then
        test_result_finish FAIL "option --warmups needs a number"
      fi
      WARMUPS="$2"
      shift 2
      ;;
    --case)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        test_result_finish FAIL "option --case needs a value"
      fi
      CASE="$2"
      shift 2
      ;;
    --min-fps-pct)
      if [ $# -lt 2 ] || ! qrc_is_uint "$2"; then
        test_result_finish FAIL "option --min-fps-pct needs a number"
      fi
      MIN_FPS_PCT="$2"
      shift 2
      ;;
    --max-br-dev-pct)
      if [ $# -lt 2 ] || ! qrc_is_uint "$2"; then
        test_result_finish FAIL "option --max-br-dev-pct needs a number"
      fi
      MAX_BR_DEV_PCT="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      qrc_opt_rc=0
      qrc_common_opt "$@" || qrc_opt_rc=$?
      case "$qrc_opt_rc" in
        0) shift 2 ;;
        1) test_result_finish FAIL "unknown option '$1' (see --help)" ;;
        *) test_result_finish FAIL "$QRC_REASON" ;;
      esac
      ;;
  esac
done
if [ -n "$QRC_RESULT_NAME" ]; then
  test_result_init "$QRC_RESULT_NAME" "$RES_FILE" || exit 1
fi

log_info "=== Camera_Encode_RateControl_QMMF_KPI ==="
log_info "Selection: camera=$QRC_CAMERA duration=${QRC_DURATION}s startup_allowance=${QRC_STARTUP_SECS}s"
log_info "Thresholds: fps>=${QRC_FPS_MIN_PCT}% frames>=${QRC_FRAME_MIN_PCT}% gap>${QRC_GAP_FACTOR} periods (warm-up ${QRC_WARMUP_FRAMES}) bitrate<=target+${QRC_BR_HIGH_PCT}% cbr>=target-${QRC_CBR_LOW_PCT}%"
log_info "Environment: kernel=$(uname -r) $("$GSTBIN" --version 2>/dev/null | head -n 1)"
mkdir -p "$RESULTS_DIR" || test_result_finish FAIL "cannot create $RESULTS_DIR"
qrc_clock_prepare

qrc_pre_rc=0
qrc_prereq || qrc_pre_rc=$?
if [ "$qrc_pre_rc" -ne 0 ]; then
  test_result_finish SKIP "$QRC_REASON"
fi
qrc_base_rc=0
qrc_baseline "$RESULTS_DIR/baseline" "baseline" || qrc_base_rc=$?
case "$qrc_base_rc" in
  0) ;;
  1) test_result_finish FAIL "$QRC_REASON" ;;
  *) test_result_finish SKIP "$QRC_REASON" ;;
esac

if [ "$SAMPLES" -lt 1 ]; then
  test_result_finish FAIL "SAMPLES must be >= 1"
fi
qrc_parse_case "$CASE" || test_result_finish FAIL "$QRC_REASON"
qrc_fit_current "case" || test_result_finish SKIP "$QRC_REASON"
QRC_RUN_AS="${C_W}x${C_H}@${C_FPS} ${C_BITRATE}bps"
QRC_RUN_AS_TXT="runs as $QRC_RUN_AS${QRC_FIT_NOTE:+; $QRC_FIT_NOTE}"
[ -z "$QRC_FIT_NOTE" ] || log_info "KPI case $QRC_RUN_AS_TXT"
log_info "KPI workload: $CASE camera=$QRC_CAMERA qtiqmmfsrc -> $QRC_ENC, ${QRC_DURATION}s per run, $WARMUPS warm-up, $SAMPLES samples; build: overlay (CAMX camera stack)"
log_info "Goals: min fps ${MIN_FPS_PCT:-none}% of requested, max bitrate deviation ${MAX_BR_DEV_PCT:-none}%"
TABLE="$RESULTS_DIR/kpi.csv"
printf 'sample,camera_fps_x100,bitrate_bps,abs_deviation_x10_pct,max_step_ms\n' >"$TABLE"
qrc_fps=""; qrc_bps=""; qrc_dev=""; qrc_gap=""
qrc_total=$((WARMUPS + SAMPLES))
qrc_i=0
while [ "$qrc_i" -lt "$qrc_total" ]; do
  qrc_i=$((qrc_i + 1))
  qrc_lab="run$qrc_i"
  QRC_REASON=""
  qrc_rc=0
  qrc_case_run "$QRC_CAMERA" "$CASE" "$((QRC_DURATION + QRC_STARTUP_SECS))" "$RESULTS_DIR/$qrc_lab" "$qrc_lab" || qrc_rc=$?
  case "$qrc_rc" in
    0) ;;
    1) test_result_finish FAIL "run $qrc_i is not a valid measurement: ${QRC_REASON:-see log above}" ;;
    *)
      if [ "$qrc_i" -eq 1 ]; then
        test_result_finish SKIP "$QRC_REASON"
      fi
      test_result_finish FAIL "run $qrc_i of $qrc_total ($CASE, $QRC_RUN_AS_TXT): camera or encoder stopped being usable after $((qrc_i - 1)) valid run(s): $QRC_REASON"
      ;;
  esac
  qrc_abs=${QRC_M_DEV_X10#-}
  if [ "$qrc_i" -le "$WARMUPS" ]; then
    log_info "$qrc_lab: warm-up, discarded (fps_x100=$QRC_M_FPS_X100 bps=$QRC_M_BPS)"
    continue
  fi
  printf '%s,%s,%s,%s,%s\n' "$((qrc_i - WARMUPS))" "$QRC_M_FPS_X100" "$QRC_M_BPS" "$qrc_abs" "$QRC_M_MAXGAP_MS" >>"$TABLE"
  qrc_fps="$qrc_fps $QRC_M_FPS_X100"; qrc_bps="$qrc_bps $QRC_M_BPS"
  qrc_dev="$qrc_dev $qrc_abs"; qrc_gap="$qrc_gap $QRC_M_MAXGAP_MS"
done
log_info "=== KPI samples ==="
log_file_with_label "kpi" "$TABLE" 100
# shellcheck disable=SC2086
qrc_f=$(qrc_median_min_max $qrc_fps)
# shellcheck disable=SC2086
qrc_b=$(qrc_median_min_max $qrc_bps)
# shellcheck disable=SC2086
qrc_d=$(qrc_median_min_max $qrc_dev)
# shellcheck disable=SC2086
qrc_g=$(qrc_median_min_max $qrc_gap)
RESULT_TABLE="$RESULTS_DIR/kpi-summary.txt"
awk -v f="$qrc_f" -v b="$qrc_b" -v d="$qrc_d" -v g="$qrc_g" -v n="$SAMPLES" -v w="$CASE ($QRC_RUN_AS_TXT)" 'BEGIN {
  split(f, F, " "); split(b, B, " "); split(d, D, " "); split(g, G, " ")
  printf "workload %s, %d samples\n", w, n
  printf "%-28s %12s %12s %12s\n", "metric (unit)", "median", "min", "max"
  printf "%-28s %12.2f %12.2f %12.2f\n", "camera delivered (fps)", F[1]/100, F[2]/100, F[3]/100
  printf "%-28s %12d %12d %12d\n", "encoded bitrate (bit/s)", B[1], B[2], B[3]
  printf "%-28s %12.1f %12.1f %12.1f\n", "bitrate |deviation| (%)", D[1]/10, D[2]/10, D[3]/10
  printf "%-28s %12d %12d %12d\n", "max camera step (ms)", G[1], G[2], G[3]
}' >"$RESULT_TABLE"
log_file_with_label "kpi-summary" "$RESULT_TABLE" 20
qrc_fail=0
if [ -n "$MIN_FPS_PCT" ]; then
  qrc_med_fps=${qrc_f%% *}
  if [ "$qrc_med_fps" -lt $((C_FPS * MIN_FPS_PCT)) ]; then
    test_result_record FAIL "median camera fps x100 $qrc_med_fps < goal ${MIN_FPS_PCT}% of ${C_FPS} fps"
    qrc_fail=1
  else
    test_result_record PASS "median camera fps x100 $qrc_med_fps meets goal ${MIN_FPS_PCT}% of ${C_FPS} fps"
  fi
fi
if [ -n "$MAX_BR_DEV_PCT" ]; then
  qrc_med_dev=${qrc_d%% *}
  if [ "$qrc_med_dev" -gt $((MAX_BR_DEV_PCT * 10)) ]; then
    test_result_record FAIL "median |bitrate deviation| x10 $qrc_med_dev above goal ${MAX_BR_DEV_PCT}%"
    qrc_fail=1
  else
    test_result_record PASS "median |bitrate deviation| x10 $qrc_med_dev within goal ${MAX_BR_DEV_PCT}%"
  fi
fi
if [ "$qrc_fail" -eq 0 ]; then
  test_result_record PASS "KPI of $CASE ($QRC_RUN_AS_TXT) measured on $SAMPLES verified samples after $WARMUPS warm-up run(s)"
fi
test_result_finish
