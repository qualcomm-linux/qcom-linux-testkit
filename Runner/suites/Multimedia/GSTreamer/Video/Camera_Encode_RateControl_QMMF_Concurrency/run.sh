#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Concurrent camera-sourced rate-control encodes: two outputs of one camera session, two cameras in two processes, and the two outputs under CPU load.
# Standalone: ./run.sh [options] (see --help); same verdict as under LAVA.
# PASS/FAIL/SKIP is written to Camera_Encode_RateControl_QMMF_Concurrency.res. Always exits 0.

SCRIPT_DIR="$(
  cd "$(dirname "$0")" || exit 1
  pwd
)"
TESTNAME="Camera_Encode_RateControl_QMMF_Concurrency"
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
  cpu_load_stop
  return 0
}
# shellcheck disable=SC2034
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Camera_Encode_RateControl_QMMF_Concurrency interrupted"' HUP INT TERM

SCENARIOS="${SCENARIOS:-dual-output,dual-camera,dual-output-load}"
STREAM0="${STREAM0:-h264:cbr:1080p:30:high:8000000:nv12}"
STREAM1="${STREAM1:-h265:vbr:720p:30:main:3000000:nv12}"
CAMERA2="${CAMERA2:-1}"
LOAD_CPUS="${LOAD_CPUS:-}"

