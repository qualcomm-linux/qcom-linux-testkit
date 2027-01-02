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

TESTNAME="Video_V4L2_Decode_10bit_HDR_Output_Stability"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "Video_V4L2_Decode_10bit_HDR_Output_Stability interrupted"' HUP INT TERM

STREAMS=""
CODEC="hevc"
CLIP=""
NODE=""
TIMEOUT="30"
ITERATIONS="20"
DURATION="0"

usage() {
    cat <<EOF
Usage: $0 [options]
Repeat open, SOURCE_CHANGE and close on a 10-bit stream, checking each iteration and memory health.
  --streams <value>  Clip directory or tar archive holding the 10-bit streams
  --codec <value>  hevc, vp9 or av1
  --clip <value>  10-bit clip name or path, default the first 10-bit named clip
  --node <value>  /dev/videoN decoder node, default the first one offering the codec
  --timeout <value>  Seconds to wait for SOURCE_CHANGE per probe
  --iterations <value>  Probe iterations
  --duration <value>  Stop early after this many seconds when above 0; ITERATIONS is the upper bound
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
            --iterations) ITERATIONS="$2" ;;
            --duration) DURATION="$2" ;;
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
v10_require_int "ITERATIONS" "$ITERATIONS" 1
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
case "$DURATION" in
    ''|*[!0-9]*) test_result_finish FAIL "--duration must be a non-negative integer, got $DURATION" ;;
esac
v10_first_probe "$CODEC" "$CLIPFILE" "$TIMEOUT" "$NODE" "$OUT_DIR/first"
NODE=$V10_NODE
FIRST_FORMATS=$V10_FORMATS
FIRST_GFMT=$V10_GFMT
# Leak check: a decoder instance the driver keeps after close lowers the
# number of instances the node accepts at once, so the capacity is probed
# before and after the loop (generic bound 64).
if ! v10_session_capacity "$NODE" 64 "$OUT_DIR/sessions-before"; then
    test_result_finish FAIL "Could not open $NODE even once for the session-capacity probe before the loop, see the SESSIONS lines"
fi
cap_before=$V10_CAPACITY
log_info "Session capacity of $NODE before the loop: $cap_before (stop=$V10_CAPACITY_STOP)"
res_before=$(system_resource_snapshot)
log_info "Resources before: $res_before"
mem_before=$(meminfo_kb MemAvailable)
start=$(get_monotonic_seconds)
i=1
done_it=0
bad=0
while [ "$i" -le "$ITERATIONS" ]; do
    it_status=0
    v10_probe_logged "$CODEC" "$CLIPFILE" "$TIMEOUT" "$NODE" "$OUT_DIR/it" || it_status=$?
    it_formats=$(v10_kv "$OUT_DIR/it.log" capture_formats)
    it_ms=$(v10_kv "$OUT_DIR/it.log" source_change_ms)
    it_gfmt=$(v10_kv "$OUT_DIR/it.log" g_fmt.pixelformat)
    log_info "iteration=$i rc=$it_status formats=[$it_formats] negotiated=${it_gfmt:-none} source_change_ms=${it_ms:-none} MemAvailable_kB=$(meminfo_kb MemAvailable)"
    if [ "$it_status" -ne 0 ] || [ "$it_formats" != "$FIRST_FORMATS" ] || [ "$it_gfmt" != "$FIRST_GFMT" ]; then
        test_result_record FAIL "First failing iteration $i of $ITERATIONS: rc=$it_status formats=[$it_formats] negotiated ${it_gfmt:-none}, expected [$FIRST_FORMATS] negotiated $FIRST_GFMT"
        bad=1
        break
    fi
    done_it=$i
    if [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - start)) -ge "$DURATION" ]; then
        log_info "Duration ${DURATION}s reached after $i iterations"
        break
    fi
    i=$((i + 1))
done
mem_after=$(meminfo_kb MemAvailable)
log_info "MemAvailable before=${mem_before}kB after=${mem_after}kB (reported, not gated)"
log_info "Resources after: $(system_resource_snapshot) (before: $res_before)"
if v10_session_capacity "$NODE" 64 "$OUT_DIR/sessions-after"; then
    cap_after=$V10_CAPACITY
else
    cap_after=0
fi
log_info "Session capacity of $NODE after the loop: $cap_after (before: $cap_before)"
if [ "$cap_after" -lt "$cap_before" ]; then
    test_result_record FAIL "Session capacity of $NODE fell from $cap_before to $cap_after over $done_it open/close cycles, decoder instances leaked"
    bad=1
fi
if [ "$bad" -eq 0 ]; then
    test_result_record PASS "$done_it iterations reached SOURCE_CHANGE with identical formats and negotiated $FIRST_GFMT, session capacity $cap_before before and $cap_after after, MemAvailable ${mem_before}kB to ${mem_after}kB reported"
fi
v10_fault_gate "$mark" "$OUT_DIR/kernel.log" "$VIDEO_FAULT_MODULES" "the repeated probes"
test_result_finish
