#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Stability: repeated rate-controlled encodes with per-iteration function and resource checks.
# Standalone: ./run.sh [options]; verdict in Video_Encode_RateControl_Stability.res, exit 0 always.

SCRIPT_DIR="$(
  cd "$(dirname "$0")" || exit 1
  pwd
)"

TESTNAME="Video_Encode_RateControl_Stability"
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
CASE="${VRC_CASE:-h264:vga:30:cbr:2000000:HP}"
DURATION="${VRC_DURATION:-10}"
ITERATIONS="${VRC_ITERATIONS:-10}"
MAX_SECONDS="${VRC_MAX_SECONDS:-600}"
MAX_MEM_DROP_KB="${VRC_MAX_MEM_DROP_KB:-131072}"
CBR_TOL="${VRC_CBR_TOL_PCT:-10}"
VBR_TOL="${VRC_VBR_TOL_PCT:-20}"
MBR_TOL="${VRC_MBR_TOL_PCT:-0}"
VERIFY="${VIDEO_VERIFY:-off}"
BG_PIDS=""

usage() {
  cat <<EOF
Usage: $0 [options]
  --case SPEC     the case to repeat (default $CASE)
  --duration SECS     seconds of video per iteration (default $DURATION)
  --iterations N    iterations (default $ITERATIONS)
  --max-seconds S  stop starting iterations after S seconds (default $MAX_SECONDS)
  --max-mem-drop-kb K  MemAvailable may fall by K kB below the first iteration (default $MAX_MEM_DROP_KB)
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
    --iterations) [ $# -ge 2 ] || bad_option "--iterations needs a value"; ITERATIONS="$2"; shift 2 ;;
    --max-seconds) [ $# -ge 2 ] || bad_option "--max-seconds needs a value"; MAX_SECONDS="$2"; shift 2 ;;
    --max-mem-drop-kb) [ $# -ge 2 ] || bad_option "--max-mem-drop-kb needs a value"; MAX_MEM_DROP_KB="$2"; shift 2 ;;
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
check_uint ITERATIONS "$ITERATIONS"
check_uint MAX_SECONDS "$MAX_SECONDS"
check_uint MAX_MEM_DROP_KB "$MAX_MEM_DROP_KB"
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
log_info "$TESTNAME: case=$CASE duration=${DURATION}s iterations=$ITERATIONS verify=$VERIFY tol cbr=$CBR_TOL vbr=$VBR_TOL mbr=$MBR_TOL"
log_info "kernel: $(uname -r) host: $(uname -n)"

if ! vrc_parse_case "$CASE"; then
  test_result_finish FAIL "case '$CASE' malformed"
fi
if [ "$ITERATIONS" -lt 1 ]; then
  test_result_finish FAIL "--iterations must be at least 1"
fi
fd_count() {
  fdc=0
  for fdf in "/proc/$$"/fd/*; do
    [ -e "$fdf" ] && fdc=$((fdc + 1))
  done
  echo "$fdc"
}
mem_avail() { awk '/^MemAvailable:/ { print $2 }' /proc/meminfo; }
start_s=$(awk '{ printf "%d", $1 }' /proc/uptime)
fd0=$(fd_count)
g0=$(pgrep -x gst-launch-1.0 2>/dev/null | wc -l)
mem_base=""
done_iter=0
i=0
log_info "iter  verdict  frames  avg_bps  fds  gst_procs  MemAvailable_kB"
while [ "$i" -lt "$ITERATIONS" ]; do
  now_s=$(awk '{ printf "%d", $1 }' /proc/uptime)
  if [ $((now_s - start_s)) -ge "$MAX_SECONDS" ]; then
    log_warn "time budget ${MAX_SECONDS}s reached after $done_iter iterations; not starting more"
    break
  fi
  i=$((i + 1))
  vrc_run_case "iter$i" "$VRC_C_CODEC" "$VRC_C_RES" "$VRC_C_FPS" "$VRC_C_MODE" \
    "$VRC_C_RATE" "$VRC_C_PROF" "$VRC_C_LEVEL" "$VRC_C_GOP" "$DURATION" "$OUTDIR/iter$i"
  rc=$?
  done_iter=$i
  gprocs=$(pgrep -x gst-launch-1.0 2>/dev/null | wc -l)
  log_info "$i  rc=$rc  $VRC_FRAMES  $VRC_AVG_BPS  $(fd_count)  $gprocs  $(mem_avail)"
  if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq 2 ]; then
      test_result_record SKIP "iteration $i: $VRC_REASON"
    else
      test_result_record FAIL "first failing iteration $i of $ITERATIONS: $VRC_REASON"
    fi
    break
  fi
  if [ "$gprocs" -gt "$g0" ]; then
    test_result_record FAIL "iteration $i: $gprocs gst-launch-1.0 process(es) running after the encode, $g0 before the run"
    break
  fi
  mem_now=$(mem_avail)
  if [ -z "$mem_base" ]; then
    mem_base="$mem_now"
  elif [ $((mem_base - mem_now)) -gt "$MAX_MEM_DROP_KB" ]; then
    test_result_record FAIL "iteration $i: MemAvailable fell from $mem_base kB (iteration 1) to $mem_now kB, more than $MAX_MEM_DROP_KB kB"
    break
  fi
  fdn=$(fd_count)
  if [ "$fdn" -gt $((fd0 + 4)) ]; then
    test_result_record FAIL "iteration $i: open file descriptors grew from $fd0 to $fdn"
    break
  fi
done
if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ] && [ "$TEST_RESULT_SKIP_COUNT" -eq 0 ]; then
  if [ "$done_iter" -lt "$ITERATIONS" ]; then
    test_result_record FAIL "only $done_iter of $ITERATIONS iterations completed inside the ${MAX_SECONDS}s budget; the run is truncated"
  else
    test_result_record PASS "$done_iter of $ITERATIONS iterations: frame count, bitrate, no extra processes, MemAvailable within ${MAX_MEM_DROP_KB} kB of iteration 1, fds $fd0 -> $(fd_count)"
  fi
fi
test_result_finish
