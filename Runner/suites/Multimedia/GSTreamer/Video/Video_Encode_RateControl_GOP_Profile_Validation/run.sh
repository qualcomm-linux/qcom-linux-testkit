#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Functional: profile, level and GOP size honoured by the V4L2 encoders at a fixed bitrate.
# Standalone: ./run.sh [options]; verdict in Video_Encode_RateControl_GOP_Profile_Validation.res, exit 0 always.

SCRIPT_DIR="$(
  cd "$(dirname "$0")" || exit 1
  pwd
)"

TESTNAME="Video_Encode_RateControl_GOP_Profile_Validation"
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
CASES="${VRC_CASES:-h264:vga:30:cbr:2000000:HP:3.1:30,h264:vga:30:cbr:2000000:MP:3.1:15,h264:vga:30:cbr:1000000:LP:3.1:60,h265:vga:30:cbr:2000000:MP:3.1:30}"
DURATION="${VRC_DURATION:-10}"
CBR_TOL="${VRC_CBR_TOL_PCT:-10}"
VBR_TOL="${VRC_VBR_TOL_PCT:-20}"
MBR_TOL="${VRC_MBR_TOL_PCT:-0}"
VERIFY="${VIDEO_VERIFY:-off}"
BG_PIDS=""

usage() {
  cat <<EOF
Usage: $0 [options]
  --cases LIST     comma separated case specs with profile, level and gop
  --duration SECS     seconds of video per case (default $DURATION)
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
    --cases) [ $# -ge 2 ] || bad_option "--cases needs a value"; CASES="$2"; shift 2 ;;
    --duration) [ $# -ge 2 ] || bad_option "--duration needs a value"; DURATION="$2"; shift 2 ;;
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
log_info "$TESTNAME: cases=$CASES duration=${DURATION}s verify=$VERIFY tol cbr=$CBR_TOL vbr=$VBR_TOL mbr=$MBR_TOL"
log_info "kernel: $(uname -r) host: $(uname -n)"

vrc_run_matrix "$CASES" "$DURATION" "$OUTDIR"
log_info "summary: passed=$TEST_RESULT_PASS_COUNT failed=$TEST_RESULT_FAIL_COUNT skipped=$TEST_RESULT_SKIP_COUNT"
test_result_finish
