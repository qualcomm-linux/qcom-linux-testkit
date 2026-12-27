#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Measure PREEMPT_RT scheduling latency as a KPI: per-CPU SCHED_FIFO timer
# wakeup latency (min/avg/max/p99 in microseconds) with cyclictest, or the
# bundled rt_timer_latency.py when rt-tests is absent, idle and under a mixed
# CPU, memory, storage and network load. Several samples after a warm-up,
# reported as median/min/max with a histogram summary. A maximum latency goal
# is optional.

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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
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
. "$TOOLS/lib_rt.sh"

TESTNAME="RT_Latency_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

DURATION=20
SAMPLES=3
WARMUP=5
INTERVAL=1000
PRIORITY=95
HISTOGRAM=1000
CPUS=""
LOAD=1
MEM_MB=64
IO_MB=64
GOAL_US=""
ENGINE=auto
CYCLICTEST=""
REQUIRED=0
MIN_CYCLES_PCT=90

usage() {
    cat <<USAGE
Usage: $0 [options]

  --duration S          seconds per sample (default $DURATION)
  --samples N           samples per scenario after the warm-up (default $SAMPLES)
  --warmup S            discarded warm-up run per scenario, 0 for none (default $WARMUP)
  --interval US         wakeup period of each thread (default $INTERVAL)
  --priority P          SCHED_FIFO priority of the measurement thread (default $PRIORITY)
  --histogram US        histogram range in microseconds (default $HISTOGRAM)
  --cpus LIST           CPUs to measure (default all online CPUs allowed to this shell)
  --load 0|1            also measure under the mixed background load (default $LOAD)
  --mem-mb N            memory load buffer in MiB (default $MEM_MB)
  --io-mb N             storage load file in MiB (default $IO_MB)
  --max-latency-goal-us N  FAIL when the worst latency exceeds N us (default none)
  --engine auto|cyclictest|python  latency engine (default $ENGINE)
  --cyclictest PATH     cyclictest binary to use
  --required 0|1        1 reports FAIL instead of SKIP on a non-PREEMPT_RT kernel
USAGE
}

# parse_args <arguments...>
# Parse the suite options. Malformed input reports FAIL.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --duration|--samples|--warmup|--interval|--priority|--histogram|--cpus|--load|--mem-mb|--io-mb|--max-latency-goal-us|--engine|--cyclictest|--required)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
                case "$1" in
                    --duration) DURATION=$2 ;;
                    --samples) SAMPLES=$2 ;;
                    --warmup) WARMUP=$2 ;;
                    --interval) INTERVAL=$2 ;;
                    --priority) PRIORITY=$2 ;;
                    --histogram) HISTOGRAM=$2 ;;
                    --cpus) CPUS=$2 ;;
                    --load) LOAD=$2 ;;
                    --mem-mb) MEM_MB=$2 ;;
                    --io-mb) IO_MB=$2 ;;
                    --max-latency-goal-us) GOAL_US=$2 ;;
                    --engine) ENGINE=$2 ;;
                    --cyclictest) CYCLICTEST=$2 ;;
                    --required) REQUIRED=$2 ;;
                esac
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                test_result_finish FAIL "Unsupported option: $1, see --help"
                ;;
        esac
    done
}

# rt_kpi_cleanup
# Stop a running measurement and this suite's background load.
rt_kpi_cleanup() {
    rkc_rc=0
    rt_latency_cancel || rkc_rc=1
    if [ -n "${LOAD_DIR:-}" ]; then
        rt_workload_stop "$LOAD_DIR" || rkc_rc=1
    fi
    return "$rkc_rc"
}

parse_args "$@"
for value in "$DURATION" "$SAMPLES" "$WARMUP" "$INTERVAL" "$PRIORITY" "$HISTOGRAM" "$MEM_MB" "$IO_MB"; do
    is_unsigned_number "$value" || test_result_finish FAIL "Numeric options need unsigned integers, got '$value'"
done
[ "$DURATION" -ge 5 ] || test_result_finish FAIL "--duration must be at least 5 seconds"
[ "$SAMPLES" -ge 1 ] || test_result_finish FAIL "--samples must be at least 1"
[ "$INTERVAL" -ge 100 ] || test_result_finish FAIL "--interval must be at least 100 us"
if [ "$PRIORITY" -lt 1 ] || [ "$PRIORITY" -gt 99 ]; then
    test_result_finish FAIL "--priority must be 1..99"
fi
[ "$HISTOGRAM" -ge 10 ] || test_result_finish FAIL "--histogram must be at least 10 us"
if [ "$MEM_MB" -lt 1 ] || [ "$IO_MB" -lt 1 ]; then
    test_result_finish FAIL "--mem-mb and --io-mb must be at least 1"
