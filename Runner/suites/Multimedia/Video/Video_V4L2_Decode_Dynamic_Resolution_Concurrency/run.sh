#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Video_V4L2_Decode_Dynamic_Resolution_Concurrency: N decoder instances on the same video device change resolution at the same time (optionally under CPU load); every instance must see its own SOURCE_CHANGE events and match its own reference.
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

TESTNAME="Video_V4L2_Decode_Dynamic_Resolution_Concurrency"
RES_FILE="${RES_FILE:-$SCRIPT_DIR/$TESTNAME.res}"
OUT_BASE="${OUT_BASE:-$SCRIPT_DIR/results}"
DEV="${DEV:-}"
CODEC="${CODEC:-h264}"
INSTANCES="${INSTANCES:-auto}"
SEG_FRAMES="${SEG_FRAMES:-30}"
TIMEOUT="${TIMEOUT:-40}"
BG_LOAD="${BG_LOAD:-1}"
REQUIRE="${REQUIRE:-0}"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

usage() {
    echo "Usage: $0 [--dev /dev/videoN] [--codec h264|hevc] [--instances auto|N] [--seg-frames N] [--timeout S] [--bg-load 0|1] [--require 0|1]"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dev|--codec|--instances|--seg-frames|--timeout|--bg-load|--require)
            [ $# -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --dev) DEV="$2" ;;
                --codec) CODEC="$2" ;;
                --instances) INSTANCES="$2" ;;
                --seg-frames) SEG_FRAMES="$2" ;;
                --timeout) TIMEOUT="$2" ;;
                --bg-load) BG_LOAD="$2" ;;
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
case "$BG_LOAD" in 0|1) ;; *) test_result_finish FAIL "--bg-load must be 0 or 1, got '$BG_LOAD'" ;; esac
case "$CODEC" in h264|hevc) ;; *) test_result_finish FAIL "--codec must be h264 or hevc, got '$CODEC'" ;; esac
for v in "$SEG_FRAMES" "$TIMEOUT"; do
    drcl_num_ok "$v" 3600 || test_result_finish FAIL "numeric options must be decimals 1-3600 without leading zeros, got '$v'"
done
if [ "$INSTANCES" != auto ]; then
    if ! drcl_num_ok "$INSTANCES" 4 || [ "$INSTANCES" -lt 2 ]; then
        test_result_finish FAIL "--instances must be auto or 2-4 (one scenario per instance), got '$INSTANCES'"
    fi
fi

OUT_DIR=$(test_create_run_directory "$OUT_BASE/$TESTNAME") ||
    test_result_finish FAIL "cannot create evidence directory under $OUT_BASE"

LOAD_PIDS=""
stop_load() {
    for lp in $LOAD_PIDS; do
        kill "$lp" 2>/dev/null || true
        wait "$lp" 2>/dev/null || true
    done
    LOAD_PIDS=""
    return 0
}
cleanup() {
    stop_load
    return 0
}
# shellcheck disable=SC2034 # consumed by test_result_finalize
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

# Seed and settle the wall clock before the first step so the console
# timestamps correlate with the LAVA log; durations stay monotonic.
ensure_reasonable_clock || log_warn "system clock still looks invalid, durations stay monotonic"
wait_for_time_sync || log_warn "system clock not synchronized, durations stay monotonic"
drcl_init
log_info "Selection: dev=${DEV:-auto} codec=$CODEC instances=$INSTANCES seg_frames=$SEG_FRAMES timeout=${TIMEOUT}s bg_load=$BG_LOAD require=$REQUIRE out=$OUT_DIR"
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

# Build every segment once, serially, before the overlap starts. A scenario
# whose segments cannot be encoded is dropped, the suite needs two left.
SCN_LIST=""
for scn in ladder tenchange small shrink; do
    sizes=$(drcl_scenario_sizes "$scn")
    drcl_scenario_fits "$sizes" || continue
    scn_ok=1
    for s in $sizes; do
        if ! drcl_build_segment "$CODEC" "$s" "$SEG_FRAMES" "$OUT_DIR/seg_${CODEC}_${s}_${SEG_FRAMES}.bin"; then
            log_warn "scenario $scn dropped: could not encode $CODEC $s with $(drcl_encoder_element "$CODEC")"
            scn_ok=0
            break
        fi
    done
    if [ "$scn_ok" = 1 ]; then
        SCN_LIST="${SCN_LIST:+$SCN_LIST }$scn"
    fi
