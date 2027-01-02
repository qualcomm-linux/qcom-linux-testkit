#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# IMSDK_VOverlay_Concurrency: runs several qtivoverlay pipelines at the same
# time in separate processes, each drawing a different privacy mask (a
# rectangle, a circle, a polygon, an inverse polygon) on a background played
# at 30 fps. Every instance must overlap the others, finish, keep every
# frame and hold its own mask, not another instance's, in the first, middle
# and last frame, and the kernel log must stay free of GPU and dma-buf
# faults.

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
  exit 1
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
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_display.sh"

TESTNAME="IMSDK_VOverlay_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
INSTANCES=4
WIDTH=640
HEIGHT=480
FRAMES=150
TOLERANCE=24
TIMEOUT=120
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --instances N         Concurrent pipelines, 2 to 16 (default $INSTANCES). Instance i draws mask
                        (i-1) mod 4: rectangle, circle, polygon, inverse polygon
  --width N --height N  Frame size, multiples of 8 (default ${WIDTH}x${HEIGHT})
  --frames N            Frames per pipeline at 30 fps, at least 30 (default $FRAMES)
  --tolerance N         Largest channel difference of a checked pixel (default $TOLERANCE)
  --timeout SEC         Bound for each pipeline (default $TIMEOUT)
  --require 0|1         1 = FAIL instead of SKIP when qtivoverlay is not installed
  --install 0|1         0 = never install IMSDK packages on Debian/Ubuntu (default 1)
  --out-dir DIR         Evidence directory without spaces (default ./logs_$TESTNAME)
USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
pids=""
# stop_instances: cleanup callback, stops the background pipelines and their
# gst-launch-1.0 children when the test is interrupted.
stop_instances() {
  [ -n "$pids" ] || return 0
  # shellcheck disable=SC2086 # pids is a list of process ids.
  stop_saved=$(process_descendants $pids 2>/dev/null)
  # shellcheck disable=SC2086 # pids is a list of process ids.
  kill $pids 2>/dev/null
  process_kill_saved TERM "$stop_saved"
  return 0
}
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=stop_instances
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --instances|--width|--height|--frames|--tolerance|--timeout|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --instances) INSTANCES="$2" ;;
        --width) WIDTH="$2" ;;
        --height) HEIGHT="$2" ;;
        --frames) FRAMES="$2" ;;
        --tolerance) TOLERANCE="$2" ;;
        --timeout) TIMEOUT="$2" ;;
        --require) REQUIRE="$2" ;;
        --install) INSTALL="$2" ;;
        --out-dir) OUT_DIR="$2" ;;
      esac
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage
      test_result_finish FAIL "Unknown argument: $1"
      ;;
  esac
done

is_decimal_in_range "$INSTANCES" 2 16 || test_result_finish FAIL "--instances takes 2 to 16 (got '$INSTANCES')"
is_decimal_in_range "$FRAMES" 30 100000 || test_result_finish FAIL "--frames takes 30 or more, one second at 30 fps (got '$FRAMES')"
is_decimal_in_range "$TIMEOUT" 1 100000 || test_result_finish FAIL "--timeout takes a positive integer (got '$TIMEOUT')"
is_decimal_in_range "$TOLERANCE" 0 64 || test_result_finish FAIL "--tolerance takes 0 to 64 (got '$TOLERANCE')"
gstreamer_voverlay_operation rectangle "$WIDTH" "$HEIGHT" ||
  test_result_finish FAIL "--width and --height take multiples of 8, 64x64 to 7680x4320 (got ${WIDTH}x${HEIGHT})"
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "${OUT_DIR:?}/.write_test"

log_info "=== $TESTNAME ==="
log_info "Instances: $INSTANCES, ${WIDTH}x${HEIGHT} RGBA at 30 fps, frames=$FRAMES, masks: rectangle circle polygon inverse"
log_info "Pixel tolerance $TOLERANCE, timeout ${TIMEOUT}s"
log_info "Evidence: $OUT_DIR"

# Seed the clock before the first step: the target can boot at 1970 or at the
# image build date, and wall-clock stamps are what ties this log to the rest.
ensure_reasonable_clock || log_warn "System clock is still implausible: $(date 2>/dev/null)"
wait_for_time_sync 20 || log_warn "Continuing with an unsynchronized clock: $(date -u 2>/dev/null)"