fi
case "$LOAD" in 0|1) ;; *) test_result_finish FAIL "--load must be 0 or 1" ;; esac
case "$REQUIRED" in 0|1) ;; *) test_result_finish FAIL "--required must be 0 or 1" ;; esac
if [ -n "$GOAL_US" ] && ! is_unsigned_number "$GOAL_US"; then
    test_result_finish FAIL "--max-latency-goal-us must be an unsigned integer, got '$GOAL_US'"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed grep sort tr wc cat sleep dd; then
    test_result_finish SKIP "Image-provided utilities for the RT latency KPI are unavailable (awk sed grep sort tr wc cat sleep dd)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
# Settle the wall clock once before the first measurement (RTC, then the
# kernel build time, then a running time sync); durations stay on the
# monotonic clock, since the wall clock can still step at NTP sync.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true

if ! rt_preempt_rt_gate "$OUT_DIR/rt-identity.txt"; then
    [ "$REQUIRED" -eq 1 ] && test_result_finish FAIL "$RT_GATE_REASON"
    test_result_finish SKIP "$RT_GATE_REASON"
fi
rt_latency_engine_select "$ENGINE" "$CYCLICTEST"
case $? in
    0) ;;
    1) test_result_finish SKIP "$RT_LAT_ENGINE_REASON" ;;
    *) test_result_finish FAIL "$RT_LAT_ENGINE_REASON" ;;
esac
CPUS=$(rt_latency_cpu_selection "$CPUS") || test_result_finish FAIL "--cpus: see the preceding error"
NCPUS=$(expand_cpu_list "$CPUS" | wc -l | tr -d '[:space:]')
[ "$PRIORITY" -gt "$NCPUS" ] || test_result_finish FAIL "--priority $PRIORITY cannot be spread over $NCPUS threads, use a higher priority or fewer CPUs"
rt_latency_provenance "$OUT_DIR/provenance.txt" "$TESTNAME"
EXPECTED_CYCLES=$((DURATION * 1000000 / INTERVAL))
log_info "Workload: one SCHED_FIFO thread per CPU on $CPUS, priorities $PRIORITY down to $((PRIORITY - NCPUS + 1)), ${INTERVAL} us period, $SAMPLES x ${DURATION} s samples after a ${WARMUP} s warm-up, histogram 0-${HISTOGRAM} us"

LOAD_DIR=""
# shellcheck disable=SC2034 # Consumed by test_result_finish.
TEST_RESULT_CLEANUP=rt_kpi_cleanup
trap 'test_result_finish FAIL "Interrupted by a signal, measurement and background load stopped"' HUP INT TERM
MARK=$(kernel_log_mark) || MARK=""

