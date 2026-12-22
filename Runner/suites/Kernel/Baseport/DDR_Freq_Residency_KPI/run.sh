#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure DDR frequency residency from qcom_stats ddr_stats in an idle window
# and in a bounded memory-bandwidth load window, and report the residency
# distribution and residency-weighted average frequency of each window.
# Thresholds apply only when given explicitly.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_ddr_stats.sh"

TESTNAME="DDR_Freq_Residency_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

IDLE_SECONDS=10
LOAD_SECONDS=10
WORKERS=auto
MIN_LOAD_AVG_MHZ=""
MIN_AVG_MHZ_RISE=""
MIN_LOAD_RISE_ANY=0
REQUIRED=0

usage() {
    cat <<EOF
Usage: $0 [options]

  --idle-seconds N       Idle measurement window, 2 to 600 (default $IDLE_SECONDS).
  --load-seconds N       Load measurement window, 2 to 600 (default $LOAD_SECONDS).
  --workers N|auto       Memory bandwidth workers, auto uses the online CPU
                         count (default $WORKERS).
  --min-load-avg-mhz N   FAIL when the load window average DDR frequency is
                         below N MHz (default: not enforced).
  --min-avg-mhz-rise N   FAIL when the load window average is less than N MHz
                         above the idle window average (default: not enforced).
  --min-load-rise-any 0|1
                         1 FAILs when the load window has no residency at a
                         DDR frequency above the idle window average, that is
                         DDR did not scale up at all (default $MIN_LOAD_RISE_ANY).
  --required 0|1         1 reports FAIL instead of SKIP when the target has no
                         DDR statistics interface (default $REQUIRED).
EOF
}

uint_opt() {
    case "$2" in
        ''|*[!0-9]*) test_result_finish FAIL "$1 must be a non-negative integer, got '$2'" ;;
    esac
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --idle-seconds|--load-seconds|--workers|--min-load-avg-mhz|--min-avg-mhz-rise|--min-load-rise-any|--required)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --idle-seconds) IDLE_SECONDS=$2 ;;
                --load-seconds) LOAD_SECONDS=$2 ;;
                --workers) WORKERS=$2 ;;
                --min-load-avg-mhz) MIN_LOAD_AVG_MHZ=$2 ;;
                --min-avg-mhz-rise) MIN_AVG_MHZ_RISE=$2 ;;
                --min-load-rise-any) MIN_LOAD_RISE_ANY=$2 ;;
                --required) REQUIRED=$2 ;;
            esac
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
uint_opt --idle-seconds "$IDLE_SECONDS"
uint_opt --load-seconds "$LOAD_SECONDS"
for win in "$IDLE_SECONDS" "$LOAD_SECONDS"; do
    if [ "$win" -lt 2 ] || [ "$win" -gt 600 ]; then
        test_result_finish FAIL "Measurement windows must be from 2 to 600 seconds, got $win"
    fi
done
[ -z "$MIN_LOAD_AVG_MHZ" ] || uint_opt --min-load-avg-mhz "$MIN_LOAD_AVG_MHZ"
[ -z "$MIN_AVG_MHZ_RISE" ] || uint_opt --min-avg-mhz-rise "$MIN_AVG_MHZ_RISE"
case "$REQUIRED" in
    0|1) ;;
    *) test_result_finish FAIL "--required must be 0 or 1, got '$REQUIRED'" ;;
esac
case "$MIN_LOAD_RISE_ANY" in
    0|1) ;;
    *) test_result_finish FAIL "--min-load-rise-any must be 0 or 1, got '$MIN_LOAD_RISE_ANY'" ;;
esac
if [ "$WORKERS" = auto ]; then
    WORKERS=$(online_cpu_count)
else
    uint_opt --workers "$WORKERS"
    if [ "$WORKERS" -lt 1 ] || [ "$WORKERS" -gt 64 ]; then
        test_result_finish FAIL "--workers must be auto or 1 to 64, got $WORKERS"
    fi
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr cat cut grep date sleep dd head sort; then
    test_result_finish SKIP "Image-provided utilities for the DDR residency KPI are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

# cleanup
# Stop load workers, then undo debugfs mount or qcom_stats module load.
cleanup() {
    ddr_stats_load_stop
    if ! ddr_stats_release; then
        log_fail "Could not undo the debugfs mount or qcom_stats module load done by this test"
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "DDR residency KPI interrupted"' HUP INT TERM

ddr_stats_locate "$OUT_DIR"
case $? in
    0) ;;
    2)
        if [ "$REQUIRED" -eq 1 ]; then
            test_result_finish FAIL "$DDR_STATS_REASON"
        fi
        test_result_finish SKIP "$DDR_STATS_REASON"
        ;;
    *)
        test_result_finish FAIL "$DDR_STATS_REASON"
        ;;
esac
log_info "DDR stats interface: $DDR_STATS_FILE"

ddr_stats_parse "$DDR_STATS_FILE" "$OUT_DIR/idle-start.txt" "$OUT_DIR/malformed.txt" ||
    test_result_finish FAIL "$DDR_STATS_REASON"