gstreamer_imsdk_element_ready qtivoverlay "$INSTALL" "$OUT_DIR/qtivoverlay.inspect.txt" "" "RGBA" "RGBA"
case $? in
  0) ;;
  1) test_result_finish_unavailable "$REQUIRE" "$GSTREAMER_READY_REASON" ;;
  *) test_result_finish FAIL "$GSTREAMER_READY_REASON" ;;
esac
gstreamer_inspect_has_property "$OUT_DIR/qtivoverlay.inspect.txt" masks ||
  test_result_finish FAIL "qtivoverlay has no masks property, see $OUT_DIR/qtivoverlay.inspect.txt"
gstreamer_need_elements "install gst-plugins-base (videotestsrc, videoconvert) and gst-plugins-imsdk-oss (qtivtransform)" videotestsrc videoconvert qtivtransform filesink
# Element and converter engine errors go to the pipeline logs, the converter
# engine names the call that failed (a frame that is not dma-buf memory, a
# surface it cannot create).
GST_DEBUG="${GST_DEBUG:-qtivoverlay:2,video-converter-engine:2}"
GST_DEBUG_NO_COLOR=1
export GST_DEBUG GST_DEBUG_NO_COLOR
command -v od >/dev/null 2>&1 ||
  test_result_finish SKIP "Reading frame pixels needs od (coreutils or BusyBox), it is not installed"

# ------------------------------------------------------- concurrent run
kernel_mark=$(kernel_log_mark 2>/dev/null || true)
i=1
while [ "$i" -le "$INSTANCES" ]; do
  case $(( (i - 1) % 4 )) in
    0) operation=rectangle ;;
    1) operation=circle ;;
    2) operation=polygon ;;
    *) operation=inverse ;;
  esac
  gstreamer_voverlay_operation "$operation" "$WIDTH" "$HEIGHT"
  rm -f "$OUT_DIR/instance$i.rgba"
  # A non-live source paced by a clock-synced sink streams at 30 fps and
  # keeps the exact frame count.
  dut_pipe="videotestsrc num-buffers=$FRAMES $VO_OP_SRC ! $VO_OP_CAPS ! $GSTREAMER_VOVERLAY_FEED ! $VO_OP_CAPS ! qtivoverlay name=dut $VO_OP_PROPS ! video/x-raw,format=RGBA ! $GSTREAMER_VOVERLAY_PACK ! filesink sync=true location=$OUT_DIR/instance$i.rgba"
  log_info "instance $i ($operation, $VO_OP_WHAT): gst-launch-1.0 $dut_pipe"
  printf '%s\n' "$operation" >"$OUT_DIR/instance$i.operation"
  (
    monotonic_ms_now
    printf '%s\n' "$MONOTONIC_MS" >"$OUT_DIR/instance$i.start"
    gstreamer_run_finite_pipeline "$TIMEOUT" "$OUT_DIR/instance$i.log" "$dut_pipe"
    printf '%s %s\n' "$?" "$GSTREAMER_RUN_REASON" >"$OUT_DIR/instance$i.rc"
    monotonic_ms_now
    printf '%s\n' "$MONOTONIC_MS" >"$OUT_DIR/instance$i.end"
  ) &
  pids="$pids $!"
  i=$((i + 1))
done
for pid in $pids; do
  wait "$pid"
done
# All waited for, their ids may be reused from here on.
pids=""

# Every instance must have started before the first one ended, otherwise the
# pipelines ran one after another and nothing concurrent was tested.
last_start=0
first_end=""
i=1
while [ "$i" -le "$INSTANCES" ]; do
  start=$(cat "$OUT_DIR/instance$i.start" 2>/dev/null)
  end=$(cat "$OUT_DIR/instance$i.end" 2>/dev/null)
  log_info "instance $i: started ${start:-?} ms, ended ${end:-?} ms (monotonic)"
  if is_unsigned_number "$start" && [ "$start" -gt "$last_start" ]; then
    last_start=$start
  fi
  if is_unsigned_number "$end" && { [ -z "$first_end" ] || [ "$end" -lt "$first_end" ]; }; then
    first_end=$end
  fi
  i=$((i + 1))
