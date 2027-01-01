#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Video_V4L2_Decode_Dynamic_Resolution_Stability: repeats a 10-change dynamic-resolution decode ITERATIONS times (or for DURATION seconds); every iteration must pass and the driver, node, memory and kernel log must stay healthy.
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

TESTNAME="Video_V4L2_Decode_Dynamic_Resolution_Stability"
RES_FILE="${RES_FILE:-$SCRIPT_DIR/$TESTNAME.res}"
OUT_BASE="${OUT_BASE:-$SCRIPT_DIR/results}"
DEV="${DEV:-}"
CODEC="${CODEC:-h264}"
SCENARIO="${SCENARIO:-tenchange}"
ITERATIONS="${ITERATIONS:-5}"
DURATION="${DURATION:-0}"
SEG_FRAMES="${SEG_FRAMES:-8}"
TIMEOUT="${TIMEOUT:-30}"
SLAB_GROWTH_KB="${SLAB_GROWTH_KB:-16384}"
REQUIRE="${REQUIRE:-0}"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1

usage() {
    echo "Usage: $0 [--dev /dev/videoN] [--codec h264|hevc] [--scenario NAME] [--iterations N] [--duration S] [--seg-frames N] [--timeout S] [--slab-growth-kb N] [--require 0|1]"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dev|--codec|--scenario|--iterations|--duration|--seg-frames|--timeout|--slab-growth-kb|--require)
            [ $# -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --dev) DEV="$2" ;;
                --codec) CODEC="$2" ;;
                --scenario) SCENARIO="$2" ;;
                --iterations) ITERATIONS="$2" ;;
                --duration) DURATION="$2" ;;
                --seg-frames) SEG_FRAMES="$2" ;;
                --timeout) TIMEOUT="$2" ;;
                --slab-growth-kb) SLAB_GROWTH_KB="$2" ;;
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
drcl_scenario_sizes "$SCENARIO" >/dev/null || test_result_finish FAIL "unknown scenario '$SCENARIO'"
for v in "$ITERATIONS" "$SEG_FRAMES" "$TIMEOUT" "$SLAB_GROWTH_KB"; do
    drcl_num_ok "$v" 100000 || test_result_finish FAIL "numeric options must be decimals without leading zeros, got '$v'"
done
case "$DURATION" in 0) ;; *) drcl_num_ok "$DURATION" 86400 || test_result_finish FAIL "--duration must be 0 or 1-86400 seconds, got '$DURATION'" ;; esac

OUT_DIR=$(test_create_run_directory "$OUT_BASE/$TESTNAME") ||
    test_result_finish FAIL "cannot create evidence directory under $OUT_BASE"

trap 'test_result_finish FAIL "interrupted"' HUP INT TERM
slab() { awk '/^SUnreclaim:/ {print $2; exit}' /proc/meminfo 2>/dev/null; }
memavail() { awk '/^MemAvailable:/ {print $2; exit}' /proc/meminfo 2>/dev/null; }

# Seed and settle the wall clock before the first step so every console
# timestamp correlates with the LAVA log; the run itself is bounded by
# monotonic time, so a later NTP step cannot cut it short.
ensure_reasonable_clock || log_warn "system clock still looks invalid, durations stay monotonic"
wait_for_time_sync || log_warn "system clock not synchronized, durations stay monotonic"
drcl_init
log_info "Selection: dev=${DEV:-auto} codec=$CODEC scenario=$SCENARIO iterations=$ITERATIONS duration=${DURATION}s seg_frames=$SEG_FRAMES timeout=${TIMEOUT}s slab_growth_kb=$SLAB_GROWTH_KB require=$REQUIRE out=$OUT_DIR"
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
sizes=$(drcl_scenario_sizes "$SCENARIO")
if ! drcl_scenario_fits "$sizes"; then
    test_result_finish_unavailable "$REQUIRE" "$DRCL_REASON"
fi
drcl_kmsg_begin "$OUT_DIR"
sl0=$(slab); mem0=$(memavail)
log_info "baseline: SUnreclaim_kB=${sl0:-n/a} MemAvailable_kB=${mem0:-n/a}"
fd_first=""
fd_bad=0
log_info "iter | result | frames | changes | mem_kB | SUnreclaim_kB | client_fds | node"