SCENARIOS=idle
[ "$LOAD" -eq 1 ] && SCENARIOS="idle load"
KPI="$OUT_DIR/kpi.tsv"
printf '# scenario metric unit samples min median max\n' >"$KPI"
PERCPU="$OUT_DIR/percpu.tsv"
printf '# scenario sample cpu threads cycles min avg max p50 p99 p999 overflow\n' >"$PERCPU"
WORST=0
for scenario in $SCENARIOS; do
    sdir="$OUT_DIR/$scenario"
    mkdir -p "$sdir" || test_result_finish FAIL "Cannot create $sdir"
    : >"$sdir/max.txt"
    : >"$sdir/avg.txt"
    : >"$sdir/p99.txt"
    : >"$sdir/hist-all.tsv"
    : >"$sdir/overflow.txt"
    valid=0
    if [ "$scenario" = load ]; then
        LOAD_DIR="$OUT_DIR/load"
        load_end=$(( $(get_monotonic_seconds) + (WARMUP + SAMPLES * (DURATION + 10)) + 120 ))
        if ! rt_mixed_load_start "$LOAD_DIR" "$(read_first_line /sys/devices/system/cpu/online)" "$load_end" "$MEM_MB" "$IO_MB" >"$sdir/load.txt"; then
            cat "$sdir/load.txt"
            test_result_record FAIL "The mixed background load could not start, see $LOAD_DIR"
            rt_workload_stop "$LOAD_DIR" || true
            continue
        fi
        while IFS= read -r line; do
            log_info "load $line"
        done <"$sdir/load.txt"
        [ -z "$RT_LOAD_SKIPPED" ] || log_info "load not available on this image: $RT_LOAD_SKIPPED"
        sleep 2
    fi
    if [ "$WARMUP" -gt 0 ]; then
        if ! rt_latency_measure "$sdir/warmup" "$CPUS" 1 "$PRIORITY" "$INTERVAL" "$WARMUP" "$HISTOGRAM"; then
            log_warn "$scenario warm-up run failed (rc=$RT_LAT_RC), see $sdir/warmup/stdout.log"
        fi
    fi
    sample=1
    while [ "$sample" -le "$SAMPLES" ]; do
        mdir="$sdir/sample$sample"
        [ "$scenario" = load ] && cpu_stat_snapshot "$mdir.cpustat.before"
        if ! rt_latency_measure "$mdir" "$CPUS" 1 "$PRIORITY" "$INTERVAL" "$DURATION" "$HISTOGRAM"; then
            log_file_with_label "$scenario-sample$sample-stdout" "$mdir/stdout.log" 40
            test_result_record FAIL "$scenario sample $sample: $RT_LAT_ENGINE exited rc=$RT_LAT_RC without usable statistics: $(tail -n 3 "$mdir/stdout.log" 2>/dev/null | tr '\n' ' ')"
            sample=$((sample + 1))
            continue
        fi
        bad=""
        [ "$RT_LAT_THREADS" -eq "$RT_LAT_EXPECTED" ] || bad="$bad reported $RT_LAT_THREADS of $RT_LAT_EXPECTED threads,"
        [ "$RT_LAT_FIFO_TASKS" -ge "$RT_LAT_EXPECTED" ] || bad="$bad only $RT_LAT_FIFO_TASKS of $RT_LAT_EXPECTED measurement tasks ran SCHED_FIFO (sched.tsv),"
        if starved=$(rt_latency_starved_threads "$mdir/threads.tsv" "$EXPECTED_CYCLES" "$MIN_CYCLES_PCT"); then
            bad="$bad threads below ${MIN_CYCLES_PCT}% of $EXPECTED_CYCLES wakeups (thread cpu cycles): $(printf '%s\n' "$starved" | tr '\n' ';'),"
        fi
        if moved=$(rt_latency_fifo_cpu_mismatch "$mdir/sched.tsv" "$CPUS" 1); then
            bad="$bad $(printf '%s\n' "$moved" | tr '\n' ';'),"
        fi
        if [ "$scenario" = load ]; then
            if cpu_stat_snapshot "$mdir.cpustat.after"; then
                idle_cpus=$(cpu_busy_percent "$mdir.cpustat.before" "$mdir.cpustat.after" | awk '$2 < 80 { printf "%s=%s%% ", $1, $2 }')
                [ -z "$idle_cpus" ] || bad="$bad the load left CPUs below 80% busy: $idle_cpus,"
            fi
            if gone=$(rt_workload_check "$LOAD_DIR"); then
                :
            else
                bad="$bad load components ended: $(printf '%s\n' "$gone" | tr '\n' ' '),"
            fi
        fi
        if [ -n "$bad" ]; then
            test_result_record FAIL "$scenario sample $sample is not a valid measurement:${bad%,}"
        else
            valid=$((valid + 1))
        fi
        printf '%s\n' "$RT_LAT_MAX" >>"$sdir/max.txt"
        printf '%s\n' "$RT_LAT_AVG" >>"$sdir/avg.txt"
        printf '%s\n' "$RT_LAT_P99" >>"$sdir/p99.txt"
        printf '%s\n' "$RT_LAT_OVERFLOW" >>"$sdir/overflow.txt"
        grep -v '^#' "$mdir/hist.tsv" >>"$sdir/hist-all.tsv"
        grep -v '^#' "$mdir/cpus.tsv" | awk -v s="$scenario" -v n="$sample" '{ print s, n, $0 }' >>"$PERCPU"
        [ "$RT_LAT_MAX" -gt "$WORST" ] && WORST=$RT_LAT_MAX
        log_info "$scenario sample $sample: min=${RT_LAT_MIN} avg=${RT_LAT_AVG} p99=${RT_LAT_P99} max=${RT_LAT_MAX} us over $RT_LAT_CYCLES wakeups on $RT_LAT_THREADS threads"
        sample=$((sample + 1))
    done
    if [ "$scenario" = load ]; then
        log_info "load progress: $(rt_mixed_load_progress "$LOAD_DIR")"
        if ! rt_workload_stop "$LOAD_DIR"; then
            test_result_record FAIL "The background load could not be stopped, see $LOAD_DIR"
        fi
        if rt_mixed_load_verify "$LOAD_DIR" >"$sdir/load-verify.txt"; then
            load_verify_ok=1
        else
            load_verify_ok=0
        fi
        log_file_with_label load-report "$sdir/load-verify.txt"
        if [ "$load_verify_ok" -eq 0 ]; then
            test_result_record FAIL "The background load reported a failure: $RT_LOAD_VERIFY_REASON"
        fi
    fi
    for metric in max avg p99; do
        if summary=$(numeric_min_median_max "$sdir/$metric.txt"); then
            printf '%s %s us %s\n' "$scenario" "$metric" "$summary" | awk '{ printf "%s %s %s %d %g %g %g\n", $1, $2, $3, $4, $5, $6, $7 }' >>"$KPI"
        fi
    done
    overflow_total=$(awk '{ s += $1 } END { print s + 0 }' "$sdir/overflow.txt")
    awk '{ c[$1] += $2 } END { for (b in c) print b, c[b] }' "$sdir/hist-all.tsv" | sort -n >"$sdir/hist.tsv"
    log_info "$scenario histogram over all samples: $(rt_latency_hist_ranges "$sdir/hist.tsv" "$overflow_total" "$HISTOGRAM")"
    if [ "$valid" -eq "$SAMPLES" ]; then
        test_result_record PASS "$scenario latency collected from $valid valid samples on CPUs $CPUS"
    fi
