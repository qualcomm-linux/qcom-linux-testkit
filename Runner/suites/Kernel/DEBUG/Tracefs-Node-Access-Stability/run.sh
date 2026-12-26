#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeated concurrent tracefs read rounds: every iteration must finish
# cleanly, with no system-wide file handle growth, no steady SUnreclaim growth,
# tracer state unchanged and no tracing-attributed kernel fault. Debug build
# validation.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_tracefs.sh"

TESTNAME="Tracefs-Node-Access-Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

TRACEFS=""
READ_TIMEOUT=30
MAX_SECONDS=540
READERS=""
ITERATIONS=3
SLAB_GROWTH_KB=8192
FD_GROWTH=64
MAX_FILES=1500

usage() {
    cat <<EOF2
Usage: $0 [--tracefs DIR] [--iterations N] [--readers N] [--read-timeout SEC] [--slab-growth-kb KB] [--fd-growth N] [--max-files N] [--max-seconds SEC] [--help]
EOF2
}

need_value() {
    [ "$2" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --tracefs) need_value "$1" "$#"; TRACEFS=$2; shift 2 ;;
        --read-timeout) need_value "$1" "$#"; READ_TIMEOUT=$2; shift 2 ;;
        --readers) need_value "$1" "$#"; READERS=$2; shift 2 ;;
        --max-seconds) need_value "$1" "$#"; MAX_SECONDS=$2; shift 2 ;;
        --iterations) need_value "$1" "$#"; ITERATIONS=$2; shift 2 ;;
        --slab-growth-kb) need_value "$1" "$#"; SLAB_GROWTH_KB=$2; shift 2 ;;
        --max-files) need_value "$1" "$#"; MAX_FILES=$2; shift 2 ;;
        --fd-growth) need_value "$1" "$#"; FD_GROWTH=$2; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
case "$ITERATIONS" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--iterations must be a positive number, got '$ITERATIONS'" ;;
esac
case "$READERS" in
    ''|[1-9]*[0-9]|[1-9]) ;;
    *) test_result_finish FAIL "--readers must be a positive number, got '$READERS'" ;;
esac
case "$SLAB_GROWTH_KB" in
    ''|*[!0-9]*) test_result_finish FAIL "--slab-growth-kb must be an unsigned number, got '$SLAB_GROWTH_KB'" ;;
esac
case "$FD_GROWTH" in
    ''|*[!0-9]*) test_result_finish FAIL "--fd-growth must be an unsigned number, got '$FD_GROWTH'" ;;
esac
case "$MAX_FILES" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--max-files must be a positive number, got '$MAX_FILES'" ;;
esac
case "$MAX_SECONDS" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--max-seconds must be a positive number, got '$MAX_SECONDS'" ;;
esac
case "$READ_TIMEOUT" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--read-timeout must be a positive number, got '$READ_TIMEOUT'" ;;
esac

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
tfs_init
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "Tracefs read walk interrupted, see $OUT_DIR"' HUP INT TERM

tfs_locate
tfs_default_readers
tfs_make_list
# Whole-tree walks take 5-13 min on LAVA boards (16k files); each round reads a
# stride sample of at most MAX_FILES files, options/* always kept. The full
# walk is asserted by Tracefs-Node-Access and its Concurrency suite.
FULL_LIST=$LIST
FULL_N=$NFILES
SAMPLE_N=$MAX_FILES
# Build the per-round sample: every STRIDE-th file at offset OFF (options/*
# always kept), so successive rounds read different files.
make_sample() {
    if [ "$FULL_N" -le "$SAMPLE_N" ]; then
        LIST=$FULL_LIST
        NFILES=$FULL_N
        return 0
    fi
    STRIDE=$(( (FULL_N + SAMPLE_N - 1) / SAMPLE_N ))
    OFF=$(( $1 % STRIDE ))
    SAMPLE="$OUT_DIR/files.sample.$1"
    awk -v s="$STRIDE" -v o="$OFF" '/\/options\// || (NR % s) == o' "$FULL_LIST" >"$SAMPLE"
    LIST=$SAMPLE
    NFILES=$(wc -l <"$LIST" | tr -d ' ')
    log_info "Stability sample round $1: every ${STRIDE}th file at offset $OFF plus options, $NFILES of $FULL_N files (LIST=$LIST)"
}
make_sample 0
log_info "tracefs=$TRACEFS readers=$READERS iterations=$ITERATIONS read_timeout=${READ_TIMEOUT}s slab_limit=${SLAB_GROWTH_KB}kB evidence=$OUT_DIR"
KMARK=$(kernel_log_mark) || KMARK=""
STATE0=$(tracer_state)
log_info "Tracer state before: $(printf '%s' "$STATE0" | tr '\n' ' ')"
SERIES="$OUT_DIR/series.txt"
: >"$SERIES"
T0=$(tfs_ticks)
# Warm-up pass, not counted in the trend.
WT0=$(tfs_ticks)
run_readers warm 1
WARM_S=$(( ($(tfs_ticks) - WT0) / 100 ))
log_info "Warm-up walk: $NFILES files took ${WARM_S}s"
# Keep at least two rounds inside the budget: shrink the sample when the warm-up
# says warm-up plus two rounds would not fit.
if [ "$WARM_S" -gt 0 ] && [ $((WARM_S * 3)) -gt "$MAX_SECONDS" ] && [ "$FULL_N" -gt "$SAMPLE_N" ]; then
    NEW_N=$(( SAMPLE_N * MAX_SECONDS / (WARM_S * 3) ))
    [ "$NEW_N" -ge 50 ] || NEW_N=50
    if [ "$NEW_N" -lt "$SAMPLE_N" ]; then
        log_warn "Warm-up ${WARM_S}s too slow for 2 rounds in ${MAX_SECONDS}s: sample reduced $SAMPLE_N -> $NEW_N files"
        SAMPLE_N=$NEW_N
    fi
