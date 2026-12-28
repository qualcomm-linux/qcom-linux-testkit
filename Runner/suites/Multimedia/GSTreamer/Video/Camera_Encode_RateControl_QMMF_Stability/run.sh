#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Stability of camera-sourced rate-control encode: repeated start/stop of one case, every iteration verified, resource trend checked.
# Standalone: ./run.sh [options] (see --help); same verdict as under LAVA.
# PASS/FAIL/SKIP is written to Camera_Encode_RateControl_QMMF_Stability.res. Always exits 0.

SCRIPT_DIR="$(
  cd "$(dirname "$0")" || exit 1
  pwd
)"
TESTNAME="Camera_Encode_RateControl_QMMF_Stability"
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
trap 'test_result_finish FAIL "Camera_Encode_RateControl_QMMF_Stability interrupted"' HUP INT TERM

ITERATIONS="${ITERATIONS:-5}"
CASE="${CASE:-h264:cbr:720p:30:high:4000000:nv12}"
GROWTH_LIMIT_KB="${GROWTH_LIMIT_KB:-51200}"
QRC_DURATION="${DURATION:-10}"

usage() {
  cat <<EOF
Usage: $0 [options]
  --iterations N       start/stop cycles (ITERATIONS, default 5)
  --case S             codec:mode:res:fps:profile:bitrate:format (CASE, default h264:cbr:720p:30:high:4000000:nv12)
  --duration N         stream seconds per iteration (DURATION, default 10)
  --growth-limit-kb N  steady kernel/slab growth over the run that fails (GROWTH_LIMIT_KB, default 51200)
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
    --iterations)
      if [ $# -lt 2 ] || ! qrc_is_uint "$2"; then
        test_result_finish FAIL "option --iterations needs a number"
      fi
      ITERATIONS="$2"
      shift 2
      ;;
    --case)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        test_result_finish FAIL "option --case needs a value"
      fi
      CASE="$2"
      shift 2
      ;;
    --growth-limit-kb)
      if [ $# -lt 2 ] || ! qrc_is_uint "$2"; then
        test_result_finish FAIL "option --growth-limit-kb needs a number"
      fi
      GROWTH_LIMIT_KB="$2"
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

log_info "=== Camera_Encode_RateControl_QMMF_Stability ==="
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

if [ "$ITERATIONS" -lt 1 ]; then
  test_result_finish FAIL "ITERATIONS must be >= 1"
fi
SERIES="$RESULTS_DIR/resource-series.txt"
: >"$SERIES"
qrc_parse_case "$CASE" || test_result_finish FAIL "$QRC_REASON"
qrc_fit_current "case" || test_result_finish SKIP "$QRC_REASON"
QRC_RUN_AS_TXT="runs as ${C_W}x${C_H}@${C_FPS} ${C_BITRATE}bps${QRC_FIT_NOTE:+; $QRC_FIT_NOTE}"
log_info "Case: $CASE ($QRC_RUN_AS_TXT), iterations: $ITERATIONS, growth limit: ${GROWTH_LIMIT_KB} kB"
printf 'iteration,verdict,camera_fps,bitrate_bps,deviation_pct,max_step_ms,camera_frames,encoded_frames\n' >"$RESULTS_DIR/iterations.csv"

qrc_i=0
qrc_done=0
while [ "$qrc_i" -lt "$ITERATIONS" ]; do
  qrc_i=$((qrc_i + 1))
  qrc_lab="iter$qrc_i"
  log_info "=== iteration $qrc_i of $ITERATIONS ==="
  QRC_REASON=""
  qrc_rc=0
  qrc_case_run "$QRC_CAMERA" "$CASE" "$((QRC_DURATION + QRC_STARTUP_SECS))" "$RESULTS_DIR/$qrc_lab" "$qrc_lab" || qrc_rc=$?
  qrc_snap=$(system_resource_snapshot)
  printf '%s %s\n' "$qrc_i" "$qrc_snap" >>"$SERIES"
  log_info "$qrc_lab: resources: $qrc_snap"
  qrc_left=$(qrc_leftover_pids "$RESULTS_DIR" | wc -l | tr -d " ")
  awk -v c="$qrc_i" -v v="$qrc_rc" -v f="$QRC_M_FPS_X100" -v b="$QRC_M_BPS" -v d="$QRC_M_DEV_X10" \
    -v g="$QRC_M_MAXGAP_MS" -v fc="$QRC_M_FRAMES_C" -v fe="$QRC_M_FRAMES_E" \
    'BEGIN { printf "%d,rc%d,%.2f,%d,%.1f,%d,%d,%d\n", c, v, f / 100, b, d / 10, g, fc, fe }' >>"$RESULTS_DIR/iterations.csv"
  if [ "${qrc_left:-0}" -ne 0 ]; then
    test_result_record FAIL "iteration $qrc_i: $qrc_left gst-launch process(es) still running after the run"
    break
  fi
  case "$qrc_rc" in
    0)
      qrc_done=$((qrc_done + 1))
      ;;
    1)
      test_result_record FAIL "first failing iteration $qrc_i of $ITERATIONS of $CASE ($QRC_RUN_AS_TXT, $qrc_done passed before): ${QRC_REASON:-see log above}"
      break
      ;;
    *)
      if [ "$qrc_i" -eq 1 ]; then
        test_result_finish SKIP "$QRC_REASON"
      fi
      test_result_record FAIL "iteration $qrc_i: camera or encoder stopped being usable after $qrc_done good iterations: $QRC_REASON"
      break
      ;;
  esac
done

log_info "=== Per-iteration results ==="
log_file_with_label "iterations" "$RESULTS_DIR/iterations.csv" 100
log_info "Resource series (iteration:value) kernel_kb: $(system_resource_series_field "$SERIES" kernel_kb)"
log_info "Resource series (iteration:value) sunreclaim_kb: $(system_resource_series_field "$SERIES" sunreclaim_kb)"
log_info "Resource series (iteration:value) mem_available_kb: $(system_resource_series_field "$SERIES" mem_available_kb)"
if [ "$qrc_done" -ge 3 ]; then
  for qrc_ctr in kernel_kb sunreclaim_kb; do
    qrc_tg_rc=0
    qrc_tg=$(system_resource_trend_growth "$qrc_ctr" "$SERIES" "$GROWTH_LIMIT_KB" iteration) || qrc_tg_rc=$?
    log_info "$qrc_ctr trend: $qrc_tg"
    case "$qrc_tg_rc" in
      0) test_result_record PASS "$qrc_ctr: no steady growth above ${GROWTH_LIMIT_KB} kB" ;;
      1) test_result_record FAIL "$qrc_ctr grows steadily over $qrc_done iterations: $qrc_tg" ;;
      *) log_warn "$qrc_ctr trend unverified (rc=$qrc_tg_rc)" ;;
    esac
  done
else
  log_warn "Fewer than 3 good iterations ($qrc_done): resource trend not judged"
fi
if [ "$qrc_done" -eq "$ITERATIONS" ]; then
  test_result_record PASS "$qrc_done of $ITERATIONS iterations of $CASE ($QRC_RUN_AS_TXT) passed"
fi
test_result_finish