done
log_info "scenarios with built segments: ${SCN_LIST:-none}"
# shellcheck disable=SC2086 # SCN_LIST holds separate words
set -- $SCN_LIST
if [ $# -lt 2 ]; then
    test_result_finish_unavailable "$REQUIRE" "fewer than 2 scenarios could be built and fit the decoder cap ${DRC_MAXW:-?}x${DRC_MAXH:-?} (built: ${SCN_LIST:-none}), two overlapping instances are needed"
fi
# auto: one instance per scenario this DUT can decode (decoder frame-size cap
# from VIDIOC_ENUM_FRAMESIZES) and encode (HW encoder), at most the 4 scenarios.
if [ "$INSTANCES" = auto ]; then
    INSTANCES=$#
    log_info "instances=auto: $INSTANCES (one per scenario that fits decoder cap ${DRC_MAXW:-0}x${DRC_MAXH:-0} and was encoded: $SCN_LIST)"
elif [ "$INSTANCES" -gt $# ]; then
    log_warn "--instances $INSTANCES requested, only $# scenarios fit and were built ($SCN_LIST): running $#"
    INSTANCES=$#
else
    log_info "instances=$INSTANCES (operator override; $# scenarios available: $SCN_LIST)"
fi
drcl_kmsg_begin "$OUT_DIR"

run_round() {
    rr_name="$1"
    rr_pids=""
    rr_i=0
    rm -f "$OUT_DIR/${rr_name}.go" "$OUT_DIR/${rr_name}.go.ready."*
    for scn in $SCN_LIST; do
        [ "$rr_i" -lt "$INSTANCES" ] || break
        sizes=$(drcl_scenario_sizes "$scn")
        if ! drcl_scenario_fits "$sizes"; then
            continue
        fi
        rr_i=$((rr_i + 1))
        (
            DRCL_START_FILE="$OUT_DIR/${rr_name}.go"
            export DRCL_START_FILE
            drcl_run "$CODEC" "$scn" "$SEG_FRAMES" "$OUT_DIR" "${rr_name}_inst${rr_i}_$scn" "$TIMEOUT" >"$OUT_DIR/${rr_name}_inst${rr_i}.console" 2>&1
            rc=$?
            printf '%s\n' "$DRCL_REASON" >"$OUT_DIR/${rr_name}_inst${rr_i}.reason"
            exit "$rc"
        ) &
        rr_pids="$rr_pids $!:$rr_i:$scn"
    done
    if [ "$rr_i" -lt 2 ]; then
        test_result_record SKIP "$rr_name: only $rr_i scenario fits the decoder cap ${DRC_MAXW}x${DRC_MAXH}, two overlapping instances are needed"
        return 0
    fi
    # Every instance finished its reference decodes and waits at the
    # barrier; release them together so the main decodes overlap. An
    # instance that already exited (reference FAIL or SKIP) never reaches
    # the barrier, so stop waiting once the others are ready.
    rr_start=$(get_monotonic_seconds)
    rr_max=$((TIMEOUT * 3 * (rr_i + 1)))
    rr_ready=0
    rr_gone=0
    while :; do
        rr_ready=$(find "$OUT_DIR" -name "${rr_name}.go.ready.*" 2>/dev/null | wc -l)
        rr_gone=0
        for entry in $rr_pids; do
            kill -0 "${entry%%:*}" 2>/dev/null || rr_gone=$((rr_gone + 1))
        done
        [ $((rr_ready + rr_gone)) -ge "$rr_i" ] && break
        rr_wait=$(( $(get_monotonic_seconds) - rr_start ))
        [ "$rr_wait" -lt "$rr_max" ] || break
        sleep 1
    done
    rr_wait=$(( $(get_monotonic_seconds) - rr_start ))
    log_info "$rr_name: $rr_ready of $rr_i instances at the barrier, $rr_gone exited before it, after ${rr_wait}s, releasing"
    : >"$OUT_DIR/${rr_name}.go"
    for entry in $rr_pids; do
        pid=${entry%%:*}
        rest=${entry#*:}
        idx=${rest%%:*}
        scn=${rest#*:}
        wait "$pid"
        rc=$?
        # drcl_run already bounds the client log (drcl_show): print it whole
        log_info "---- $rr_name instance $idx ($scn) console ----"
        cat "$OUT_DIR/${rr_name}_inst${idx}.console"
        reason=$(cat "$OUT_DIR/${rr_name}_inst${idx}.reason" 2>/dev/null)
        case "$rc" in
            0) CONC_PASS=$((CONC_PASS + 1)); test_result_record PASS "$rr_name instance $idx ($scn): $reason" ;;
            2) test_result_record SKIP "$rr_name instance $idx ($scn): $reason" ;;
            *) test_result_record FAIL "$rr_name instance $idx ($scn) rc=$rc: $reason" ;;
        esac
    done
    # Overlap proof: every instance prints its decode interval on the
    # system-wide monotonic clock; the intervals must share a common window.
    rr_spans=""
    for entry in $rr_pids; do
        rest=${entry#*:}
        idx=${rest%%:*}
        scn=${rest#*:}
        sp=$(sed -n 's/^DRC_METRIC span_s=\(.*\)/\1/p' "$OUT_DIR/drc_${rr_name}_inst${idx}_${scn}.log" 2>/dev/null | sed -n '1p')
        [ -n "$sp" ] && rr_spans="$rr_spans $sp"
    done
    # shellcheck disable=SC2086 # rr_spans holds separate start,end words
    set -- $rr_spans
    if [ $# -ge 2 ]; then
        rr_ov=$(printf '%s\n' "$@" | awk -F, '{ if (NR==1||$1>s) s=$1; if (NR==1||$2<e) e=$2 } END { printf "%.3f %.3f", e-s, s }')
        log_info "$rr_name: decode intervals ($#): $rr_spans; common window ${rr_ov%% *}s"
        case "${rr_ov%% *}" in
            -*) test_result_record FAIL "$rr_name: decode intervals of the instances do not intersect (common window ${rr_ov%% *}s), the decodes did not overlap: $rr_spans; raise --seg-frames" ;;
            *) test_result_record PASS "$rr_name: $# decodes overlapped for ${rr_ov%% *}s" ;;
        esac
    fi
    return 0
}

CONC_PASS=0
run_round plain
if [ "$BG_LOAD" = 1 ]; then
    n=$(nproc 2>/dev/null || echo 2)
    log_info "starting $n CPU busy loops for the mixed round"
    i=0
    while [ "$i" -lt "$n" ]; do
        ( while :; do :; done ) &
        LOAD_PIDS="$LOAD_PIDS $!"
        i=$((i + 1))
    done
    run_round loaded
    stop_load
fi
drcl_kmsg_end "$OUT_DIR"
if [ "$CONC_PASS" -eq 0 ] && [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
    test_result_finish_unavailable "$REQUIRE" "no overlapping decode ran: ${TEST_RESULT_FIRST_SKIP:-nothing selected}"
fi
test_result_finish
