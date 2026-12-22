#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the Qualcomm DDR statistics interface: qcom_stats is bound to the
# qcom,rpmh-stats node, ddr_stats is well-formed, its LPM and frequency
# counters never go backwards, and frequency residency advances by no more
# than the elapsed time.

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

TESTNAME="DDR_Stats_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

INTERVAL=5
REQUIRED=0

usage() {
    cat <<EOF
Usage: $0 [--interval-seconds N] [--required 0|1] [--help]

  --interval-seconds  Time between the two ddr_stats samples, 2 to 600
                      (default $INTERVAL).
  --required          1 reports FAIL instead of SKIP when the target has no
                      DDR statistics interface (default $REQUIRED).
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --interval-seconds)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--interval-seconds needs a value"
            INTERVAL=$2
            shift 2
            ;;
        --required)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--required needs a value"
            REQUIRED=$2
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
case "$INTERVAL" in
    ''|*[!0-9]*) test_result_finish FAIL "--interval-seconds must be an integer from 2 to 600, got '$INTERVAL'" ;;
esac
if [ "$INTERVAL" -lt 2 ] || [ "$INTERVAL" -gt 600 ]; then
    test_result_finish FAIL "--interval-seconds must be from 2 to 600, got $INTERVAL"
fi
case "$REQUIRED" in
    0|1) ;;
    *) test_result_finish FAIL "--required must be 0 or 1, got '$REQUIRED'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr cat cut grep date sleep dd head sort; then
    test_result_finish SKIP "Image-provided utilities for DDR stats validation are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

# cleanup
# Stop load workers, then remove a debugfs mount or qcom_stats module the
# test added.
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
trap 'test_result_finish FAIL "DDR stats validation interrupted"' HUP INT TERM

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

if ! ddr_stats_parse "$DDR_STATS_FILE" "$OUT_DIR/sample-1.txt" "$OUT_DIR/malformed-1.txt"; then
    test_result_finish FAIL "$DDR_STATS_REASON"
fi
start_s=$(get_monotonic_seconds)
sleep_before_count=""
sleep_before_dur=""
if [ -r "$DDR_STATS_DIR/ddr" ]; then
    cat "$DDR_STATS_DIR/ddr" >"$OUT_DIR/sleep-ddr-1.txt" 2>/dev/null || true
    sleep_before_count=$(qcom_sleep_stat_field "$OUT_DIR/sleep-ddr-1.txt" Count || true)
    sleep_before_dur=$(qcom_sleep_stat_field "$OUT_DIR/sleep-ddr-1.txt" "Accumulated Duration" || true)
fi
log_info "Sample 1 $(awk '{ n[$1]++ } END { printf "lpm=%d freq=%d", n["lpm"], n["freq"] }' "$OUT_DIR/sample-1.txt")"

sleep "$INTERVAL"

if ! ddr_stats_parse "$DDR_STATS_FILE" "$OUT_DIR/sample-2.txt" "$OUT_DIR/malformed-2.txt"; then
    test_result_finish FAIL "$DDR_STATS_REASON"
fi
end_s=$(get_monotonic_seconds)
elapsed=$((end_s - start_s))
test_result_record PASS "ddr_stats read twice with well-formed LPM and frequency entries"

lpm_entries=$(awk '$1 == "lpm"' "$OUT_DIR/sample-2.txt" | wc -l | tr -d ' ')
freq_entries=$(awk '$1 == "freq"' "$OUT_DIR/sample-2.txt" | wc -l | tr -d ' ')
log_info "Sample 2 lpm=$lpm_entries freq=$freq_entries elapsed=${elapsed}s"

if ddr_stats_compare "$OUT_DIR/sample-1.txt" "$OUT_DIR/sample-2.txt" "$OUT_DIR/delta.txt"; then
    test_result_record PASS "No DDR LPM or frequency counter decreased or disappeared over ${elapsed}s"
else
    test_result_record FAIL "DDR stats went backwards: $DDR_STATS_REASON"
fi

if [ "$freq_entries" -eq 0 ]; then
    test_result_record SKIP "ddr_stats lists $lpm_entries DDR LPM entries and no DDR frequency entry: the always-on processor firmware does not publish frequency statistics, so frequency residency cannot be checked"
