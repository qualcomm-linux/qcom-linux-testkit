#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Camera_QMMF_FPS_KPI: measures the frame rate that qtiqmmfsrc delivers for
# each format and size, from the buffer timestamps of several timed runs.
# Reports the median, minimum and maximum rate and the longest gap between
# frames, and compares the median with a share of the requested rate.
# Config 2/overlay image (camera-service) only.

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
TESTNAME="Camera_QMMF_FPS_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
CAMERA=0
# Nominal list, fitted to the sizes and the rate the camera offers when
# --cases is auto (gstreamer_qmmf_fit_streams).
NOMINAL_CASES="NV12:1920x1080@30 NV12_Q08C:1920x1080@30"
CASES=auto
DURATION=10
SAMPLES=3
MIN_PERCENT=95
SERVER_SOCKET=/run/cam_server/le_cam_socket
SERVER_WAIT=10
REQUIRE=0
INSTALL=1
OUT_DIR=""

usage() {
  cat <<USAGE
Usage: $0 [options]
  --camera ID           Camera id passed to qtiqmmfsrc (default $CAMERA)
  --cases LIST|auto     FORMAT:WIDTHxHEIGHT@FPS cases, FORMAT NV12 or NV12_Q08C.
                        auto (default) fits "$NOMINAL_CASES" to the range the
                        camera offers
  --duration SEC        Run time of each sample, at least 5 (default $DURATION)
  --samples N           Timed runs per case (default $SAMPLES)
  --min-percent PCT     Goal for the median rate as a share of the requested rate,
                        0 = report only (default $MIN_PERCENT)
  --server-socket PATH  Camera service socket that must be listening (default $SERVER_SOCKET)
  --server-wait SEC     Time allowed for that socket to listen (default $SERVER_WAIT)
  --require 0|1         1 = FAIL instead of SKIP when qtiqmmfsrc or camera-service is missing
  --install 0|1         0 = never install IMSDK packages on Debian/Ubuntu (default 1)
  --out-dir DIR         Evidence directory without spaces (default ./logs_$TESTNAME)
USAGE
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # read by test_result_finalize
TEST_RESULT_CLEANUP=gstreamer_qmmf_camera_restore
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --camera|--cases|--duration|--samples|--min-percent|--server-socket|--server-wait|--require|--install|--out-dir)
      if [ $# -lt 2 ]; then
        test_result_finish FAIL "$1 needs a value"
      fi
      case "$1" in
        --camera) CAMERA="$2" ;;
        --cases) CASES="$2" ;;
        --duration) DURATION="$2" ;;
        --samples) SAMPLES="$2" ;;
        --min-percent) MIN_PERCENT="$2" ;;
        --server-socket) SERVER_SOCKET="$2" ;;
        --server-wait) SERVER_WAIT="$2" ;;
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

is_decimal_in_range "$CAMERA" 0 32 || test_result_finish FAIL "--camera takes 0 to 32 (got '$CAMERA')"
is_decimal_in_range "$DURATION" 5 3600 || test_result_finish FAIL "--duration takes 5 to 3600 seconds (got '$DURATION')"
is_decimal_in_range "$SAMPLES" 1 100 || test_result_finish FAIL "--samples takes 1 to 100 (got '$SAMPLES')"
if ! is_unsigned_number "$MIN_PERCENT" || [ "$MIN_PERCENT" -gt 100 ]; then
  test_result_finish FAIL "--min-percent takes 0 to 100 (got '$MIN_PERCENT')"
fi
is_unsigned_number "$SERVER_WAIT" || test_result_finish FAIL "--server-wait takes a non-negative integer (got '$SERVER_WAIT')"
case "$REQUIRE$INSTALL" in
  [01][01]) ;;
  *) test_result_finish FAIL "--require and --install take 0 or 1 (got $REQUIRE, $INSTALL)" ;;
esac
CASES_MODE=explicit
if [ "$CASES" = auto ]; then
  CASES_MODE=auto
  CASES=$NOMINAL_CASES
fi
case_count=0
for kpi_case in $CASES; do
  case "${kpi_case%%:*}" in
    NV12|NV12_Q08C) ;;
    *) test_result_finish FAIL "--cases entry '$kpi_case' needs format NV12 or NV12_Q08C" ;;
  esac
  case "$kpi_case" in
    *:*) gstreamer_parse_stream_spec "${kpi_case#*:}" || test_result_finish FAIL "--cases entry '$kpi_case' is not FORMAT:WIDTHxHEIGHT@FPS" ;;
    *) test_result_finish FAIL "--cases entry '$kpi_case' is not FORMAT:WIDTHxHEIGHT@FPS" ;;
  esac
  case_count=$((case_count + 1))
done
[ "$case_count" -gt 0 ] || test_result_finish FAIL "--cases is empty"

[ -n "$OUT_DIR" ] || OUT_DIR="$PWD/logs_$TESTNAME"
case "$OUT_DIR" in
  *[[:space:]]*) test_result_finish FAIL "--out-dir must not contain spaces, gst-launch-1.0 splits the pipeline into words (got '$OUT_DIR')" ;;
esac
if ! mkdir -p "$OUT_DIR" || ! : >"$OUT_DIR/.write_test"; then
  test_result_finish FAIL "Cannot create writable evidence directory $OUT_DIR"
fi
rm -f "$OUT_DIR/.write_test"

log_info "=== $TESTNAME ==="
log_info "Camera $CAMERA, cases: $CASES"
log_info "Samples=$SAMPLES of ${DURATION}s, goal: median >= ${MIN_PERCENT}% of the requested rate (0 = report only)"
log_info "Evidence: $OUT_DIR"


kpi_formats=""
for kpi_case in $CASES; do
  kpi_formats="$kpi_formats ${kpi_case%%:*}"
