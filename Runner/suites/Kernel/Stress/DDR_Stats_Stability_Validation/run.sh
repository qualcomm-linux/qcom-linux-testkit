#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the Qualcomm DDR statistics over a bounded run of alternating
# memory-load and idle phases: every sample is well-formed and never behind
# the previous one, residency stays within the elapsed time, qcom_stats stays
# bound and system resources do not grow.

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

TESTNAME="DDR_Stats_Stability_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DURATION=180
PHASE_SECONDS=15
SAMPLE_SECONDS=3
LOAD_WORKERS=auto
MAX_FILE_GROWTH=256
MAX_SLAB_GROWTH_KB=16384
MAX_TASK_GROWTH=32
MAX_KERNEL_MEM_GROWTH_KB=65536
REQUIRED=0

# usage
# Print the supported options.
usage() {
    cat <<EOF2
Usage: $0 [options]

  --duration S            Seconds to run, 20 to 86400 (default $DURATION).
  --phase-seconds S       Length of each load or idle phase, 4 to 600
                          (default $PHASE_SECONDS).
  --sample-seconds S      Seconds between samples within a phase, 1 to the
                          phase length (default $SAMPLE_SECONDS).
  --load-workers N|auto   Memory bandwidth workers in load phases, auto uses
                          the online CPU count (default $LOAD_WORKERS).
  --max-file-growth N     Allowed growth of allocated file handles
                          (default $MAX_FILE_GROWTH).
  --max-slab-growth-kb N  Allowed growth of slab memory in kB
                          (default $MAX_SLAB_GROWTH_KB).
  --max-task-growth N     Allowed growth of the task count (default $MAX_TASK_GROWTH).
  --max-kernel-mem-growth-kb N
                          Allowed growth of kernel stack and page table memory
                          in kB (default $MAX_KERNEL_MEM_GROWTH_KB).
  --required 0|1          1 reports FAIL instead of SKIP when the target has no
                          DDR statistics interface (default $REQUIRED).
EOF2
}

# parse_args <arguments...>
# Parse the command line into the option variables, FAIL on invalid input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --duration|--phase-seconds|--sample-seconds|--load-workers|--max-file-growth|--max-slab-growth-kb|--max-task-growth|--max-kernel-mem-growth-kb|--required)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --duration) DURATION=$2 ;;
                    --phase-seconds) PHASE_SECONDS=$2 ;;
                    --sample-seconds) SAMPLE_SECONDS=$2 ;;
                    --load-workers) LOAD_WORKERS=$2 ;;
                    --max-file-growth) MAX_FILE_GROWTH=$2 ;;
                    --max-slab-growth-kb) MAX_SLAB_GROWTH_KB=$2 ;;
                    --max-task-growth) MAX_TASK_GROWTH=$2 ;;
                    --max-kernel-mem-growth-kb) MAX_KERNEL_MEM_GROWTH_KB=$2 ;;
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
}

parse_args "$@"
[ "$LOAD_WORKERS" = auto ] && LOAD_WORKERS=$(online_cpu_count)
for spec in "duration:$DURATION:20:86400" "phase-seconds:$PHASE_SECONDS:4:600" \
            "sample-seconds:$SAMPLE_SECONDS:1:$PHASE_SECONDS" "load-workers:$LOAD_WORKERS:1:64" \
            "max-file-growth:$MAX_FILE_GROWTH:0:999999999" "max-slab-growth-kb:$MAX_SLAB_GROWTH_KB:0:999999999" \
            "max-task-growth:$MAX_TASK_GROWTH:0:999999999" "max-kernel-mem-growth-kb:$MAX_KERNEL_MEM_GROWTH_KB:0:999999999" \
            "required:$REQUIRED:0:1"; do
    name=${spec%%:*}
    rest=${spec#*:}
    val=${rest%%:*}
    rest=${rest#*:}
    min=${rest%%:*}
    max=${rest#*:}
    case "$val" in
        ''|*[!0-9]*) test_result_finish FAIL "--$name must be a number from $min to $max, got '$val'" ;;
    esac
    { [ "$val" -ge "$min" ] && [ "$val" -le "$max" ]; } ||
        test_result_finish FAIL "--$name must be from $min to $max, got $val"
done
[ "$DURATION" -gt "$PHASE_SECONDS" ] ||
    test_result_finish FAIL "--duration ($DURATION s) must be longer than --phase-seconds ($PHASE_SECONDS s) to cover a load and an idle phase"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr cat cut grep sleep dd head sort mv cp; then
    test_result_finish SKIP "Image-provided utilities for the DDR stats stability test are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

# cleanup
# Stop load workers, then undo the debugfs mount or qcom_stats module load
# done by this test.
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
trap 'test_result_finish FAIL "DDR stats stability test interrupted"' HUP INT TERM

LOG_MARK=$(kernel_log_mark || printf '0\n')
ddr_stats_locate "$OUT_DIR"
case $? in
    0) ;;
    2)
        [ "$REQUIRED" -eq 1 ] && test_result_finish FAIL "$DDR_STATS_REASON"
        test_result_finish SKIP "$DDR_STATS_REASON"
        ;;
    *)
        test_result_finish FAIL "$DDR_STATS_REASON"
        ;;
