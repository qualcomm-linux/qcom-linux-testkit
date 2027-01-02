#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Concurrency: overlapping 1080p CBR and 720p VBR encodes with CPU background load.
# Standalone: ./run.sh [options]; verdict in Video_Encode_RateControl_Concurrency.res, exit 0 always.

SCRIPT_DIR="$(
  cd "$(dirname "$0")" || exit 1
  pwd
)"

TESTNAME="Video_Encode_RateControl_Concurrency"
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
CASES="${VRC_CASES:-h264:1080p:30:cbr:8000000:HP,h264:720p:30:vbr:4000000:MP}"
DURATION="${VRC_DURATION:-10}"
LOAD_WORKERS="${VRC_LOAD_WORKERS:-2}"
CBR_TOL="${VRC_CBR_TOL_PCT:-10}"
VBR_TOL="${VRC_VBR_TOL_PCT:-20}"
MBR_TOL="${VRC_MBR_TOL_PCT:-0}"
VERIFY="${VIDEO_VERIFY:-off}"
BG_PIDS=""
DEADLINE=""

usage() {
  cat <<EOF
Usage: $0 [options]
  --cases LIST     one spec per overlapping stream (at least 2)
  --duration SECS     seconds of video per stream (default $DURATION)
  --load-workers N  busy-loop CPU workers running alongside (default $LOAD_WORKERS)
  --cbr-tol PCT      CBR average tolerance in percent (default $CBR_TOL)
  --vbr-tol PCT      VBR average may exceed the target by PCT (default $VBR_TOL)
  --mbr-tol PCT      MBR 1 s window may exceed the maximum by PCT (default $MBR_TOL)
  --verify on|off    decode-back PSNR with FFmpeg (default $VERIFY)
  --deadline SECS    longest wait for all streams, then the hung ones are killed
                     and FAILed (default 3 x duration + 240)
  -h, --help         this text
Case spec: codec:res:fps:cbr|vbr|mbr:bitrate[:HP|MP|LP[:level[:gop]]]
EOF
}

