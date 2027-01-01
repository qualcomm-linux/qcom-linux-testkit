#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Video_V4L2_Decode_Dynamic_Resolution_KPI: measures capture reconfiguration time, change-to-first-frame latency and decode frame rate across a resolution ladder, with warm-up and several samples (median/min/max).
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
. "$TOOLS/lib_video.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video_drc.sh"

TESTNAME="Video_V4L2_Decode_Dynamic_Resolution_KPI"
RES_FILE="${RES_FILE:-$SCRIPT_DIR/$TESTNAME.res}"
OUT_BASE="${OUT_BASE:-$SCRIPT_DIR/results}"
DEV="${DEV:-}"
CODEC="${CODEC:-h264}"
SCENARIO="${SCENARIO:-auto}"
SAMPLES="${SAMPLES:-5}"
WARMUP="${WARMUP:-1}"
SEG_FRAMES="${SEG_FRAMES:-30}"
TIMEOUT="${TIMEOUT:-30}"
MAX_FIRST_FRAME_MS="${MAX_FIRST_FRAME_MS:-}"
MIN_FPS="${MIN_FPS:-}"
REQUIRE="${REQUIRE:-0}"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

usage() {
    echo "Usage: $0 [--dev /dev/videoN] [--codec h264|hevc] [--scenario auto|NAME] [--samples N] [--warmup N] [--seg-frames N] [--timeout S] [--max-first-frame-ms N] [--min-fps N] [--require 0|1]"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dev|--codec|--scenario|--samples|--warmup|--seg-frames|--timeout|--max-first-frame-ms|--min-fps|--require)
            [ $# -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --dev) DEV="$2" ;;
                --codec) CODEC="$2" ;;
                --scenario) SCENARIO="$2" ;;
                --samples) SAMPLES="$2" ;;
                --warmup) WARMUP="$2" ;;
                --seg-frames) SEG_FRAMES="$2" ;;
                --timeout) TIMEOUT="$2" ;;
                --max-first-frame-ms) MAX_FIRST_FRAME_MS="$2" ;;
                --min-fps) MIN_FPS="$2" ;;
                --require) REQUIRE="$2" ;;
            esac
            shift 2
            ;;
        -h|--help)
            usage
            test_result_finish SKIP "help requested, no test run"
            ;;
        *)
            usage
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done
case "$REQUIRE" in 0|1) ;; *) test_result_finish FAIL "--require must be 0 or 1, got '$REQUIRE'" ;; esac
case "$CODEC" in h264|hevc) ;; *) test_result_finish FAIL "--codec must be h264 or hevc, got '$CODEC'" ;; esac
[ "$SCENARIO" = auto ] || drcl_scenario_sizes "$SCENARIO" >/dev/null ||
    test_result_finish FAIL "unknown scenario '$SCENARIO'"
for v in "$SAMPLES" "$SEG_FRAMES" "$TIMEOUT"; do
    drcl_num_ok "$v" 1000 || test_result_finish FAIL "numeric options must be decimals without leading zeros, got '$v'"
done
case "$WARMUP" in 0) ;; *) drcl_num_ok "$WARMUP" 100 || test_result_finish FAIL "--warmup must be 0-100, got '$WARMUP'" ;; esac
for v in "$MAX_FIRST_FRAME_MS" "$MIN_FPS"; do
    [ -z "$v" ] || drcl_num_ok "$v" 1000000 || test_result_finish FAIL "goals must be decimals without leading zeros, got '$v'"
done

OUT_DIR=$(test_create_run_directory "$OUT_BASE/$TESTNAME") ||
    test_result_finish FAIL "cannot create evidence directory under $OUT_BASE"

trap 'test_result_finish FAIL "interrupted"' HUP INT TERM
# Seed and settle the wall clock before the first step so every console
# timestamp correlates with the LAVA log; durations stay monotonic.
ensure_reasonable_clock || log_warn "system clock still looks invalid, durations stay monotonic"
wait_for_time_sync || log_warn "system clock not synchronized, durations stay monotonic"
drcl_init
log_info "Selection: dev=${DEV:-auto} codec=$CODEC scenario=$SCENARIO samples=$SAMPLES warmup=$WARMUP seg_frames=$SEG_FRAMES goals: first_frame<=${MAX_FIRST_FRAME_MS:-none}ms fps>=${MIN_FPS:-none} workload=HW-encoded videotestsrc ball NV12 30fps, build: any (default image) out=$OUT_DIR"
if ! drcl_prereq; then
    test_result_finish_unavailable "$REQUIRE" "$DRCL_REASON"
fi
drcl_discover "$CODEC" "$DEV"
case $? in
    0) ;;
    1) test_result_finish FAIL "$CODEC decoder unusable: $DRCL_REASON" ;;
    *) test_result_finish_unavailable "$REQUIRE" "$DRCL_REASON" ;;
esac
if ! drcl_have_encoder "$CODEC"; then
    test_result_finish_unavailable "$REQUIRE" "no GStreamer HW encoder $(drcl_encoder_element "$CODEC") or gst-launch-1.0, streams cannot be built on target"
fi
if [ "$SCENARIO" = auto ]; then
    # Largest workload the decoder offers: ladder needs 3840x2160, the
    # fallbacks stay within 1280x720 and still change resolution in-stream.
    drcl_pick_scenario ladder tenchange small ||
        test_result_finish_unavailable "$REQUIRE" "$DRCL_REASON"
    SCENARIO=$DRCL_PICK
    log_info "scenario=auto selected $SCENARIO for decoder cap ${DRC_MAXW:-0}x${DRC_MAXH:-0} (0 = no limit reported)${DRCL_PICK_WHY:+, passed over: $DRCL_PICK_WHY}"