usage() {
  cat <<EOF
Usage: $0 [options]
  --scenarios LIST     dual-output, dual-camera, dual-output-load (SCENARIOS, default all three)
  --stream0 S          codec:mode:res:fps:profile:bitrate:format (STREAM0, default h264:cbr:1080p:30:high:8000000:nv12)
  --stream1 S          second stream, same form (STREAM1, default h265:vbr:720p:30:main:3000000:nv12)
  --camera2 N          second camera index for dual-camera (CAMERA2, default 1)
  --load-cpus N        busy-loop CPUs for dual-output-load (LOAD_CPUS, default half of the online CPUs)
  --duration N         stream seconds per scenario (DURATION, default 20)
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
    --scenarios)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        test_result_finish FAIL "option --scenarios needs a value"
      fi
      SCENARIOS="$2"
      shift 2
      ;;
    --stream0)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        test_result_finish FAIL "option --stream0 needs a value"
      fi
      STREAM0="$2"
      shift 2
      ;;
    --stream1)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        test_result_finish FAIL "option --stream1 needs a value"
      fi
      STREAM1="$2"
      shift 2
      ;;
    --camera2)
      if [ $# -lt 2 ] || ! qrc_is_uint "$2"; then
        test_result_finish FAIL "option --camera2 needs a number"
      fi
      CAMERA2="$2"
      shift 2
      ;;
    --load-cpus)
      if [ $# -lt 2 ] || ! qrc_is_uint "$2"; then
        test_result_finish FAIL "option --load-cpus needs a number"
      fi
      LOAD_CPUS="$2"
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

log_info "=== Camera_Encode_RateControl_QMMF_Concurrency ==="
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

SCENARIOS=$(printf '%s' "$SCENARIOS" | tr ',;' '  ')
qrc_parse_case "$STREAM0" || test_result_finish FAIL "STREAM0: $QRC_REASON"
S0_REQ="${C_W}x${C_H}"
qrc_fit_current "stream0" || test_result_finish SKIP "STREAM0: $QRC_REASON"
# shellcheck disable=SC2153
S0_CODEC=$C_CODEC; S0_MODE=$C_MODE; S0_FPS=$C_FPS; S0_PROF=$C_PROFILE; S0_BR=$C_BITRATE; S0_FMT=$C_FORMAT; S0_W=$C_W; S0_H=$C_H
qrc_parse_case "$STREAM1" || test_result_finish FAIL "STREAM1: $QRC_REASON"
S1_REQ="${C_W}x${C_H}"
qrc_fit_current "stream1" || test_result_finish SKIP "STREAM1: $QRC_REASON"
S1_CODEC=$C_CODEC; S1_MODE=$C_MODE; S1_FPS=$C_FPS; S1_PROF=$C_PROFILE; S1_BR=$C_BITRATE; S1_FMT=$C_FORMAT; S1_W=$C_W; S1_H=$C_H
# Dual output: when fitting gave both outputs of the one camera session the
# same size although different sizes were requested, stream1 of that scenario
# takes the next standard size that fits (only when the range was read).
D1_NOTE=""
D1_REASON=""
if [ "${S1_W}x${S1_H}" = "${S0_W}x${S0_H}" ] && [ "$S0_REQ" != "$S1_REQ" ] && qrc_range_known; then
  qrc_parse_case "$STREAM1" || test_result_finish FAIL "STREAM1: $QRC_REASON"
  if qrc_fit_current "stream1/dual-output" "${S0_W}x${S0_H}"; then
    D1_NOTE="$QRC_FIT_NOTE"
    D1_W=$C_W; D1_H=$C_H; D1_FPS=$C_FPS; D1_BR=$C_BITRATE
  else
    D1_REASON="$QRC_REASON"
  fi
fi
log_info "Streams: 0=$STREAM0 1=$STREAM1 scenarios: $SCENARIOS"
log_info "Streams as run: 0=$S0_CODEC:$S0_MODE:${S0_W}x${S0_H}:$S0_FPS:$S0_PROF:$S0_BR:$S0_FMT 1=$S1_CODEC:$S1_MODE:${S1_W}x${S1_H}:$S1_FPS:$S1_PROF:$S1_BR:$S1_FMT"
[ -z "$D1_NOTE" ] || log_info "Dual output stream1 as run: ${D1_W}x${D1_H}@${D1_FPS} ${D1_BR}bps ($D1_NOTE)"
RUN_SECS=$((QRC_DURATION + QRC_STARTUP_SECS))

# qrc_stream_verdict <label> <failed-stream-count>: record the outcome of the run.
qrc_stream_verdict() {
  if [ "$2" -eq 0 ]; then
    test_result_record PASS "$1: rate control, frame count, profile and camera delivery verified"
  else
    test_result_record FAIL "$1: $QRC_REASON"
  fi
}

# qrc_encoders_ok <label> <dir>: both encoders accept their stream, else SKIP reason in QRC_REASON.
qrc_encoders_ok() {
  qrc_encoder_probe "$S0_CODEC" "$S0_MODE" "$S0_W" "$S0_H" "$S0_FPS" "$S0_PROF" "$S0_BR" "$2/enc0probe" "$1" || {
    QRC_REASON="$S0_CODEC does not accept profile $S0_PROF at ${S0_W}x${S0_H}@${S0_FPS}"
    return 1
  }
  qrc_encoder_probe "$S1_CODEC" "$S1_MODE" "$S1_W" "$S1_H" "$S1_FPS" "$S1_PROF" "$S1_BR" "$2/enc1probe" "$1" || {
    QRC_REASON="$S1_CODEC does not accept profile $S1_PROF at ${S1_W}x${S1_H}@${S1_FPS}"
    return 1
  }
  return 0
}

# qrc_scenario_dual_output <label> <dir>: two outputs (video_0, video_1) of one
# qtiqmmfsrc session, each into its own encoder and file.
qrc_scenario_dual_output() {
  sd_lab="$1"; sd_dir="$2"
  mkdir -p "$sd_dir" || return 1
  if [ -n "$D1_REASON" ]; then
    test_result_record SKIP "$sd_lab: stream1: $D1_REASON"
    return 0
  fi
  sd_save="$S1_W $S1_H $S1_FPS $S1_BR"
  if [ -n "$D1_NOTE" ]; then
    S1_W=$D1_W; S1_H=$D1_H; S1_FPS=$D1_FPS; S1_BR=$D1_BR
  fi
  sd_rc=0
  qrc_scenario_dual_output_run "$sd_lab" "$sd_dir" || sd_rc=$?
  # shellcheck disable=SC2086
  set -- $sd_save
  S1_W=$1; S1_H=$2; S1_FPS=$3; S1_BR=$4
  return "$sd_rc"
}

# qrc_scenario_dual_output_run <label> <dir>: the dual-output run with the
# current S0_* and S1_* streams.
qrc_scenario_dual_output_run() {
  sd_lab="$1"; sd_dir="$2"
  qrc_encoders_ok "$sd_lab" "$sd_dir" || { test_result_record SKIP "$sd_lab: $QRC_REASON"; return 0; }
  rm -f "$sd_dir/out0.mp4" "$sd_dir/out1.mp4"
  sd_b0=$(qrc_branch 0 "$S0_CODEC" "$S0_MODE" "$S0_FMT" "$S0_W" "$S0_H" "$S0_FPS" "$S0_PROF" "$S0_BR" "$sd_dir/out0.mp4") || return 1
  sd_b1=$(qrc_branch 1 "$S1_CODEC" "$S1_MODE" "$S1_FMT" "$S1_W" "$S1_H" "$S1_FPS" "$S1_PROF" "$S1_BR" "$sd_dir/out1.mp4") || return 1
  sd_pipe="qtiqmmfsrc camera=$QRC_CAMERA name=camsrc camsrc.video_0 ! $sd_b0 camsrc.video_1 ! $sd_b1"
  sd_mark=$(kernel_log_mark 2>/dev/null) || sd_mark=""
  log_info "$sd_lab: run ${RUN_SECS}s: $sd_pipe"
  qrc_run "$sd_dir/console.log" "$sd_dir/rc" "$RUN_SECS" "$sd_pipe"
  sd_c0=$(qrc_stream_stats "$sd_dir/console.log" cam0 "$S0_FPS" 0 "$QRC_GAP_FACTOR")
  sd_c1=$(qrc_stream_stats "$sd_dir/console.log" cam1 "$S1_FPS" 0 "$QRC_GAP_FACTOR")
  if [ "${sd_c0%% *}" -eq 0 ] && [ "${sd_c1%% *}" -eq 0 ] &&
     grep -Eiq 'not-negotiated|could not link|not negotiated|no pad' "$sd_dir/console.log"; then
    qrc_pipeline_error "$sd_dir/console.log" | while IFS= read -r sd_l; do log_info "$sd_lab: console: $sd_l"; done
    sd_o0=0; sd_o1=0
    qrc_offer_class "$S0_FMT" "$S0_W" "$S0_H" "$S0_FPS" || sd_o0=$?
    sd_t0=$QRC_OFFER_TEXT
    qrc_offer_class "$S1_FMT" "$S1_W" "$S1_H" "$S1_FPS" || sd_o1=$?
    sd_t1=$QRC_OFFER_TEXT
    if [ "$sd_o0" -eq 0 ] && [ "$sd_o1" -eq 0 ]; then
      test_result_record FAIL "$sd_lab: camera $QRC_CAMERA did not negotiate two simultaneous outputs before any frame although both are advertised (stream0: $sd_t0; stream1: $sd_t1)"
    elif [ "$sd_o0" -eq 2 ] || [ "$sd_o1" -eq 2 ]; then
      test_result_record SKIP "$sd_lab: camera $QRC_CAMERA did not negotiate two simultaneous outputs and the qtiqmmfsrc video range was not read, so whether the camera offers these streams is unknown"
    else
      test_result_record SKIP "$sd_lab: camera $QRC_CAMERA does not offer these outputs (stream0: $sd_t0; stream1: $sd_t1)"
    fi
    return 0
  fi
  sd_r0=0; sd_r1=0
  qrc_evaluate 0 "$sd_dir" "$sd_dir/rc" "$S0_CODEC" "$S0_MODE" "$S0_W" "$S0_H" "$S0_FPS" "$S0_PROF" "$S0_BR" "$sd_dir/out0.mp4" "$sd_lab/stream0" || sd_r0=1
  sd_m0=$QRC_REASON
  qrc_evaluate 1 "$sd_dir" "$sd_dir/rc" "$S1_CODEC" "$S1_MODE" "$S1_W" "$S1_H" "$S1_FPS" "$S1_PROF" "$S1_BR" "$sd_dir/out1.mp4" "$sd_lab/stream1" || sd_r1=1
  sd_m1=$QRC_REASON
  if cmp -s "$sd_dir/out0.mp4" "$sd_dir/out1.mp4"; then
    sd_r1=1
    sd_m1="${sd_m1:+$sd_m1; }both outputs are byte-identical"
  fi
  qrc_scenario_kernel "$sd_lab" "$sd_dir" "$sd_mark" || { sd_r1=1; sd_m1="${sd_m1:+$sd_m1; }kernel fault blocks during the run"; }
  QRC_REASON="stream0: ${sd_m0:-ok}; stream1: ${sd_m1:-ok}"
  qrc_stream_verdict "$sd_lab" "$((sd_r0 + sd_r1))"
  [ "$QRC_KEEP_OUTPUT" = 1 ] || rm -f "$sd_dir/out0.mp4" "$sd_dir/out1.mp4"
  return 0
}

# qrc_scenario_kernel <label> <dir> <mark>: returns 1 when fault blocks were attributed.
qrc_scenario_kernel() {
  sk_rc=0
  qrc_kernel_check "$3" "$2/kernel" "$1" || sk_rc=$?
  [ "$sk_rc" -ne 1 ]
}

# qrc_scenario_dual_camera <label> <dir>: two gst-launch processes, camera N and CAMERA2.
qrc_scenario_dual_camera() {
  sc_lab="$1"; sc_dir="$2"
  mkdir -p "$sc_dir/a" "$sc_dir/b" || return 1
  if [ "$CAMERA2" = "$QRC_CAMERA" ]; then
    test_result_record SKIP "$sc_lab: CAMERA2 equals the first camera ($QRC_CAMERA)"
    return 0
  fi
  if ! qrc_camera_probe "$CAMERA2" nv12 "$QRC_BASE_W" "$QRC_BASE_H" "$QRC_BASE_FPS" "$sc_dir/probe2" "$sc_lab"; then
    sc_ev=0
    qrc_sensor_evidence "$sc_dir/sensor2" "$sc_lab" || sc_ev=$?
    sc_what="second camera $CAMERA2 gives no frames at NV12 ${QRC_BASE_W}x${QRC_BASE_H}@${QRC_BASE_FPS}"
    if [ "$sc_ev" -eq 0 ] && [ "$QRC_SENSOR_OK" -eq 1 ] && [ "$QRC_SENSOR_ABSENT" -eq 1 ]; then
      test_result_record SKIP "$sc_lab: hardware absent: exactly one camera sensor answered at probe on this boot ($QRC_SENSOR_EVIDENCE) and every other probed sensor NACKed on its CCI master within its own probe, so there is no second camera $CAMERA2"
    elif [ "$sc_ev" -eq 0 ] && [ "$QRC_SENSOR_OK" -eq 1 ]; then
      test_result_record FAIL "$sc_lab: $sc_what; one camera sensor answered at probe ($QRC_SENSOR_EVIDENCE) but another probed sensor answered with a wrong id, has no NACK within its own probe or a camera regulator/power failure was logged, see the sensor lines above"
    elif [ "$sc_ev" -eq 0 ]; then
      test_result_record FAIL "$sc_lab: $sc_what although $QRC_SENSOR_OK camera sensors answered at probe ($QRC_SENSOR_EVIDENCE), see the probe errors above"
    else
      test_result_record FAIL "$sc_lab: $sc_what, and the sensor probe evidence of this boot is missing or contradicts the working camera $QRC_CAMERA ($QRC_SENSOR_EVIDENCE), so a missing second camera is not shown; see the probe errors above"
    fi
    return 0
  fi
  qrc_encoders_ok "$sc_lab" "$sc_dir" || { test_result_record SKIP "$sc_lab: $QRC_REASON"; return 0; }
  rm -f "$sc_dir/a/out0.mp4" "$sc_dir/b/out0.mp4"
  sc_pa=$(qrc_pipeline_single "$QRC_CAMERA" "$S0_CODEC" "$S0_MODE" "$S0_FMT" "$S0_W" "$S0_H" "$S0_FPS" "$S0_PROF" "$S0_BR" "$sc_dir/a/out0.mp4") || return 1
  sc_pb=$(qrc_pipeline_single "$CAMERA2" "$S1_CODEC" "$S1_MODE" "$S1_FMT" "$S1_W" "$S1_H" "$S1_FPS" "$S1_PROF" "$S1_BR" "$sc_dir/b/out0.mp4") || return 1
  sc_mark=$(kernel_log_mark 2>/dev/null) || sc_mark=""
  log_info "$sc_lab: process A (camera $QRC_CAMERA): $sc_pa"
  log_info "$sc_lab: process B (camera $CAMERA2): $sc_pb"
  qrc_run "$sc_dir/a/console.log" "$sc_dir/a/rc" "$RUN_SECS" "$sc_pa" &
  sc_pid_a=$!
  qrc_run "$sc_dir/b/console.log" "$sc_dir/b/rc" "$RUN_SECS" "$sc_pb" &
  sc_pid_b=$!
  log_info "$sc_lab: started pids $sc_pid_a $sc_pid_b"
  wait "$sc_pid_a"
  wait "$sc_pid_b"
  sc_ra=0; sc_rb=0
  qrc_evaluate 0 "$sc_dir/a" "$sc_dir/a/rc" "$S0_CODEC" "$S0_MODE" "$S0_W" "$S0_H" "$S0_FPS" "$S0_PROF" "$S0_BR" "$sc_dir/a/out0.mp4" "$sc_lab/cameraA" || sc_ra=1
  sc_ma=$QRC_REASON
  qrc_evaluate 0 "$sc_dir/b" "$sc_dir/b/rc" "$S1_CODEC" "$S1_MODE" "$S1_W" "$S1_H" "$S1_FPS" "$S1_PROF" "$S1_BR" "$sc_dir/b/out0.mp4" "$sc_lab/cameraB" || sc_rb=1
  sc_mb=$QRC_REASON
  qrc_scenario_kernel "$sc_lab" "$sc_dir" "$sc_mark" || { sc_rb=1; sc_mb="${sc_mb:+$sc_mb; }kernel fault blocks during the run"; }
  QRC_REASON="cameraA: ${sc_ma:-ok}; cameraB: ${sc_mb:-ok}"
  qrc_stream_verdict "$sc_lab" "$((sc_ra + sc_rb))"
  [ "$QRC_KEEP_OUTPUT" = 1 ] || rm -f "$sc_dir/a/out0.mp4" "$sc_dir/b/out0.mp4"
  return 0
}

for qrc_s in $SCENARIOS; do
  log_info "=== scenario $qrc_s ==="
  case "$qrc_s" in
    dual-output)
      qrc_scenario_dual_output "$qrc_s" "$RESULTS_DIR/$qrc_s" || test_result_record FAIL "$qrc_s: could not set up the scenario"
      ;;
    dual-camera)
      qrc_scenario_dual_camera "$qrc_s" "$RESULTS_DIR/$qrc_s" || test_result_record FAIL "$qrc_s: could not set up the scenario"
      ;;
    dual-output-load)
      qrc_ncpu=$(nproc 2>/dev/null || echo 2)
      qrc_nload=${LOAD_CPUS:-$((qrc_ncpu / 2))}
      [ "$qrc_nload" -ge 1 ] || qrc_nload=1
      qrc_cpus=""
      qrc_k=0
      while [ "$qrc_k" -lt "$qrc_nload" ] && [ "$qrc_k" -lt "$qrc_ncpu" ]; do
        qrc_cpus="$qrc_cpus $qrc_k"
        qrc_k=$((qrc_k + 1))
      done
      log_info "$qrc_s: busy loops on CPUs:$qrc_cpus (of $qrc_ncpu online)"
      # shellcheck disable=SC2086
      if ! cpu_load_start $qrc_cpus; then
        cpu_load_stop
        test_result_record FAIL "$qrc_s: could not start the CPU load"
        continue
      fi
      qrc_scenario_dual_output "$qrc_s" "$RESULTS_DIR/$qrc_s" || test_result_record FAIL "$qrc_s: could not set up the scenario"
      cpu_load_stop
      ;;
    *)
      test_result_record FAIL "unknown scenario '$qrc_s' (dual-output, dual-camera, dual-output-load)"
      ;;
  esac
done
test_result_finish