done

log_info "[KPI] scheduling latency (us), median/min/max over samples:"
log_info "  scenario metric unit samples min median max"
grep -v '^#' "$KPI" | while IFS= read -r row; do
    log_info "  $row"
done
log_info "[KPI] per-CPU worst latency (us): scenario cpu median-of-sample-max worst-max median-p99"
grep -v '^#' "$PERCPU" | awk '$3 != "all"' | sort -k1,1 -k3,3n | awk '
    { k = $1 " cpu" $3; n[k]++; mx[k, n[k]] = $8; p[k, n[k]] = $10; if (!(k in order)) { order[k] = ++no; key[no] = k } }
    END {
        for (i = 1; i <= no; i++) {
            k = key[i]; c = n[k]
            for (a = 1; a <= c; a++) for (b = a + 1; b <= c; b++) {
                if (mx[k, b] < mx[k, a]) { t = mx[k, a]; mx[k, a] = mx[k, b]; mx[k, b] = t }
                if (p[k, b] < p[k, a]) { t = p[k, a]; p[k, a] = p[k, b]; p[k, b] = t }
            }
            m = int((c + 1) / 2)
            printf "%s %d %d %d\n", k, mx[k, m], mx[k, c], p[k, m]
        }
    }' >"$OUT_DIR/percpu-summary.txt"
while IFS= read -r row; do
    log_info "  $row"
done <"$OUT_DIR/percpu-summary.txt"
{
    cat "$OUT_DIR/provenance.txt"
    printf 'workload=one SCHED_FIFO thread per CPU, cpus=%s, interval_us=%s, priority=%s, samples=%s, duration_s=%s, warmup_s=%s, histogram_us=%s\n' \
        "$CPUS" "$INTERVAL" "$PRIORITY" "$SAMPLES" "$DURATION" "$WARMUP" "$HISTOGRAM"
    printf 'worst_max_us=%s\n' "$WORST"
    cat "$KPI"
} >"$OUT_DIR/kpi.txt"
log_info "KPI evidence: $OUT_DIR/kpi.txt"

if [ -n "$GOAL_US" ]; then
    if [ "$WORST" -le "$GOAL_US" ]; then
        test_result_record PASS "Worst scheduling latency $WORST us is within the goal of $GOAL_US us"
    else
        test_result_record FAIL "Worst scheduling latency $WORST us exceeds the goal of $GOAL_US us, see $PERCPU"
    fi
fi

if [ -z "$MARK" ]; then
    test_result_record FAIL "The kernel log is unreadable, RT scheduler faults during the measurement could not be checked"
else
    faults=$(rt_kernel_fault_window "$MARK" "$OUT_DIR/kernel-window.log")
    case $? in
        0)
            printf '%s\n' "$faults" >"$OUT_DIR/kernel-faults.log"
            log_file_with_label kernel-fault "$OUT_DIR/kernel-faults.log" 60
            test_result_record FAIL "The kernel reported RT scheduler faults during the measurement, the first: $(printf '%s\n' "$faults" | sed -n '1p'), see $OUT_DIR/kernel-window.log"
            ;;
        1) test_result_record PASS "No RT throttling, atomic-context bug, RCU stall, lockup, hung task or OOM kill during the measurement" ;;
        *) test_result_record FAIL "The kernel log since the start mark could not be read, RT scheduler faults could not be checked" ;;
    esac
fi

test_result_finish