fi
sizes=$(drcl_scenario_sizes "$SCENARIO")
if ! drcl_scenario_fits "$sizes"; then
    test_result_finish_unavailable "$REQUIRE" "requested scenario $SCENARIO does not fit: $DRCL_REASON (use --scenario auto)"
fi
log_info "scenario $SCENARIO sizes: $sizes"

CSV="$OUT_DIR/kpi.csv"
echo "sample,reconfig_ms,first_frame_ms,fps" >"$CSV"
ALL_RECONF=""
ALL_FIRST=""
ALL_FPS=""
total=$((WARMUP + SAMPLES))
i=0
while [ "$i" -lt "$total" ]; do
    i=$((i + 1))
    drcl_run "$CODEC" "$SCENARIO" "$SEG_FRAMES" "$OUT_DIR" "s$i" "$TIMEOUT"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        if [ "$rc" -eq 2 ] && [ "$i" -eq 1 ]; then
            test_result_finish_unavailable "$REQUIRE" "sample $i: $DRCL_REASON"
        fi
        test_result_finish FAIL "sample $i invalid, decode did not verify: $DRCL_REASON (log $DRCL_LOG)"
    fi
    rec=$(drcl_metric "$DRCL_LOG" reconfig_ms)
    fst=$(drcl_metric "$DRCL_LOG" change_to_first_frame_ms)
    fps=$(sed -n 's/^DRC_METRIC fps=\([0-9.]*\).*/\1/p' "$DRCL_LOG" | sed -n '1p')
    if [ -z "$rec" ] || [ -z "$fst" ] || [ -z "$fps" ]; then
        test_result_finish FAIL "sample $i invalid: client printed no reconfig/first-frame/fps metrics (reconfig='$rec' first='$fst' fps='$fps')"
    fi
    rmed=$(drcl_stats "$rec" | awk '{print $1}')
    fmed=$(drcl_stats "$fst" | awk '{print $1}')
    if [ "$i" -le "$WARMUP" ]; then
        log_info "warm-up $i: reconfig_med=${rmed}ms first_frame_med=${fmed}ms fps=$fps (discarded)"
        continue
    fi
    log_info "sample $((i - WARMUP)): reconfig_ms=[$rec] first_frame_ms=[$fst] fps=$fps"
    echo "$((i - WARMUP)),$rmed,$fmed,$fps" >>"$CSV"
    ALL_RECONF="${ALL_RECONF:+$ALL_RECONF,}$rec"
    ALL_FIRST="${ALL_FIRST:+$ALL_FIRST,}$fst"
    ALL_FPS="${ALL_FPS:+$ALL_FPS,}$fps"
done
r_st=$(drcl_stats "$ALL_RECONF")
r_med=$(echo "$r_st" | awk '{print $1}')
r_min=$(echo "$r_st" | awk '{print $2}')
r_max=$(echo "$r_st" | awk '{print $3}')
f_st=$(drcl_stats "$ALL_FIRST")
f_med=$(echo "$f_st" | awk '{print $1}')
f_min=$(echo "$f_st" | awk '{print $2}')
f_max=$(echo "$f_st" | awk '{print $3}')
p_st=$(drcl_stats "$ALL_FPS")
p_med=$(echo "$p_st" | awk '{print $1}')
p_min=$(echo "$p_st" | awk '{print $2}')
p_max=$(echo "$p_st" | awk '{print $3}')
{
    echo "metric,unit,median,min,max"
    echo "capture_reconfig,ms,$r_med,$r_min,$r_max"
    echo "change_to_first_frame,ms,$f_med,$f_min,$f_max"
    echo "decode_fps,fps,$p_med,$p_min,$p_max"
} >"$OUT_DIR/kpi_summary.csv"
log_info "metric | unit | median | min | max"
log_info "capture_reconfig | ms | $r_med | $r_min | $r_max"
log_info "change_to_first_frame | ms | $f_med | $f_min | $f_max"
log_info "decode_fps | fps | $p_med | $p_min | $p_max"
test_result_record PASS "measured $SAMPLES samples ($CODEC $SCENARIO, warm-up $WARMUP): first_frame median ${f_med}ms (min $f_min max $f_max), reconfig median ${r_med}ms, fps median $p_med"
if [ -n "$MAX_FIRST_FRAME_MS" ]; then
    if awk -v v="$f_med" -v g="$MAX_FIRST_FRAME_MS" 'BEGIN{exit !(v<=g)}'; then
        test_result_record PASS "change-to-first-frame median ${f_med}ms <= goal ${MAX_FIRST_FRAME_MS}ms"
    else
        test_result_record FAIL "change-to-first-frame median ${f_med}ms exceeds goal ${MAX_FIRST_FRAME_MS}ms"
    fi
fi
if [ -n "$MIN_FPS" ]; then
    if awk -v v="$p_med" -v g="$MIN_FPS" 'BEGIN{exit !(v>=g)}'; then
        test_result_record PASS "decode fps median $p_med >= goal $MIN_FPS"
    else
        test_result_record FAIL "decode fps median $p_med below goal $MIN_FPS"
    fi
fi
test_result_finish
