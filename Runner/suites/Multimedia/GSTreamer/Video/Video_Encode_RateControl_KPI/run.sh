#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# KPI: realtime encode rate of the V4L2 encoders at a rate-controlled bitrate.
# Standalone: ./run.sh [options]; verdict in Video_Encode_RateControl_KPI.res, exit 0 always.

SCRIPT_DIR="$(
  cd "$(dirname "$0")" || exit 1
  pwd
)"

TESTNAME="Video_Encode_RateControl_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"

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
  echo "$TESTNAME SKIP" >"$RES_FILE" 2>/dev/null || true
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
. "$TOOLS/lib_video_ratecontrol.sh"

OUTDIR="$SCRIPT_DIR/logs/$TESTNAME"
RESULTS_DIR="${PWD}/results"
CASE="${VRC_CASE:-h264:1080p:30:cbr:8000000:HP}"
DURATION="${VRC_DURATION:-10}"
SAMPLES="${VRC_SAMPLES:-5}"
WARMUP="${VRC_WARMUP:-1}"
MIN_FPS="${VRC_MIN_FPS:-}"
MIN_RT_X100="${VRC_MIN_RT_X100:-}"
CBR_TOL="${VRC_CBR_TOL_PCT:-10}"
VBR_TOL="${VRC_VBR_TOL_PCT:-20}"
MBR_TOL="${VRC_MBR_TOL_PCT:-0}"
VERIFY="${VIDEO_VERIFY:-off}"
BG_PIDS=""

usage() {
  cat <<EOF
Usage: $0 [options]
  --case SPEC     the case to measure (default $CASE)
  --duration SECS     seconds of video per sample (default $DURATION)
  --samples N       measured samples (default $SAMPLES)
  --warmup N        discarded warm-up runs (default $WARMUP)
  --min-fps N       optional goal: median frames/s (default none)
  --min-rt-x100 N optional goal: median realtime factor x100 (default none)
  --cbr-tol PCT      CBR average tolerance in percent (default $CBR_TOL)
  --vbr-tol PCT      VBR average may exceed the target by PCT (default $VBR_TOL)
  --mbr-tol PCT      MBR 1 s window may exceed the maximum by PCT (default $MBR_TOL)
  --verify on|off    decode-back PSNR with FFmpeg (default $VERIFY)
  -h, --help         this text
Case spec: codec:res:fps:cbr|vbr|mbr:bitrate[:HP|MP|LP[:level[:gop]]]
EOF
}

# shellcheck disable=SC2317
cleanup() {
  for cl_pid in $BG_PIDS; do
    kill "$cl_pid" 2>/dev/null || true
  done
  pkill -P "$$" -x gst-launch-1.0 >/dev/null 2>&1 || true
  return 0
}
# shellcheck disable=SC2034
TEST_RESULT_CLEANUP=cleanup

# shellcheck disable=SC2317
on_signal() {
  test_result_finalize FAIL "$TESTNAME interrupted by signal"
  exit 0
}
trap on_signal HUP INT TERM

test_result_init "$TESTNAME" "$RES_FILE" || exit 0

bad_option() {
  log_error "$1"
  usage
  test_result_record FAIL "$1"
  test_result_finish
}

while [ $# -gt 0 ]; do
  case "$1" in
    --case) [ $# -ge 2 ] || bad_option "--case needs a value"; CASE="$2"; shift 2 ;;
    --duration) [ $# -ge 2 ] || bad_option "--duration needs a value"; DURATION="$2"; shift 2 ;;
    --samples) [ $# -ge 2 ] || bad_option "--samples needs a value"; SAMPLES="$2"; shift 2 ;;
    --warmup) [ $# -ge 2 ] || bad_option "--warmup needs a value"; WARMUP="$2"; shift 2 ;;
    --min-fps) [ $# -ge 2 ] || bad_option "--min-fps needs a value"; MIN_FPS="$2"; shift 2 ;;
    --min-rt-x100) [ $# -ge 2 ] || bad_option "--min-rt-x100 needs a value"; MIN_RT_X100="$2"; shift 2 ;;
    --cbr-tol) [ $# -ge 2 ] || bad_option "--cbr-tol needs a value"; CBR_TOL="$2"; shift 2 ;;
    --vbr-tol) [ $# -ge 2 ] || bad_option "--vbr-tol needs a value"; VBR_TOL="$2"; shift 2 ;;
    --mbr-tol) [ $# -ge 2 ] || bad_option "--mbr-tol needs a value"; MBR_TOL="$2"; shift 2 ;;
    --verify) [ $# -ge 2 ] || bad_option "--verify needs a value"; VERIFY="$2"; shift 2 ;;
    -h|--help) usage; test_result_finish SKIP "help requested" ;;
    *) bad_option "unknown option: $1" ;;
  esac
done

check_uint() {
  if ! vrc_is_uint "$2"; then
    test_result_record FAIL "$1 must be a non-negative integer (got '$2')"
    test_result_finish
  fi
}
check_uint DURATION "$DURATION"
check_uint SAMPLES "$SAMPLES"
check_uint WARMUP "$WARMUP"
check_uint CBR_TOL "$CBR_TOL"
check_uint VBR_TOL "$VBR_TOL"
check_uint MBR_TOL "$MBR_TOL"
case "$VERIFY" in
  on|off) ;;
  *) test_result_record FAIL "--verify must be on or off (got '$VERIFY')"; test_result_finish ;;