done
# shellcheck disable=SC2086 # one argument per format
gstreamer_qmmf_need_camera "$REQUIRE" "$INSTALL" "$OUT_DIR/qtiqmmfsrc.inspect.txt" "$SERVER_SOCKET" "$SERVER_WAIT" $kpi_formats
gstreamer_need_elements "install the GStreamer core plugins" queue identity fakesink
if ! gstreamer_qmmf_fit_streams "$CASES_MODE" 0 "$CASES"; then
  test_result_finish_unavailable "$REQUIRE" "--cases: $GSTREAMER_QMMF_FIT_REASON"
fi
if [ "$GSTREAMER_QMMF_STREAMS" != "$CASES" ]; then
  log_info "--cases fitted to the qtiqmmfsrc video range: $CASES -> $GSTREAMER_QMMF_STREAMS"
  CASES=$GSTREAMER_QMMF_STREAMS
fi

TABLE="$OUT_DIR/kpi.tsv"
printf 'case\tsamples\tmedian_fps\tmin_fps\tmax_fps\tmax_gap_ms\trequested_fps\tgoal_fps\tverdict\n' >"$TABLE"

for kpi_case in $CASES; do
  fmt=${kpi_case%%:*}
  gstreamer_parse_stream_spec "${kpi_case#*:}"
  width=$GSTREAMER_SPEC_W
  height=$GSTREAMER_SPEC_H
  fps=$GSTREAMER_SPEC_FPS
  id="${fmt}_${width}x${height}@${fps}"
  caps=$(gstreamer_qmmf_stream_caps "$fmt" "$width" "$height" "$fps")
  pipe="qtiqmmfsrc camera=$CAMERA ! $caps ! queue ! identity name=kpi silent=false ! fakesink sync=false"
  log_info "$id: gst-launch-1.0 $pipe"
  : >"$OUT_DIR/$id.samples"
  worst_gap=0
  case_failed=""
  sample=1
  while [ "$sample" -le "$SAMPLES" ]; do
    log="$OUT_DIR/$id.sample$sample.log"
    if ! gstreamer_run_live_pipeline "$DURATION" "$log" "$pipe"; then
      tail -n 15 "$log" | sed "s/^/[$id] /"
      gstreamer_qmmf_open_evidence "$OUT_DIR/camera-open.txt"
      case_failed="sample $sample: $GSTREAMER_RUN_REASON; $GSTREAMER_QMMF_OPEN_EVIDENCE, see $log"
      break
    fi
    sample_caps=$(gstreamer_log_pad_caps "$log" kpi sink)
    if [ "$(gstreamer_caps_field "$sample_caps" format)" != "$fmt" ] ||
       [ "$(gstreamer_caps_field "$sample_caps" width)" != "$width" ] ||
       [ "$(gstreamer_caps_field "$sample_caps" height)" != "$height" ]; then
      case_failed="sample $sample negotiated '${sample_caps:-no caps}', requested ${width}x${height} $fmt, see $log"
      break
    fi
    if ! gstreamer_log_stream_stats "$log" kpi; then
      case_failed="sample $sample delivered $GSTREAMER_STREAM_FRAMES timestamped frames in ${DURATION}s, see $log"
      break
    fi
    log_info "$id sample $sample: $GSTREAMER_STREAM_FRAMES frames, $GSTREAMER_STREAM_FPS fps from timestamps, largest gap $GSTREAMER_STREAM_MAX_GAP_MS ms"
    printf '%s\n' "$GSTREAMER_STREAM_FPS" >>"$OUT_DIR/$id.samples"
    numeric_compare "$GSTREAMER_STREAM_MAX_GAP_MS" gt "$worst_gap" && worst_gap=$GSTREAMER_STREAM_MAX_GAP_MS
    sample=$((sample + 1))
  done
  if [ -n "$case_failed" ]; then
    test_result_record FAIL "$id: $case_failed"
    printf '%s\t%s\t\t\t\t\t%s\t\tFAIL\n' "$id" "$((sample - 1))" "$fps" >>"$TABLE"
    continue
  fi
  summary=$(numeric_min_median_max "$OUT_DIR/$id.samples")
  # shellcheck disable=SC2086 # split the count, min, median and max fields
  set -- $summary
  count=$1
  min=$2
  median=$3
  max=$4
  goal=$(awk -v f="$fps" -v p="$MIN_PERCENT" 'BEGIN { printf "%.3f", f * p / 100 }')
  goal_text="goal $goal fps"
  [ "$MIN_PERCENT" -eq 0 ] && goal_text="report only, no goal"
  frame_ms=$(awk -v f="$median" 'BEGIN { if (f > 0) printf "%.2f", 1000 / f; else print "n/a" }')
  log_info "$id: KPI median=$median fps min=$min fps max=$max fps over $count samples (${frame_ms} ms per frame), largest gap $worst_gap ms, requested $fps fps, $goal_text"
  verdict=PASS
  [ "$MIN_PERCENT" -eq 0 ] && verdict=REPORT
  if [ "$MIN_PERCENT" -gt 0 ] && ! numeric_compare "$median" ge "$goal"; then
    verdict=FAIL
    test_result_record FAIL "$id: median $median fps is below the goal of $goal fps (${MIN_PERCENT}% of $fps, min $min, max $max over $count samples, largest gap $worst_gap ms)"
  else
    test_result_record PASS "$id: median $median fps (min $min, max $max over $count samples, $frame_ms ms per frame, largest gap $worst_gap ms), $goal_text"
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$count" "$median" "$min" "$max" "$worst_gap" "$fps" "$goal" "$verdict" >>"$TABLE"
done

log_info "KPI table: $TABLE"
sed 's/^/[kpi] /' "$TABLE"
test_result_finish