start=$(get_monotonic_seconds)
i=0
bad=0
while :; do
    i=$((i + 1))
    if [ "$DURATION" -gt 0 ]; then
        [ $(( $(get_monotonic_seconds) - start )) -lt "$DURATION" ] || break
    elif [ "$i" -gt "$ITERATIONS" ]; then
        break
    fi
    drcl_run "$CODEC" "$SCENARIO" "$SEG_FRAMES" "$OUT_DIR" "iter$i" "$TIMEOUT"
    rc=$?
    frames=$(sed -n 's/^DRC_METRIC changes=[0-9]* frames=\([0-9]*\).*/\1/p' "$DRCL_LOG" | sed -n '1p')
    chg=$(sed -n 's/^DRC_METRIC changes=\([0-9]*\) .*/\1/p' "$DRCL_LOG" | sed -n '1p')
    if [ -e "${DRC_DEV:-/nonexistent}" ]; then node=present; else node=MISSING; fi
    cfd=$(sed -n 's/^DRC_METRIC fds=\(-*[0-9]*\).*/\1/p' "$DRCL_LOG" | sed -n '1p')
    log_info "$i | rc=$rc | ${frames:-n/a} | ${chg:-n/a} | $(memavail) | $(slab) | ${cfd:-n/a} | $node"
    if [ "$rc" -eq 2 ] && [ "$i" -eq 1 ]; then
        # capability absent on the first decode (client SKIP), not a regression
        test_result_finish_unavailable "$REQUIRE" "iteration 1: $DRCL_REASON"
    fi
    if [ "$rc" -ne 0 ]; then
        bad=1
        test_result_record FAIL "iteration $i: $DRCL_REASON (client rc=$rc, log $DRCL_LOG)"
        break
    fi
    if [ "$node" = MISSING ]; then
        bad=1
        test_result_record FAIL "iteration $i: decoder node ${DRC_DEV:-?} disappeared"
        break
    fi
    # fd/mmap health of the decoder client itself, sampled at its exit
    if [ -n "$cfd" ] && [ "$cfd" -ge 0 ]; then
        if [ -z "$fd_first" ]; then
            fd_first=$cfd
        elif [ "$cfd" -gt "$fd_first" ]; then
            fd_bad=1
            bad=1
            test_result_record FAIL "iteration $i: decoder client open fds $cfd > $fd_first of iteration 1"
            break
        fi
    fi
    if [ "$i" -eq 1 ]; then
        # warm-up: slab caches fill during the first decode, so the growth
        # limit is measured from the state after iteration 1
        sl0=$(slab)
        log_info "warm-up done: SUnreclaim baseline now ${sl0:-n/a} kB"
    fi
    # keep only the log of the first and the last iteration plus failures
    if [ "$i" -gt 2 ]; then
        rm -f "$OUT_DIR/drc_iter$((i - 1)).log"
    fi
done
done_it=$((i - 1))
if [ "$bad" -eq 1 ]; then
    done_it=$i
fi
if [ "$bad" -eq 0 ]; then
    if [ "$done_it" -ge 1 ]; then
        test_result_record PASS "$done_it iterations of $CODEC $SCENARIO: every change raised an event, matched its reference and frame totals"
    else
        test_result_record SKIP "no iteration ran (duration ${DURATION}s elapsed before the first)"
    fi
fi
sl1=$(slab); mem1=$(memavail)
log_info "end: SUnreclaim_kB=${sl1:-n/a} MemAvailable_kB=${mem1:-n/a} (MemAvailable informational, video buffers are dma/CMA)"
if [ "$fd_bad" -eq 0 ] && [ -n "$fd_first" ]; then
    # Informational only: every iteration is a new client process, so this
    # count cannot reveal a leak that outlives one process or sits in the
    # driver. The FAIL above still catches a client that opens more.
    log_info "[DRC-FD] decoder client open fds at exit: $fd_first in every one of $done_it iterations (informational, no verdict: one client process per iteration)"
fi
if [ -n "$sl0" ] && [ -n "$sl1" ]; then
    if [ $((sl1 - sl0)) -le "$SLAB_GROWTH_KB" ]; then
        test_result_record PASS "SUnreclaim $sl0 -> $sl1 kB (limit +${SLAB_GROWTH_KB} kB)"
    else
        test_result_record FAIL "SUnreclaim grew $sl0 -> $sl1 kB over $done_it iterations, more than $SLAB_GROWTH_KB kB"
    fi
fi
drcl_kmsg_end "$OUT_DIR"
if [ "${TEST_RESULT_PASS_COUNT:-0}" -eq 0 ] && [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
    test_result_finish SKIP "nothing ran: ${TEST_RESULT_FIRST_SKIP:-no iteration}"
fi
test_result_finish