# shellcheck disable=SC2317
cleanup() {
  for cl_pid in $BG_PIDS; do
    # gst-launch is a child (or grandchild, under timeout) of the stream subshell
    for cl_child in $(pgrep -P "$cl_pid" 2>/dev/null); do
      for cl_gc in $(pgrep -P "$cl_child" 2>/dev/null); do
        kill "$cl_gc" 2>/dev/null || true
      done
      kill "$cl_child" 2>/dev/null || true
    done
    kill "$cl_pid" 2>/dev/null || true
  done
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
    --load-workers) [ $# -ge 2 ] || bad_option "--load-workers needs a value"; LOAD_WORKERS="$2"; shift 2 ;;
    --cbr-tol) [ $# -ge 2 ] || bad_option "--cbr-tol needs a value"; CBR_TOL="$2"; shift 2 ;;
    --vbr-tol) [ $# -ge 2 ] || bad_option "--vbr-tol needs a value"; VBR_TOL="$2"; shift 2 ;;
    --mbr-tol) [ $# -ge 2 ] || bad_option "--mbr-tol needs a value"; MBR_TOL="$2"; shift 2 ;;
    --deadline) [ $# -ge 2 ] || bad_option "--deadline needs a value"; DEADLINE="$2"; shift 2 ;;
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
check_uint LOAD_WORKERS "$LOAD_WORKERS"
check_uint CBR_TOL "$CBR_TOL"
check_uint VBR_TOL "$VBR_TOL"
check_uint MBR_TOL "$MBR_TOL"
if [ -z "$DEADLINE" ]; then
  # VRC_TIMEOUT (3 x duration + 60 s) bounds gst-launch; add 180 s for ffprobe and PSNR decode-back.
  DEADLINE=$((DURATION * 3 + 240))
fi
check_uint DEADLINE "$DEADLINE"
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
log_info "$TESTNAME: streams=$CASES duration=${DURATION}s load_workers=$LOAD_WORKERS verify=$VERIFY tol cbr=$CBR_TOL vbr=$VBR_TOL mbr=$MBR_TOL"
log_info "kernel: $(uname -r) host: $(uname -n)"

cpu_burn_pids=""
i=0
while [ "$i" -lt "$LOAD_WORKERS" ]; do
  if command -v nice >/dev/null 2>&1; then
    nice -n 19 sh -c 'while :; do :; done' &
  else
    ( while :; do :; done ) &
  fi
  cpu_burn_pids="$cpu_burn_pids $!"
  i=$((i + 1))
done
BG_PIDS="$cpu_burn_pids"
log_info "background load: $LOAD_WORKERS busy-loop workers ($cpu_burn_pids )"

T_START=$(get_monotonic_seconds)
n=0
streams=""
for spec in $(printf '%s' "$CASES" | tr ',' ' '); do
  n=$((n + 1))
  if ! vrc_parse_case "$spec"; then
    test_result_record FAIL "stream $n spec '$spec' malformed"
    continue
  fi
  sdir="$OUTDIR/stream$n"
  mkdir -p "$sdir"
  (
    vrc_run_case "stream$n" "$VRC_C_CODEC" "$VRC_C_RES" "$VRC_C_FPS" "$VRC_C_MODE" \
      "$VRC_C_RATE" "$VRC_C_PROF" "$VRC_C_LEVEL" "$VRC_C_GOP" "$DURATION" "$sdir" >"$sdir/console.log" 2>&1
    rc=$?
    printf '%s\n%s\n' "$rc" "$VRC_REASON" >"$sdir/verdict"
  ) &
  BG_PIDS="$BG_PIDS $!"
  streams="$streams $n:$!"
done
log_info "started $n overlapping encode streams: $streams"

for entry in $streams; do
  sn=${entry%%:*}
  spid=${entry#*:}
  # Bounded wait: a stream stuck in the encoder must not hold the LAVA
  # definition until its timeout; it is killed and reported as FAIL. The
  # deadline is measured on the monotonic clock, a clock step cannot trip it.
  hung=0
  while kill -0 "$spid" 2>/dev/null; do
    if [ "$(( $(get_monotonic_seconds) - T_START ))" -ge "$DEADLINE" ]; then
      hung=1
      break
    fi
    sleep 1
  done
  sdir="$OUTDIR/stream$sn"
  if [ "$hung" -eq 1 ]; then
    log_error "stream$sn (pid $spid) still running after $(( $(get_monotonic_seconds) - T_START ))s (deadline ${DEADLINE}s): killing it"
    for hg_child in $(pgrep -P "$spid" 2>/dev/null); do
      for hg_gc in $(pgrep -P "$hg_child" 2>/dev/null); do
        kill "$hg_gc" 2>/dev/null || true
      done
      kill "$hg_child" 2>/dev/null || true
    done
    kill "$spid" 2>/dev/null || true
    head -n 40 "$sdir/console.log" 2>/dev/null | while IFS= read -r l; do log_info "  $l"; done
    test_result_record FAIL "stream$sn did not finish within the ${DEADLINE}s deadline, elapsed $(( $(get_monotonic_seconds) - T_START ))s (encoder or pipeline hung)"
    continue
  fi
  wait "$spid" 2>/dev/null || true
  log_info "---- stream$sn console ----"
  head -n 80 "$sdir/console.log" | while IFS= read -r l; do log_info "  $l"; done
  if [ ! -s "$sdir/verdict" ]; then
    test_result_record FAIL "stream$sn produced no verdict (subshell died)"
    continue
  fi
  src=$(sed -n 1p "$sdir/verdict")
  sreason=$(sed -n 2p "$sdir/verdict")
  case "$src" in
    0) test_result_record PASS "stream$sn: $sreason" ;;
    2) test_result_record SKIP "stream$sn: $sreason" ;;
    *) test_result_record FAIL "stream$sn: $sreason" ;;
  esac
done
BG_PIDS=""
for p in $cpu_burn_pids; do kill "$p" 2>/dev/null || true; done

if [ "$n" -lt 2 ]; then
  test_result_record FAIL "concurrency needs at least 2 streams (got $n)"
fi
log_info "summary: streams=$n passed=$TEST_RESULT_PASS_COUNT failed=$TEST_RESULT_FAIL_COUNT skipped=$TEST_RESULT_SKIP_COUNT"
test_result_finish