esac
log_info "DDR stats interface: $DDR_STATS_FILE, freqsync=$DDR_STATS_FREQSYNC"
DRIVER_BEFORE=$(platform_device_driver_name "$DDR_STATS_DEVICE" || printf 'unbound\n')
TIMER_HZ=$(arch_timer_rate_hz || true)
log_info "Arm timer rate: ${TIMER_HZ:-unknown} Hz"

ddr_stats_sample "$DDR_STATS_FILE" "$DDR_STATS_DIR" "$OUT_DIR/anchor.txt" "$OUT_DIR/malformed.txt" ||
    test_result_finish FAIL "$DDR_STATS_REASON"
HAS_FREQ=0
awk '$1 == "freq" { found = 1 } END { exit !found }' "$OUT_DIR/anchor.txt" && HAS_FREQ=1
# Without freqsync, residency in a read can be older than the read. Anchor
# the run on an observed publication, which a short load triggers when it
# changes the DDR frequency, so the run's residency is bounded by its time.
FRESH_ANCHOR=0
[ "$DDR_STATS_FREQSYNC" -eq 1 ] && FRESH_ANCHOR=1
if [ "$FRESH_ANCHOR" -eq 0 ] && [ "$HAS_FREQ" -eq 1 ]; then
    ddr_stats_load_start 5 "$LOAD_WORKERS" "$OUT_DIR"
    ddr_stats_wait_advance "$DDR_STATS_FILE" "$OUT_DIR/anchor.txt" "$OUT_DIR/anchor-ddr.txt" 10 "$OUT_DIR/malformed.txt"
    anchor_rc=$?
    ddr_stats_load_stop
    case "$anchor_rc" in
        0)
            ddr_stats_sample "$DDR_STATS_FILE" "$DDR_STATS_DIR" "$OUT_DIR/anchor.txt" "$OUT_DIR/malformed.txt" ||
                test_result_finish FAIL "$DDR_STATS_REASON"
            FRESH_ANCHOR=1
            log_info "Residency published ${DDR_STATS_WAITED}s into a short load, the run starts from that publication"
            ;;
        1) log_info "No residency publication within $((DDR_STATS_WAITED + 1))s of a short load, the run residency bound is not applied" ;;
        *) test_result_finish FAIL "$DDR_STATS_REASON" ;;
    esac
fi

