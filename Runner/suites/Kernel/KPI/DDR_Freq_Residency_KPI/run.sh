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
                         1 FAILs when DDR did not scale up under load: the load
                         window must spend more than twice the idle share, and
                         at least 10%, of its residency above the idle 90th
                         percentile frequency, or have its median at the
                         highest frequency ddr_stats lists while the idle
                         median is below it, or, when the idle 90th
                         percentile is that frequency, spend more than twice
                         the idle share of its residency above the idle
                         median, or at that frequency. Also FAILs when
                         ddr_stats lists one frequency. SKIPs when the idle
                         median is already at the highest listed frequency
                         (default $MIN_LOAD_RISE_ANY).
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

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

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
# Stop load workers, restore the CPUFreq limits the idle window capped and
# undo debugfs mount or qcom_stats module load, attempting both even when
# one fails. Returns 1, with a FAIL result, when either could not be undone.
cleanup() {
    cleanup_rc=0
    memory_load_workers_stop >/dev/null 2>&1 || true
    if ! cpufreq_policies_restore_max "$CAP_STATE"; then
        log_fail "Could not restore the CPUFreq scaling_max_freq limits recorded in $CAP_STATE"
        cleanup_rc=1
    fi
    if ! ddr_stats_release; then
        log_fail "Could not undo the debugfs mount or qcom_stats module load done by this test"
        cleanup_rc=1
    fi
    [ "$cleanup_rc" -eq 0 ] || printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    return "$cleanup_rc"
}
CAP_STATE="$OUT_DIR/cpufreq_caps.txt"
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "DDR residency KPI interrupted"' HUP INT TERM

LOG_MARK=$(kernel_log_mark || printf '0\n')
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