done
overlap=0
if [ -n "$first_end" ] && [ "$last_start" -lt "$first_end" ]; then
  overlap=$((first_end - last_start))
fi
# Process start and end include plugin loading and teardown, so the overlap
# must cover at least half of the streaming time before it counts.
min_overlap=$((FRAMES * 1000 / 30 / 2))
log_info "All $INSTANCES instances ran together for $overlap ms (needs at least $min_overlap ms, half of the ${FRAMES}-frame stream at 30 fps)"

frame_bytes=$((WIDTH * HEIGHT * 4))
i=1
while [ "$i" -le "$INSTANCES" ]; do
  operation=$(cat "$OUT_DIR/instance$i.operation")
  read -r rc reason <"$OUT_DIR/instance$i.rc" || rc=1
  id="instance${i}_$operation"
  out="$OUT_DIR/instance$i.rgba"
  if [ "$rc" != 0 ]; then
    tail -n 15 "$OUT_DIR/instance$i.log" | sed "s/^/[$id] /"
    err=$(gstreamer_voverlay_error "$OUT_DIR/instance$i.log")
    test_result_record FAIL "$id: pipeline failed while $INSTANCES instances ran: ${reason:-no status}${err:+, first element error: $err}, see $OUT_DIR/instance$i.log"
    i=$((i + 1))
    continue
  fi
  grep -E 'qtivoverlay|overlay' "$OUT_DIR/instance$i.log" | grep -E 'WARN|ERROR' | head -n 5 | sed "s/^/[$id] /"
  frames=$(gstreamer_raw_frame_count "$out" "$frame_bytes")
  if [ "${frames:-0}" != "$FRAMES" ]; then
    test_result_record FAIL "$id: $out holds ${frames:-no whole} ${WIDTH}x$HEIGHT RGBA frames, expected $FRAMES, while $INSTANCES instances ran ($(gstreamer_file_size_bytes "$out" 2>/dev/null || echo 0) bytes)"
    i=$((i + 1))
    continue
  fi
  gstreamer_voverlay_operation "$operation" "$WIDTH" "$HEIGHT"
  failed=""
  for frame in 0 $((FRAMES / 2)) last; do
    # shellcheck disable=SC2086 # VO_OP_SHAPES is a list of shape arguments.
    if ! gstreamer_rgba_shape_check "$out" "$frame" "$WIDTH" "$HEIGHT" "$TOLERANCE" "$VO_OP_BORDER" "$VO_OP_OUTSIDE" $VO_OP_SHAPES; then
      failed=$GSTREAMER_SHAPE_REASON
      break
    fi
  done
  if [ -n "$failed" ]; then
    test_result_record FAIL "$id: expected a $VO_OP_WHAT, $failed, while $INSTANCES instances ran, see $out"
    i=$((i + 1))
    continue
  fi
  test_result_record PASS "$id: $FRAMES frames ${WIDTH}x$HEIGHT, first, middle and last frame hold the $VO_OP_WHAT"
  rm -f "${out:?}"
  i=$((i + 1))
done

gstreamer_kernel_window_faults "$kernel_mark" "$OUT_DIR" "$INSTANCES concurrent qtivoverlay pipelines"
case $? in
  0) test_result_record FAIL "$GSTREAMER_FAULT_REASON, see $OUT_DIR/kernel_window.log" ;;
  1) log_info "Kernel log: no GPU or dma-buf fault during the run" ;;
  *) log_warn "Kernel log window unavailable (dmesg not readable), GPU fault check not performed" ;;
esac

# Pipelines that ran one after another tested nothing concurrent: the
# instances are started together, so a missing overlap is a FAIL.
if [ "$overlap" -lt "$min_overlap" ]; then
  test_result_record FAIL "The $INSTANCES instances ran together for only $overlap ms, less than half of the ${FRAMES}-frame stream (last start $last_start ms, first end ${first_end:-?} ms): the pipelines did not stream at the same time, see the instance logs in $OUT_DIR"
fi
test_result_finish