BASE=$(system_resource_snapshot)
log_info "Resources at start: $BASE"
START=$(get_monotonic_seconds)
END_AT=$((START + DURATION))
cp "$OUT_DIR/anchor.txt" "$OUT_DIR/prev.txt" || test_result_finish FAIL "Cannot write $OUT_DIR/prev.txt"
printf 'phase\ttype\tseconds\tsamples\tfreq_ticks\tavg_mhz\tlpm_count\tfile_handles\tslab_kb\tkernel_kb\tmem_available_kb\ttasks\n' >"$OUT_DIR/phases.tsv"
FIRST_FAIL=""
phase=0
samples=0
LOAD_TICKS=0
IDLE_TICKS=0
while [ -z "$FIRST_FAIL" ] && [ "$(get_monotonic_seconds)" -lt "$END_AT" ]; do
    phase=$((phase + 1))
    if [ $((phase % 2)) -eq 1 ]; then
        ptype=load
        ddr_stats_load_start "$PHASE_SECONDS" "$LOAD_WORKERS" "$OUT_DIR"
    else
        ptype=idle
    fi
    pstart=$(get_monotonic_seconds)
    pend=$((pstart + PHASE_SECONDS))
    cp "$OUT_DIR/prev.txt" "$OUT_DIR/phase-start.txt" || FIRST_FAIL="phase $phase: cannot write $OUT_DIR/phase-start.txt"
    psamples=0
    while [ -z "$FIRST_FAIL" ] && [ "$(get_monotonic_seconds)" -lt "$pend" ]; do
        sleep "$SAMPLE_SECONDS"
        if ! ddr_stats_sample "$DDR_STATS_FILE" "$DDR_STATS_DIR" "$OUT_DIR/cur.txt" "$OUT_DIR/malformed.txt"; then
            FIRST_FAIL="phase $phase ($ptype) sample $((psamples + 1)): $DDR_STATS_REASON"
            break
        fi
        psamples=$((psamples + 1))
        samples=$((samples + 1))
        if ! ddr_stats_compare "$OUT_DIR/prev.txt" "$OUT_DIR/cur.txt" "$OUT_DIR/sample-delta.txt"; then
            FIRST_FAIL="phase $phase ($ptype) sample $psamples: counters went backwards: $DDR_STATS_REASON"
            cp "$OUT_DIR/prev.txt" "$OUT_DIR/regression-before.txt" 2>/dev/null || true
            cp "$OUT_DIR/cur.txt" "$OUT_DIR/regression-after.txt" 2>/dev/null || true
            break
        fi
        mv -f "$OUT_DIR/cur.txt" "$OUT_DIR/prev.txt" || FIRST_FAIL="phase $phase: cannot write $OUT_DIR/prev.txt"
    done
    if [ "$ptype" = load ] && ! ddr_stats_load_wait && [ -z "$FIRST_FAIL" ]; then
        FIRST_FAIL="phase $phase (load): a memory bandwidth worker failed, see $OUT_DIR/load-worker-*.log"
    fi
    [ -n "$FIRST_FAIL" ] && break
    pelapsed=$(($(get_monotonic_seconds) - pstart))
    ddr_stats_compare "$OUT_DIR/phase-start.txt" "$OUT_DIR/prev.txt" "$OUT_DIR/phase-delta.txt" || true
    pticks=$DDR_STATS_FREQ_TICKS
    plpm=$DDR_STATS_LPM_COUNT
    pavg=$(ddr_stats_avg_mhz "$OUT_DIR/phase-delta.txt")
    if [ "$ptype" = load ]; then
        LOAD_TICKS=$((LOAD_TICKS + pticks))
    else
        IDLE_TICKS=$((IDLE_TICKS + pticks))
    fi
    if [ "$DDR_STATS_FREQSYNC" -eq 1 ] && [ "$HAS_FREQ" -eq 1 ]; then
        if [ "$pticks" -le 0 ]; then
            FIRST_FAIL="phase $phase ($ptype): DDR frequency residency did not advance in ${pelapsed}s although every read requests a freqsync"
        elif [ -n "$TIMER_HZ" ] && [ "$pticks" -gt $(((pelapsed + SAMPLE_SECONDS + 1) * TIMER_HZ)) ]; then
            FIRST_FAIL="phase $phase ($ptype): DDR frequency residency advanced by $pticks ticks, more than the $((pelapsed + SAMPLE_SECONDS))s between its first and last read at $TIMER_HZ Hz"
        fi
    fi
    drv=$(platform_device_driver_name "$DDR_STATS_DEVICE" || printf 'unbound\n')
    if [ -z "$FIRST_FAIL" ] && [ "$drv" != "$DRIVER_BEFORE" ]; then
        FIRST_FAIL="phase $phase ($ptype): $(basename "$DDR_STATS_DEVICE") driver binding changed from $DRIVER_BEFORE to $drv"
    fi
    snap=$(system_resource_snapshot)
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$phase" "$ptype" "$pelapsed" "$psamples" "$pticks" "${pavg:-none}" "$plpm" \
        "$(system_resource_field "$snap" file_handles)" "$(system_resource_field "$snap" slab_kb)" "$(system_resource_field "$snap" kernel_kb)" \
        "$(system_resource_field "$snap" mem_available_kb)" "$(system_resource_field "$snap" tasks)" >>"$OUT_DIR/phases.tsv"
    log_info "Phase $phase ($ptype, ${pelapsed}s, $psamples samples): residency $pticks ticks, average ${pavg:-n/a} MHz, LPM entries +$plpm"
    log_file_with_label "phase-$phase-delta" "$OUT_DIR/phase-delta.txt" 40
done
ddr_stats_load_stop
if [ -n "$FIRST_FAIL" ]; then
    log_info "[FIRST-FAIL] $FIRST_FAIL"
    log_file_with_label malformed "$OUT_DIR/malformed.txt" 20
    log_file_with_label regression-before "$OUT_DIR/regression-before.txt" 40
    log_file_with_label regression-after "$OUT_DIR/regression-after.txt" 40