# The CPU OPPs carry a DDR bandwidth vote, which at the highest CPU
# frequencies can already ask for the top DDR level (iq-8275 votes 12787200
# kBps on ebi idle, 2726400 with CPUFreq at its minimum). Take the idle window
# at the lowest CPU OPPs so it starts from a defined DDR vote.
idle_cpufreq="current CPU frequencies"
if cpufreq_policies_cap_min "$CAP_STATE"; then
    idle_cpufreq="CPUFreq capped at cpuinfo_min_freq"
    sleep 2
    log_info "CPUFreq capped at cpuinfo_min_freq for the idle window: $(for p in /sys/devices/system/cpu/cpufreq/policy[0-9]*; do printf '%s=%s ' "${p##*/}" "$(read_first_line "$p/scaling_cur_freq")"; done)"
else
    cap_rc=$?
    cpufreq_policies_restore_max "$CAP_STATE" ||
        test_result_finish FAIL "CPUFreq limits could not be capped for the idle window and the original scaling_max_freq could not be restored, see $CAP_STATE"
    if [ "$cap_rc" -eq 2 ]; then
        log_info "No CPUFreq policy, the idle window uses the current CPU frequencies"
    else
        log_warn "CPUFreq limits could not be capped, the idle window uses the current CPU frequencies"
    fi
fi

ddr_stats_parse "$DDR_STATS_FILE" "$OUT_DIR/idle-start.txt" "$OUT_DIR/malformed.txt" ||
    test_result_finish FAIL "$DDR_STATS_REASON"
if ! awk '$1 == "freq" { found = 1 } END { exit !found }' "$OUT_DIR/idle-start.txt"; then
    test_result_finish SKIP "ddr_stats has no DDR frequency entry: the always-on processor firmware publishes only DDR LPM statistics, so frequency residency cannot be measured"
fi
: >"$OUT_DIR/icc-ddr-idle-samples.txt"
: >"$OUT_DIR/icc-ddr-load-samples.txt"
ddr_stats_icc_ddr_votes_sample_until "$OUT_DIR/icc-ddr-idle-samples.txt" "$(($(get_monotonic_seconds) + IDLE_SECONDS))"
ddr_stats_parse "$DDR_STATS_FILE" "$OUT_DIR/idle-end.txt" "$OUT_DIR/malformed.txt" ||
    test_result_finish FAIL "$DDR_STATS_REASON"
ddr_stats_compare "$OUT_DIR/idle-start.txt" "$OUT_DIR/idle-end.txt" "$OUT_DIR/idle-delta.txt" ||
    test_result_finish FAIL "DDR stats went backwards in the idle window: $DDR_STATS_REASON"
idle_ticks=$DDR_STATS_FREQ_TICKS
ddr_stats_icc_ddr_votes_median "$OUT_DIR/icc-ddr-idle-samples.txt" "$OUT_DIR/icc-ddr-idle.txt" || true
idle_snapshots=$DDR_STATS_ICC_SNAPSHOTS
log_info "Idle DDR vote (median of $idle_snapshots snapshots, $idle_cpufreq; node avg peak, kBps): $(tr '\n' ' ' <"$OUT_DIR/icc-ddr-idle.txt")"
# The load runs at the original CPU limits.
cpufreq_policies_restore_max "$CAP_STATE" ||
    test_result_finish FAIL "The original CPUFreq scaling_max_freq limits could not be restored after the idle window, so the load window would run capped, see $CAP_STATE"
idle_bound=sample
load_bound=sample
[ "$DDR_STATS_FREQSYNC" -ne 1 ] || { idle_bound=freqsync; load_bound=freqsync; }

load_size=$(memory_load_size_mib "$WORKERS" 64) || load_size=16
if [ "$idle_ticks" -le 0 ] && [ "$DDR_STATS_FREQSYNC" -ne 1 ]; then
    # Without freqsync the always-on processor publishes residency when DDR
    # changes frequency. The load raises it, so the first publication under
    # load closes the idle window and opens the load window.
    load_end=$(($(get_monotonic_seconds) + LOAD_SECONDS))
    memory_load_workers_start bandwidth "$LOAD_SECONDS" "$WORKERS" "$load_size" "$OUT_DIR" ||
        test_result_finish FAIL "Could not start the memory load workers (bw_mem or dd)"
    log_info "Load: $WORKERS worker(s) of $MEMORY_LOAD_TOOL on ${load_size} MiB buffers for ${LOAD_SECONDS}s"
    ddr_stats_wait_advance "$DDR_STATS_FILE" "$OUT_DIR/idle-start.txt" "$OUT_DIR/idle-end.txt" \
        "$LOAD_SECONDS" "$OUT_DIR/malformed.txt" "$OUT_DIR/icc-ddr-load-samples.txt"
    case $? in
        0) ;;
        1)
            memory_load_workers_stop ||
                test_result_finish FAIL "$MEMORY_LOAD_FAILED of $WORKERS memory load worker(s) of $MEMORY_LOAD_TOOL failed, so no publication under load was expected, see $OUT_DIR/memory-load-*.log"
            ddr_stats_icc_ddr_votes_median "$OUT_DIR/icc-ddr-load-samples.txt" "$OUT_DIR/icc-ddr-load.txt" || true
            note=$(ddr_stats_vote_note "$OUT_DIR/icc-ddr-idle.txt" "$OUT_DIR/icc-ddr-load.txt" \
                "medians of $idle_snapshots idle and $DDR_STATS_ICC_SNAPSHOTS load snapshots")
            # Stale residency is a DT integration gap when the node could
            # reference an existing AOSS QMP, otherwise the KPI is unavailable.
            verdict=SKIP
            [ "$DDR_STATS_QMP_MISSING" -eq 1 ] && verdict=FAIL
            test_result_finish "$verdict" "DDR frequency residency was not published in the ${IDLE_SECONDS}s idle window or in ${DDR_STATS_WAITED}s of memory load, so the KPI cannot be measured${note:+; $note}; $DDR_STATS_QMP_HINT"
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
    load_end=$(($(get_monotonic_seconds) + LOAD_SECONDS))
    memory_load_workers_start bandwidth "$LOAD_SECONDS" "$WORKERS" "$load_size" "$OUT_DIR" ||
        test_result_finish FAIL "Could not start the memory load workers (bw_mem or dd)"
    log_info "Load: $WORKERS worker(s) of $MEMORY_LOAD_TOOL on ${load_size} MiB buffers for ${LOAD_SECONDS}s"
    # The first second lets the votes follow the load.
    sleep 1
fi
# Sample the DDR vote once a second over the rest of the load window. The
# workers end at their deadline, stop them once the window is over.
ddr_stats_icc_ddr_votes_sample_until "$OUT_DIR/icc-ddr-load-samples.txt" "$load_end"
memory_load_workers_stop ||
    test_result_finish FAIL "$MEMORY_LOAD_FAILED of $WORKERS memory load worker(s) of $MEMORY_LOAD_TOOL failed, so the load window did not carry the intended load: $(tail -q -n 1 "$OUT_DIR"/memory-load-*.log 2>/dev/null | sort -u | head -n 2 | tr '\n' ' ')"