fi
if [ "$RR_BAD" -ne 0 ]; then
    test_result_record FAIL "Warm-up walk found $RR_BAD hang or unexpected-result findings, see $RD_ROOT/warm-1"
fi
FD0=$(fds_allocated)
FD_PREV=$FD0
FD_LIST=""
FD_STEADY=1
echo "0 $(system_resource_snapshot)" >>"$SERIES"
RAN=0
it=1
while [ "$it" -le "$ITERATIONS" ]; do
    log_info "Iteration $it/$ITERATIONS: $READERS concurrent readers"
    make_sample "$it"
    RT0=$(tfs_ticks)
    run_readers "r$it" "$READERS"
    if [ "$RR_BAD" -eq 0 ]; then
        test_result_record PASS "Iteration $it: $READERS readers finished cleanly"
    else
        test_result_record FAIL "Iteration $it: $RR_BAD hang, incomplete or unexpected-result findings"
    fi
    if [ "$READERS" -gt 1 ]; then
        if [ "$RR_OVERLAP" -eq 1 ]; then
            test_result_record PASS "Iteration $it: reader intervals overlapped"
        elif [ "$RR_OVERLAP" -eq 2 ]; then
            log_warn "Iteration $it: no overlap but the whole walk was under ${TFS_MIN_WALK:-50}/100 s, too short to judge contention (not a failure)"
        else
            test_result_record FAIL "Iteration $it: readers did not overlap in time, the round was sequential (see interval table above)"
        fi
    fi
    FD_NOW=$(fds_allocated)
    FD_LIST="$FD_LIST $FD_NOW"
    case "$FD_NOW:$FD_PREV" in
        *[!0-9:]*|:*|*:) FD_STEADY=0 ;;
        *) if [ "$FD_NOW" -le "$FD_PREV" ]; then FD_STEADY=0; fi ;;
    esac
    FD_PREV=$FD_NOW
    echo "$it $(system_resource_snapshot)" >>"$SERIES"
    RAN=$it
    it=$((it + 1))
    # Bound the definition under the LAVA shell budget: whole walks are slow on
    # many-CPU boards, so stop between rounds once the wall-clock budget is used.
    NOWT=$(tfs_ticks)
    EL=$(( (NOWT - T0) / 100 ))
    RD_LAST=$(( (NOWT - RT0) / 100 ))
    # Stop when the next round (as long as this one) would pass the budget.
    if [ "$it" -le "$ITERATIONS" ] && [ $((EL + RD_LAST)) -ge "$MAX_SECONDS" ]; then
        log_warn "Time budget ${MAX_SECONDS}s used after ${EL}s: stopping after $RAN of $ITERATIONS iterations"
        break
    fi
done
log_info "Completed $RAN of $ITERATIONS iterations"
tfs_tracer_verdict "$STATE0" "the iterations"
FD1=$(fds_allocated)
log_info "System-wide allocated file handles (/proc/sys/fs/file-nr): after warm-up=$FD0 after iterations=$FD1 allowed growth=$FD_GROWTH"
case "$FD0:$FD1" in
    *[!0-9:]*|:*|*:)
        log_warn "File handle count not verified: /proc/sys/fs/file-nr unreadable" ;;
    *)
        # Other components also open files (FF04): a leak must grow after every
        # round and exceed the margin, a one-off rise does not count.
        log_info "allocated file handles after each iteration:$FD_LIST"
        if [ "$RAN" -lt 2 ]; then
            log_warn "File handle trend not judged: only $RAN round completed, one rise cannot show steady growth (values$FD_LIST)"
        elif [ "$FD1" -gt $((FD0 + FD_GROWTH)) ] && [ "$FD_STEADY" -eq 1 ]; then
            test_result_record FAIL "File handles grew after every round $FD0 -> $FD1 (more than $FD_GROWTH) across $RAN rounds of $READERS readers:$FD_LIST"
        else
            test_result_record PASS "No steady file handle growth: system-wide allocated $FD0 -> $FD1 (margin +$FD_GROWTH, steady=$FD_STEADY)"
        fi ;;
esac
log_info "sunreclaim_kb per iteration: $(system_resource_series_field "$SERIES" sunreclaim_kb)"
log_info "mem_available_kb per iteration (informational): $(system_resource_series_field "$SERIES" mem_available_kb)"
srt_msg=$(system_resource_trend_growth sunreclaim_kb "$SERIES" "$SLAB_GROWTH_KB" iteration)
srt_rc=$?
case "$srt_rc" in
    0) test_result_record PASS "Unreclaimable slab shows no steady growth: $srt_msg" ;;
    1) test_result_record FAIL "Unreclaimable slab grows steadily by more than ${SLAB_GROWTH_KB} kB: $srt_msg" ;;
    *) log_warn "Slab trend not verified (rc=$srt_rc): too few samples or invalid limit" ;;
esac
if [ "$RAN" -lt "$ITERATIONS" ]; then
    TFS_SKIP_REASON="Time budget ${MAX_SECONDS}s used: only $RAN of $ITERATIONS iterations ran, warm-up ${WARM_S}s, last round ${RD_LAST:-?}s, sample ${NFILES} of ${FULL_N} files, stability not fully covered (raise --max-seconds or lower --readers)"
    export TFS_SKIP_REASON
fi
tfs_kernel_check "$KMARK"