esac
VRC_CBR_TOL_PCT="$CBR_TOL"; VRC_VBR_TOL_PCT="$VBR_TOL"; VRC_MBR_TOL_PCT="$MBR_TOL"
VRC_VERIFY="$VERIFY"
export VRC_CBR_TOL_PCT VRC_VBR_TOL_PCT VRC_MBR_TOL_PCT VRC_VERIFY

rm -rf "$OUTDIR" 2>/dev/null || true
mkdir -p "$OUTDIR" "$RESULTS_DIR" || {
  test_result_record FAIL "cannot create $OUTDIR or $RESULTS_DIR"
  test_result_finish
}
GST_CODEC_DMESG_DIR="$OUTDIR/dmesg"
export GST_CODEC_DMESG_DIR
mkdir -p "$GST_CODEC_DMESG_DIR"

if ! command -v "$GSTBIN" >/dev/null 2>&1; then
  test_result_finish SKIP "$GSTBIN not installed"
fi
log_info "$TESTNAME: case=$CASE duration=${DURATION}s samples=$SAMPLES warmup=$WARMUP verify=$VERIFY tol cbr=$CBR_TOL vbr=$VBR_TOL mbr=$MBR_TOL"
log_info "kernel: $(uname -r) host: $(uname -n)"

if ! vrc_parse_case "$CASE"; then
  test_result_finish FAIL "case '$CASE' malformed"
fi
if [ -n "$MIN_FPS" ]; then check_uint MIN_FPS "$MIN_FPS"; fi
if [ -n "$MIN_RT_X100" ]; then check_uint MIN_RT_X100 "$MIN_RT_X100"; fi
if [ "$SAMPLES" -lt 1 ]; then
  test_result_finish FAIL "--samples must be at least 1"
fi
table="$RESULTS_DIR/$TESTNAME.csv"
echo "sample,wall_ms,encode_fps,realtime_x100,avg_bps,bitrate_error_pct" >"$table"
frames=$((VRC_C_FPS * DURATION))
total=$((WARMUP + SAMPLES))
i=0
: >"$OUTDIR/fps.list"
: >"$OUTDIR/rt.list"
while [ "$i" -lt "$total" ]; do
  i=$((i + 1))
  vrc_run_case "kpi$i" "$VRC_C_CODEC" "$VRC_C_RES" "$VRC_C_FPS" "$VRC_C_MODE" \
    "$VRC_C_RATE" "$VRC_C_PROF" "$VRC_C_LEVEL" "$VRC_C_GOP" "$DURATION" "$OUTDIR/kpi$i"
  rc=$?
  if [ "$rc" -eq 2 ]; then
    test_result_finish SKIP "$VRC_REASON"
  fi
  if [ "$rc" -ne 0 ]; then
    test_result_finish FAIL "sample $i invalid: $VRC_REASON"
  fi
  if [ "$VRC_WALL_MS" -le 0 ]; then
    test_result_finish FAIL "sample $i: wall time $VRC_WALL_MS ms is not measurable"
  fi
  efps=$((frames * 1000 / VRC_WALL_MS))
  rtx=$((DURATION * 100000 / VRC_WALL_MS))
  err=$(awk -v a="$VRC_AVG_BPS" -v t="$VRC_C_RATE" 'BEGIN { printf "%.1f", (a - t) * 100 / t }')
  tag=warmup
  if [ "$i" -gt "$WARMUP" ]; then
    tag=sample
    echo "$efps" >>"$OUTDIR/fps.list"
    echo "$rtx" >>"$OUTDIR/rt.list"
  fi
  echo "$tag$i,$VRC_WALL_MS,$efps,$rtx,$VRC_AVG_BPS,$err" >>"$table"
  log_info "$tag $i: wall=${VRC_WALL_MS}ms encode=${efps}fps realtime_x100=$rtx avg=${VRC_AVG_BPS}bps err=${err}%"
done
stats() {
  sort -n "$1" | awk '{ v[NR] = $1 } END { m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2; printf "%d %d %d", m, v[1], v[NR] }'
}
fps_stats=$(stats "$OUTDIR/fps.list")
rt_stats=$(stats "$OUTDIR/rt.list")
# shellcheck disable=SC2086
set -- $fps_stats; fps_med=$1; fps_min=$2; fps_max=$3
# shellcheck disable=SC2086
set -- $rt_stats; rt_med=$1; rt_min=$2; rt_max=$3
log_info "KPI workload: $CASE, ${DURATION}s of videotestsrc snow (CPU-generated noise; at high resolutions the source may bound encode_fps and realtime_factor_x100, so figures are source-inclusive), $SAMPLES samples after $WARMUP warm-up; wall time includes pipeline start-up and teardown"
log_info "KPI encode_fps median=$fps_med min=$fps_min max=$fps_max (frames/s)"
log_info "KPI realtime_factor_x100 median=$rt_med min=$rt_min max=$rt_max (100 = real time)"
log_info "table: $table"
while IFS= read -r l; do log_info "  $l"; done <"$table"
if [ -n "$MIN_FPS" ] && [ "$fps_med" -lt "$MIN_FPS" ]; then
  test_result_finish FAIL "median encode rate ${fps_med}fps below the goal ${MIN_FPS}fps"
fi
if [ -n "$MIN_RT_X100" ] && [ "$rt_med" -lt "$MIN_RT_X100" ]; then
  test_result_finish FAIL "median realtime factor x100 $rt_med below the goal $MIN_RT_X100"
fi
test_result_finish PASS "$SAMPLES verified samples: median ${fps_med}fps (min $fps_min, max $fps_max), realtime x100 median $rt_med"