fi
ELAPSED=$(($(get_monotonic_seconds) - START))

if [ -n "$FIRST_FAIL" ]; then
    test_result_record FAIL "First failure after $samples samples in ${ELAPSED}s, $FIRST_FAIL"
elif [ "$phase" -lt 2 ]; then
    test_result_record FAIL "Only $phase phase ran in ${ELAPSED}s, --duration must cover a load and an idle phase"
else
    test_result_record PASS "$phase alternating load and idle phases with $samples samples in ${ELAPSED}s: every ddr_stats and sleep stats read was well-formed and no counter went backwards"
fi

if [ -z "$FIRST_FAIL" ] && [ "$HAS_FREQ" -eq 0 ]; then
    test_result_record SKIP "ddr_stats has no DDR frequency entry: the always-on processor firmware publishes only DDR LPM statistics, so the residency bounds cannot be checked"
elif [ -z "$FIRST_FAIL" ]; then
    ddr_stats_compare "$OUT_DIR/anchor.txt" "$OUT_DIR/prev.txt" "$OUT_DIR/run-delta.txt" || true
    run_ticks=$DDR_STATS_FREQ_TICKS
    table=$(ddr_stats_residency_table "$OUT_DIR/run-delta.txt")
    if [ "$run_ticks" -le 0 ]; then
        verdict=SKIP
        [ "$DDR_STATS_QMP_MISSING" -eq 1 ] && verdict=FAIL
        test_result_record "$verdict" "DDR frequency residency was not published in ${ELAPSED}s of alternating load and idle, so its consistency cannot be checked; $DDR_STATS_QMP_HINT"
    elif [ "$FRESH_ANCHOR" -eq 1 ] && [ -n "$TIMER_HZ" ]; then
        limit=$(((ELAPSED + SAMPLE_SECONDS + 2) * TIMER_HZ))
        if [ "$run_ticks" -gt "$limit" ]; then
            test_result_record FAIL "DDR frequency residency advanced by $run_ticks ticks over the run, more than the ${ELAPSED}s run at $TIMER_HZ Hz"
        else
            test_result_record PASS "DDR frequency residency over the run ($run_ticks ticks, $(awk -v t="$run_ticks" -v e="$ELAPSED" -v h="$TIMER_HZ" 'BEGIN { printf "%.0f", 100 * t / (e * h) }')% of ${ELAPSED}s) is within the elapsed time: $table"
        fi
    else
        log_info "Residency over the run: $run_ticks ticks, $table; not bounded by the elapsed time (${TIMER_HZ:+no fresh anchor}${TIMER_HZ:-unknown timer rate})"
    fi
    log_info "Residency in load phases $LOAD_TICKS ticks, in idle phases $IDLE_TICKS ticks"
fi

END_SNAP=$(system_resource_snapshot)
log_info "Resources at end: $END_SNAP"
printf 'start %s\nend %s\n' "$BASE" "$END_SNAP" >"$OUT_DIR/resources.log"
if growth=$(system_resource_growth "$BASE" "$END_SNAP" "$MAX_FILE_GROWTH" "$MAX_TASK_GROWTH" "$MAX_SLAB_GROWTH_KB" "$MAX_KERNEL_MEM_GROWTH_KB"); then
    test_result_record PASS "Resources stable across the run: $(system_resource_summary "$BASE" "$END_SNAP"), MemAvailable $(system_resource_field "$BASE" mem_available_kb) -> $(system_resource_field "$END_SNAP" mem_available_kb) kB"
else
    test_result_record FAIL "Resources grew across the run: $(printf '%s' "$growth" | tr '\n' ',') see $OUT_DIR/resources.log"
fi

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    ddr_stats_kernel_errors "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log"
    case $? in
        0)
            log_file_with_label kernel-fault "$OUT_DIR/kernel-faults.log" 60
            test_result_record FAIL "Kernel logged qcom_stats or AOSS QMP errors during the run, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
            ;;
        1)
            test_result_record PASS "Kernel log is free of qcom_stats and AOSS QMP errors during the run"
            ;;
        *)
            log_warn "Kernel log excerpt $OUT_DIR/kernel-during-test.log is unreadable, qcom_stats messages during the run were not checked"
            ;;
    esac
else
    log_warn "Kernel log is unavailable, qcom_stats messages during the run were not checked"
fi

test_result_finish