ddr_stats_icc_ddr_votes_median "$OUT_DIR/icc-ddr-load-samples.txt" "$OUT_DIR/icc-ddr-load.txt" || true
load_snapshots=$DDR_STATS_ICC_SNAPSHOTS
log_info "Load DDR vote (median of $load_snapshots snapshots; node avg peak, kBps): $(tr '\n' ' ' <"$OUT_DIR/icc-ddr-load.txt")"
if [ -s "$OUT_DIR/icc-ddr-idle.txt" ] && [ -s "$OUT_DIR/icc-ddr-load.txt" ]; then
    votes="DDR vote medians (node avg peak, kBps): idle $(tr '\n' ' ' <"$OUT_DIR/icc-ddr-idle.txt")over $idle_snapshots snapshots with $idle_cpufreq, load $(tr '\n' ' ' <"$OUT_DIR/icc-ddr-load.txt")over $load_snapshots snapshots"
else
    votes="the interconnect DDR vote is unknown: ${DDR_STATS_ICC_REASON:-no ebi vote was sampled}"
fi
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
log_info "Idle window ($idle_cpufreq): average ${idle_avg} MHz, $idle_table"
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
# load window: it asks whether DDR left its usual idle level under load more
# than idle excursions do, held the top level for most of the load window,
# or, when idle already touches the top, spent more than twice the idle share
# above the idle median or at the top (ddr_stats_load_rise). A DDR whose
# idle median is already at its highest listed frequency cannot scale higher,
# which is a SKIP, not a failure; a DDR that lists a single frequency has
# never scaled, which is a FAIL.
if [ "$MIN_LOAD_RISE_ANY" -eq 1 ]; then
    if rise=$(ddr_stats_load_rise "$OUT_DIR/idle-delta.txt" "$OUT_DIR/load-delta.txt" "$OUT_DIR/load-end.txt"); then
        # shellcheck disable=SC2086 # One word per field of the verdict line.
        set -- $rise
        log_info "DDR scaling: $1, ${10} listed frequencies up to $2 MHz, idle median $3 MHz, idle p90 $4 MHz, above the idle p90 $5% idle and $6% load, load median $7 MHz, at the top $8% idle and $9% load, above the idle median ${11}% idle and ${12}% load"
        case "$1" in
            single)
                test_result_record FAIL "ddr_stats lists only $2 MHz: DDR has not changed frequency since boot (frequencies never used are not listed) and did not scale under load (idle: $idle_table; load: $load_table); $votes"
                ;;
            at-top)
                test_result_record SKIP "DDR spent $8% of the idle window ($idle_cpufreq) at $2 MHz, the highest of the ${10} frequencies ddr_stats lists (frequencies never used since boot are not listed), so its idle median was already at the top and it could not scale up under load (idle: $idle_table; load: $load_table); $votes"
                ;;
            raised)
                test_result_record PASS "DDR scaled up under load: $6% of the load window above $4 MHz, the frequency idle stays at or below 90% of the time, against $5% while idle; load median $7 MHz against idle median $3 MHz; ${12}% of the load window above the idle median against ${11}% while idle; $9% of the load window at the highest listed $2 MHz against $8% while idle"
                ;;
            *)
                test_result_record FAIL "DDR did not scale up for memory bandwidth: $6% of the load window above $4 MHz against $5% while idle (a rise needs more than twice the idle share and at least 10%), load median $7 MHz below the highest listed $2 MHz, ${12}% of the load window above the idle median $3 MHz against ${11}% while idle, $9% of the load window at $2 MHz against $8% while idle (when the idle p90 is $2 MHz, a rise needs more than twice the idle share above the idle median or at $2 MHz; $idle_cpufreq; idle: $idle_table; load average ${load_avg} MHz, $load_table); $votes"
                ;;
        esac
    else
        test_result_record FAIL "DDR scaling could not be classified from $OUT_DIR/idle-delta.txt and $OUT_DIR/load-delta.txt"
    fi
fi

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if ddr_stats_kernel_errors "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log"; then
        test_result_record FAIL "Kernel logged qcom_stats or QMP errors during the KPI: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, qcom_stats messages during the KPI were not checked"
fi

test_result_finish
