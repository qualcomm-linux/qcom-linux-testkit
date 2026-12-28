#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Camera-sourced rate-control encode: qtiqmmfsrc into v4l2h264enc/v4l2h265enc with CBR, VBR and MBR settings; checks bitrate, frame count, profile and camera frame delivery.
# Standalone: ./run.sh [options] (see --help); same verdict as under LAVA.
# PASS/FAIL/SKIP is written to Camera_Encode_RateControl_QMMF.res. Always exits 0.

SCRIPT_DIR="$(
  cd "$(dirname "$0")" || exit 1
  pwd
)"
TESTNAME="Camera_Encode_RateControl_QMMF"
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
trap 'test_result_finish FAIL "Camera_Encode_RateControl_QMMF interrupted"' HUP INT TERM

CASES="${CASES:-}"

usage() {
  cat <<EOF
Usage: $0 [options]
  --cases LIST         whitespace/comma separated cases codec:mode:res:fps:profile:bitrate:format
                       (CASES; default: five cases covering cbr, vbr, mbr, nv12 and ubwc)
  --duration N         stream seconds per case (DURATION, default 20; the spec uses 60)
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
    --cases)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        test_result_finish FAIL "option --cases needs a value"
      fi
      CASES="$2"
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

log_info "=== Camera_Encode_RateControl_QMMF ==="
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

[ -n "$CASES" ] || CASES="$QRC_DEFAULT_CASES"
CASES=$(printf '%s' "$CASES" | tr ',;' '  ')
SUMMARY="$RESULTS_DIR/summary.csv"
printf 'case,run_as,verdict,camera_fps,bitrate_bps,deviation_pct,max_step_ms,camera_frames,encoded_frames\n' >"$SUMMARY"

qrc_n=0
for qrc_c in $CASES; do
  qrc_n=$((qrc_n + 1))
  qrc_lab="case$qrc_n"
  log_info "=== $qrc_lab: $qrc_c ==="
  qrc_rc=0
  QRC_REASON=""
  QRC_M_FPS_X100=0; QRC_M_BPS=0; QRC_M_DEV_X10=0; QRC_M_MAXGAP_MS=0; QRC_M_FRAMES_C=0; QRC_M_FRAMES_E=0
  QRC_FIT_NOTE=""; C_W=""; C_H=""; C_FPS=""; C_BITRATE=""
  qrc_case_run "$QRC_CAMERA" "$qrc_c" "$((QRC_DURATION + QRC_STARTUP_SECS))" "$RESULTS_DIR/$qrc_lab" "$qrc_lab" || qrc_rc=$?
  case "$qrc_rc" in
    0) qrc_v=PASS ;;
    1) qrc_v=FAIL ;;
    *) qrc_v=SKIP ;;
  esac
  qrc_as="as-requested"
  [ -n "$QRC_FIT_NOTE" ] && qrc_as="${C_W}x${C_H}@${C_FPS}/${C_BITRATE}bps"
  qrc_fit_txt="${QRC_FIT_NOTE:+ [$QRC_FIT_NOTE]}"
  awk -v c="$qrc_c" -v a="$qrc_as" -v v="$qrc_v" -v f="$QRC_M_FPS_X100" -v b="$QRC_M_BPS" -v d="$QRC_M_DEV_X10" \
    -v g="$QRC_M_MAXGAP_MS" -v fc="$QRC_M_FRAMES_C" -v fe="$QRC_M_FRAMES_E" \
    'BEGIN { printf "%s,%s,%s,%.2f,%d,%.1f,%d,%d,%d\n", c, a, v, f / 100, b, d / 10, g, fc, fe }' >>"$SUMMARY"
  case "$qrc_rc" in
    0) test_result_record PASS "$qrc_lab $qrc_c$qrc_fit_txt: rate control, frame count, profile and camera delivery verified" ;;
    1) test_result_record FAIL "$qrc_lab $qrc_c$qrc_fit_txt: ${QRC_REASON:-see log above}" ;;
    *) test_result_record SKIP "$qrc_lab $qrc_c$qrc_fit_txt: $QRC_REASON" ;;
  esac
done

log_info "=== Summary (units: fps, bit/s, percent, ms) ==="
log_file_with_label "summary" "$SUMMARY" 100
if [ "$qrc_n" -eq 0 ]; then
  test_result_finish SKIP "no case selected"
fi
test_result_finish
