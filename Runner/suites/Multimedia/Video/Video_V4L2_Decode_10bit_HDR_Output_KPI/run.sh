#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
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

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_video_10bit.sh"

TESTNAME="Video_V4L2_Decode_10bit_HDR_Output_KPI"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "Video_V4L2_Decode_10bit_HDR_Output_KPI interrupted"' HUP INT TERM

STREAMS=""
CODEC="hevc"
CLIP=""
NODE=""
TIMEOUT="30"
SAMPLES="10"
WARMUP="2"
MAX_MS=""

usage() {
    cat <<EOF
Usage: $0 [options]
Measure the time from STREAMON to SOURCE_CHANGE on a 10-bit stream; median, min and max in a results table.
  --streams <value>  Clip directory or tar archive holding the 10-bit streams
  --codec <value>  hevc, vp9 or av1
  --clip <value>  10-bit clip name or path, default the first 10-bit named clip
  --node <value>  /dev/videoN decoder node, default the first one offering the codec
  --timeout <value>  Seconds to wait for SOURCE_CHANGE per probe
  --samples <value>  Measured probes
  --warmup <value>  Discarded warm-up probes
  --max-ms <value>  Optional goal for the median in milliseconds
EOF
}

# parse_args <arguments>...
# Parse explicit values before accessing runtime evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$2" in
            --*)
                test_result_finish FAIL "Missing value for $1 before option=$2"
                ;;
        esac
        case "$1" in
            --streams) STREAMS="$2" ;;
            --codec) CODEC="$2" ;;
            --clip) CLIP="$2" ;;
            --node) NODE="$2" ;;
            --timeout) TIMEOUT="$2" ;;
            --samples) SAMPLES="$2" ;;
            --warmup) WARMUP="$2" ;;
            --max-ms) MAX_MS="$2" ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies python3 grep sed find sort head tar tr awk uname; then
    test_result_finish SKIP "python3 or a core tool is unavailable, the V4L2 ioctl client needs python3"
fi
case "$CODEC" in
    hevc|vp9|av1) ;;
    *) test_result_finish FAIL "--codec must be hevc, vp9 or av1, got $CODEC" ;;
esac
v10_require_int "TIMEOUT" "$TIMEOUT" 1
v10_require_int "SAMPLES" "$SAMPLES" 1
v10_require_int "WARMUP" "$WARMUP" 0
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create results under CWD=$PWD"
# Seed the wall clock before the first step so console timestamps match the
# LAVA and kernel logs; durations stay on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; console timestamps are not the real time"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"
CLIPS=""
if ! V10_WHY=$(v10_check_streams "$STREAMS" "$CLIP"); then
    test_result_finish FAIL "$V10_WHY"
fi
if [ -n "$STREAMS" ] && [ ! -e "$STREAMS" ]; then
    STREAMS=""
fi
if [ -n "$STREAMS" ]; then
    CLIPS=$(video_prepare_stream_dir "$STREAMS" "$OUT_DIR/clips") ||
        test_result_finish FAIL "Cannot use clips --streams=$STREAMS, provide a readable directory or tar archive"
fi
V10_HDR=sdr
if ! CLIPFILE=$(v10_resolve_clip "$CLIPS" "$CODEC" "$CLIP" "$V10_HDR" "$OUT_DIR/gen"); then
    test_result_finish SKIP "No 10-bit $CODEC clip found (--clip=${CLIP:-unset}, searched ${CLIPS:-none} for 10b/main10/hdr names), only hevc has a generated fallback, pass --clip or a pack with a 10-bit stream"
fi
VIDEO_FAULT_MODULES='iris|venus|vidc|v4l2|videobuf|vb2'
mark=$(kernel_log_mark) || test_result_finish SKIP "Validation requires a readable kernel log"

log_info "Test=$TESTNAME kernel=$(uname -r) codec=$CODEC clip=$CLIPFILE node=${NODE:-auto} artifacts=$OUT_DIR"
if [ -n "$MAX_MS" ] && ! printf '%s\n' "$MAX_MS" | grep -Eq '^[1-9][0-9]{0,6}$'; then
    test_result_finish FAIL "--max-ms must be a positive integer, got $MAX_MS"
fi
v10_first_probe "$CODEC" "$CLIPFILE" "$TIMEOUT" "$NODE" "$OUT_DIR/first"
NODE=$V10_NODE
table="$OUT_DIR/source_change_ms.tsv"
: >"$table"
n=1
total=$((WARMUP + SAMPLES))
while [ "$n" -le "$total" ]; do
    if ! v10_probe_logged "$CODEC" "$CLIPFILE" "$TIMEOUT" "$NODE" "$OUT_DIR/s"; then
        test_result_finish FAIL "Probe $n of $total failed, the measurement is invalid"
    fi
    ms=$(v10_kv "$OUT_DIR/s.log" source_change_ms)
    if [ -z "$ms" ]; then
        test_result_finish FAIL "Probe $n reported no source_change_ms, the measurement is invalid"
    fi
    if [ "$n" -le "$WARMUP" ]; then
        log_info "warm-up $n source_change_ms=$ms (discarded)"
    else
        log_info "sample $((n - WARMUP)) source_change_ms=$ms"
        printf '%s\n' "$ms" >>"$table"
    fi
    n=$((n + 1))
done
sort -n "$table" >"$table.sorted"
summary=$(numeric_sample_summary "$table.sorted") ||
    test_result_finish FAIL "No numeric source_change_ms sample in $table, the measurement is invalid"
read -r count median min max <<EOF_SUMMARY
$summary
EOF_SUMMARY
log_info "KPI workload=10-bit $CODEC $CLIPFILE samples=$count source_change_ms median=$median min=$min max=$max (goal=${MAX_MS:-none})"
cp "$table.sorted" "$PWD/results/$TESTNAME.samples.tsv" 2>/dev/null || true
if [ -n "$MAX_MS" ] && awk -v m="$median" -v g="$MAX_MS" 'BEGIN { exit !(m > g) }'; then
    test_result_record FAIL "Median time to SOURCE_CHANGE ${median}ms exceeds the goal ${MAX_MS}ms (min=$min max=$max)"
else
    test_result_record PASS "Time to SOURCE_CHANGE over $count samples: median=${median}ms min=${min}ms max=${max}ms"
fi
v10_fault_gate "$mark" "$OUT_DIR/kernel.log" "$VIDEO_FAULT_MODULES" "the measurement"
test_result_finish