if ! awk '$1 == "freq" { found = 1 } END { exit !found }' "$OUT_DIR/idle-start.txt"; then
    test_result_finish SKIP "ddr_stats has no DDR frequency entry: the always-on processor firmware publishes only DDR LPM statistics, so frequency residency cannot be measured"
fi
sleep "$IDLE_SECONDS"
ddr_stats_parse "$DDR_STATS_FILE" "$OUT_DIR/idle-end.txt" "$OUT_DIR/malformed.txt" ||
    test_result_finish FAIL "$DDR_STATS_REASON"
ddr_stats_compare "$OUT_DIR/idle-start.txt" "$OUT_DIR/idle-end.txt" "$OUT_DIR/idle-delta.txt" ||
    test_result_finish FAIL "DDR stats went backwards in the idle window: $DDR_STATS_REASON"
idle_ticks=$DDR_STATS_FREQ_TICKS
idle_bound=sample
load_bound=sample
[ "$DDR_STATS_FREQSYNC" -ne 1 ] || { idle_bound=freqsync; load_bound=freqsync; }

log_info "Starting $WORKERS memory bandwidth workers for ${LOAD_SECONDS}s"
if [ "$idle_ticks" -le 0 ] && [ "$DDR_STATS_FREQSYNC" -ne 1 ]; then
    # Without freqsync the always-on processor publishes residency when DDR
    # changes frequency. The load raises it, so the first publication under
    # load closes the idle window and opens the load window.
    ddr_stats_icc_ddr_votes "$OUT_DIR/icc-ddr-idle.txt" || true
    ddr_stats_load_start "$LOAD_SECONDS" "$WORKERS" "$OUT_DIR"
    sleep 1
    ddr_stats_icc_ddr_votes "$OUT_DIR/icc-ddr-load.txt" || true
    ddr_stats_wait_advance "$DDR_STATS_FILE" "$OUT_DIR/idle-start.txt" "$OUT_DIR/idle-end.txt" \
        "$((LOAD_SECONDS - 1))" "$OUT_DIR/malformed.txt"
    case $? in
        0) ;;
        1)
            ddr_stats_load_wait || true
            note=$(ddr_stats_vote_note "$OUT_DIR/icc-ddr-idle.txt" "$OUT_DIR/icc-ddr-load.txt")
            # Stale residency is a DT integration gap when the node could
            # reference an existing AOSS QMP, otherwise the KPI is unavailable.
            verdict=SKIP
            [ "$DDR_STATS_QMP_MISSING" -eq 1 ] && verdict=FAIL
            test_result_finish "$verdict" "DDR frequency residency was not published in the ${IDLE_SECONDS}s idle window or in $((DDR_STATS_WAITED + 1))s of memory load, so the KPI cannot be measured${note:+; $note}; $DDR_STATS_QMP_HINT"
            ;;
        *) test_result_finish FAIL "$DDR_STATS_REASON" ;;
    esac
    log_info "Residency published ${DDR_STATS_WAITED}s into the load, using it as the idle and load window boundary"
    ddr_stats_compare "$OUT_DIR/idle-start.txt" "$OUT_DIR/idle-end.txt" "$OUT_DIR/idle-delta.txt" ||
        test_result_finish FAIL "DDR stats went backwards in the idle window: $DDR_STATS_REASON"
    idle_ticks=$DDR_STATS_FREQ_TICKS
    idle_bound=publication
    cp "$OUT_DIR/idle-end.txt" "$OUT_DIR/load-start.txt" ||
        test_result_finish FAIL "Cannot write $OUT_DIR/load-start.txt"
else
    ddr_stats_parse "$DDR_STATS_FILE" "$OUT_DIR/load-start.txt" "$OUT_DIR/malformed.txt" ||
        test_result_finish FAIL "$DDR_STATS_REASON"
    ddr_stats_load_start "$LOAD_SECONDS" "$WORKERS" "$OUT_DIR"
fi
ddr_stats_load_wait ||
    test_result_finish FAIL "A memory bandwidth worker failed, see $OUT_DIR/load-worker-*.log"
ddr_stats_parse "$DDR_STATS_FILE" "$OUT_DIR/load-end.txt" "$OUT_DIR/malformed.txt" ||
    test_result_finish FAIL "$DDR_STATS_REASON"
if [ "$DDR_STATS_FREQSYNC" -ne 1 ]; then
    # DDR drops back once the load stops; that publication carries the
    # residency of the loaded period.
    cp "$OUT_DIR/load-end.txt" "$OUT_DIR/load-stop.txt" ||
        test_result_finish FAIL "Cannot write $OUT_DIR/load-stop.txt"
    ddr_stats_wait_advance "$DDR_STATS_FILE" "$OUT_DIR/load-stop.txt" "$OUT_DIR/load-end.txt" \
        10 "$OUT_DIR/malformed.txt"
    case $? in
        0)
            load_bound=publication
            log_info "Residency published ${DDR_STATS_WAITED}s after the load stopped, using it as the load window end"
            ;;
        1) log_info "No residency publication within ${DDR_STATS_WAITED}s after the load stopped" ;;
        *) test_result_finish FAIL "$DDR_STATS_REASON" ;;
    esac