elif [ "$DDR_STATS_FREQ_TICKS" -le 0 ] && [ "$DDR_STATS_FREQSYNC" -ne 1 ]; then
    # Without freqsync, residency is published when DDR changes frequency, so
    # change it with a short memory load and wait for the publication.
    burst_workers=$(online_cpu_count)
    log_info "No residency published over ${elapsed}s, running a 5s memory load with $burst_workers workers"
    ddr_stats_icc_ddr_votes "$OUT_DIR/icc-ddr-idle.txt" || true
    ddr_stats_load_start 5 "$burst_workers" "$OUT_DIR"
    sleep 1
    ddr_stats_icc_ddr_votes "$OUT_DIR/icc-ddr-load.txt" || true
    ddr_stats_wait_advance "$DDR_STATS_FILE" "$OUT_DIR/sample-2.txt" "$OUT_DIR/sample-3.txt" 14 \
        "$OUT_DIR/malformed-3.txt"
    burst_rc=$?
    ddr_stats_load_stop
    case "$burst_rc" in
        0)
            if ddr_stats_compare "$OUT_DIR/sample-2.txt" "$OUT_DIR/sample-3.txt" "$OUT_DIR/delta-burst.txt"; then
                table=$(ddr_stats_residency_table "$OUT_DIR/delta-burst.txt")
                test_result_record PASS "DDR frequency residency was published ${DDR_STATS_WAITED}s into a memory load that changed the DDR frequency, advancing by $DDR_STATS_FREQ_TICKS ticks: $table"
            else
                test_result_record FAIL "DDR stats went backwards across the memory load: $DDR_STATS_REASON"
            fi
            ;;
        1)
            note=$(ddr_stats_vote_note "$OUT_DIR/icc-ddr-idle.txt" "$OUT_DIR/icc-ddr-load.txt")
            verdict=SKIP
            [ "$DDR_STATS_QMP_MISSING" -eq 1 ] && verdict=FAIL
            test_result_record "$verdict" "DDR frequency residency was not published over ${elapsed}s or within $((DDR_STATS_WAITED + 1))s of a memory load, so the durations cannot be asserted${note:+; $note}; $DDR_STATS_QMP_HINT"
            ;;
        *)
            test_result_record FAIL "$DDR_STATS_REASON"
            ;;
    esac
elif [ "$DDR_STATS_FREQ_TICKS" -le 0 ]; then
    test_result_record FAIL "DDR frequency residency did not advance over ${elapsed}s, the always-on processor did not update the durations"
else
    table=$(ddr_stats_residency_table "$OUT_DIR/delta.txt")
    test_result_record PASS "DDR frequency residency advanced by $DDR_STATS_FREQ_TICKS ticks: $table"
    if [ "$DDR_STATS_FREQSYNC" -ne 1 ]; then
        test_result_record SKIP "Residency was not compared with the ${elapsed}s interval: without qcom,qmp freqsync the first sample may be stale, so the delta can include time before the interval"
    elif timer_hz=$(arch_timer_rate_hz); then
        # Sampling is bracketed by whole-second timestamps, allow one second.
        max_ticks=$(((elapsed + 1) * timer_hz))
        coverage=$(awk -v t="$DDR_STATS_FREQ_TICKS" -v e="$elapsed" -v h="$timer_hz" 'BEGIN { if (e > 0) printf "%.0f", 100 * t / (e * h); else print "n/a" }')
        log_info "Residency covers ${coverage}% of the ${elapsed}s interval at ${timer_hz}Hz"
        if [ "$DDR_STATS_FREQ_TICKS" -gt "$max_ticks" ]; then
            test_result_record FAIL "DDR frequency residency ($DDR_STATS_FREQ_TICKS ticks) exceeds the elapsed time ($elapsed s at $timer_hz Hz)"
        else
            test_result_record PASS "DDR frequency residency is within the elapsed time (${coverage}% of ${elapsed}s)"
        fi
    else
        test_result_record SKIP "Residency was not compared with the ${elapsed}s interval: the Arm timer rate is neither in the arm,armv8-timer DT node nor in the kernel log"
    fi
fi

if [ -n "$sleep_before_count" ] && [ -n "$sleep_before_dur" ] && [ -r "$DDR_STATS_DIR/ddr" ]; then
    cat "$DDR_STATS_DIR/ddr" >"$OUT_DIR/sleep-ddr-2.txt" 2>/dev/null || true
    sleep_after_count=$(qcom_sleep_stat_field "$OUT_DIR/sleep-ddr-2.txt" Count || printf 'unreadable\n')
    sleep_after_dur=$(qcom_sleep_stat_field "$OUT_DIR/sleep-ddr-2.txt" "Accumulated Duration" || printf 'unreadable\n')
    case "$sleep_after_count$sleep_after_dur" in
        *[!0-9]*)
            test_result_record FAIL "qcom_stats/ddr sleep stats became unreadable (Count=$sleep_after_count Accumulated=$sleep_after_dur)"
            ;;
        *)
            if [ "$sleep_after_count" -lt "$sleep_before_count" ] || [ "$sleep_after_dur" -lt "$sleep_before_dur" ]; then
                test_result_record FAIL "qcom_stats/ddr sleep stats went backwards (Count $sleep_before_count->$sleep_after_count, duration $sleep_before_dur->$sleep_after_dur)"
            else
                log_info "DDR sleep stats: Count $sleep_before_count->$sleep_after_count, accumulated $sleep_before_dur->$sleep_after_dur"
            fi
            ;;
    esac
fi

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    # Driver messages ("qcom_aoss c300000.power-management: ...") and fault
    # blocks through these drivers, not module lists of unrelated warnings.
    {
        grep -Ei '(^|\][[:space:]]*)(qcom_stats|qcom_aoss)[[:space:]]+[^[:space:]]+: ' \
            "$OUT_DIR/kernel-during-test.log" || true
        kernel_log_filter_faults "$OUT_DIR/kernel-during-test.log" 'qcom_stats|qcom_ddr_stats|qcom_aoss|qmp_send' || true
    } >"$OUT_DIR/kernel-faults.log" 2>/dev/null
    if [ -s "$OUT_DIR/kernel-faults.log" ]; then
        test_result_record FAIL "Kernel logged qcom_stats or QMP errors while reading ddr_stats: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    fi
else
    log_warn "Kernel log is unavailable, qcom_stats messages during the test were not checked"
fi

test_result_finish