fi
ddr_stats_compare "$OUT_DIR/load-start.txt" "$OUT_DIR/load-end.txt" "$OUT_DIR/load-delta.txt" ||
    test_result_finish FAIL "DDR stats went backwards in the load window: $DDR_STATS_REASON"
load_ticks=$DDR_STATS_FREQ_TICKS

if [ "$idle_ticks" -le 0 ] && [ "$load_ticks" -le 0 ]; then
    stalled="in either window"
elif [ "$idle_ticks" -le 0 ]; then
    stalled="in the idle window"
else
    stalled="in the load window"
fi
if { [ "$idle_ticks" -le 0 ] || [ "$load_ticks" -le 0 ]; } && [ "$DDR_STATS_FREQSYNC" -ne 1 ]; then
    verdict=SKIP
    [ "$DDR_STATS_QMP_MISSING" -eq 1 ] && verdict=FAIL
    test_result_finish "$verdict" "DDR frequency residency was not published $stalled (idle=$idle_ticks load=$load_ticks ticks) and reads cannot request a freqsync, so the KPI cannot be measured; $DDR_STATS_QMP_HINT"
fi
if [ "$idle_ticks" -le 0 ] || [ "$load_ticks" -le 0 ]; then
    test_result_finish FAIL "DDR frequency residency did not advance $stalled (idle=$idle_ticks load=$load_ticks ticks), the DDR residency KPI cannot be measured"
fi

idle_avg=$(ddr_stats_avg_mhz "$OUT_DIR/idle-delta.txt")
load_avg=$(ddr_stats_avg_mhz "$OUT_DIR/load-delta.txt")
idle_table=$(ddr_stats_residency_table "$OUT_DIR/idle-delta.txt")
load_table=$(ddr_stats_residency_table "$OUT_DIR/load-delta.txt")
{
    printf 'window\tseconds\tboundaries\tresidency_ticks\tavg_mhz\tdistribution\n'
    printf 'idle\t%s\t%s\t%s\t%s\t%s\n' "$IDLE_SECONDS" "$idle_bound" "$idle_ticks" "$idle_avg" "$idle_table"
    printf 'load\t%s\t%s\t%s\t%s\t%s\n' "$LOAD_SECONDS" "$load_bound" "$load_ticks" "$load_avg" "$load_table"
} >"$OUT_DIR/kpi.tsv"
if [ "$DDR_STATS_FREQSYNC" -ne 1 ]; then
    log_warn "No qcom,qmp freqsync (idle window bounded by $idle_bound, load window by $load_bound): residency follows the always-on processor's publications and may include time from an adjacent window"
fi
log_info "Idle window: average ${idle_avg} MHz, $idle_table"
log_info "Load window ($WORKERS workers): average ${load_avg} MHz, $load_table"
test_result_record PASS "DDR residency measured: idle average ${idle_avg} MHz, load average ${load_avg} MHz"

if [ -n "$MIN_LOAD_AVG_MHZ" ]; then
    if [ "$load_avg" -lt "$MIN_LOAD_AVG_MHZ" ]; then
        test_result_record FAIL "Load window average DDR frequency ${load_avg} MHz is below the required $MIN_LOAD_AVG_MHZ MHz"
    else
        test_result_record PASS "Load window average DDR frequency ${load_avg} MHz meets $MIN_LOAD_AVG_MHZ MHz"
    fi
fi
if [ -n "$MIN_AVG_MHZ_RISE" ]; then
    rise=$((load_avg - idle_avg))
    if [ "$rise" -lt "$MIN_AVG_MHZ_RISE" ]; then
        test_result_record FAIL "DDR average frequency rose by ${rise} MHz under load, less than the required $MIN_AVG_MHZ_RISE MHz"
    else
        test_result_record PASS "DDR average frequency rose by ${rise} MHz under load (required $MIN_AVG_MHZ_RISE MHz)"
    fi
fi
# Unlike the average rise, this is not diluted by low-frequency time in the
# load window: it asks only whether DDR scaled above its idle level at all.
if [ "$MIN_LOAD_RISE_ANY" -eq 1 ]; then
    above=$(ddr_stats_ticks_above "$OUT_DIR/load-delta.txt" "$idle_avg")
    if [ "$above" -gt 0 ]; then
        share=$(awk -v a="$above" -v t="$load_ticks" 'BEGIN { printf "%.1f", 100 * a / t }')
        test_result_record PASS "DDR spent ${share}% of the load window above the idle average ${idle_avg} MHz"
    else
        test_result_record FAIL "DDR never ran above the idle average ${idle_avg} MHz under load (load average ${load_avg} MHz, $load_table), it did not scale for memory bandwidth"
    fi
fi

test_result_finish
