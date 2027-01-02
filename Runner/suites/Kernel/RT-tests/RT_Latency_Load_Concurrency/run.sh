#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate PREEMPT_RT scheduling under concurrency: several SCHED_FIFO
# measurement threads per CPU (cyclictest, or the bundled rt_timer_latency.py
# when rt-tests is absent) run together with a mixed SCHED_OTHER load of CPU
# hogs on every online CPU, DRAM traffic, storage writes with fsync, a TCP
# loopback stream and hackbench messaging. Every RT thread must keep getting
# its periods (no starvation) on the CPU it was pinned to, the load must keep
# running and the kernel must log no RT throttling or scheduler fault.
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

TESTNAME="RT_Latency_Load_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

DURATION=60
THREADS_PER_CPU=2
INTERVAL=1000
PRIORITY=95
HISTOGRAM=1000
CPUS=""
MEM_MB=64
IO_MB=64
GOAL_US=""
ENGINE=auto
CYCLICTEST=""
REQUIRED=0
MIN_CYCLES_PCT=90
MIN_BUSY_PCT=80

usage() {
    cat <<USAGE
Usage: $0 [options]

  --duration S          measurement under load in seconds (default $DURATION)
  --threads-per-cpu N   SCHED_FIFO measurement threads per CPU (default $THREADS_PER_CPU)
  --interval US         wakeup period of each thread (default $INTERVAL)
  --priority P          priority of the first thread, the others step down (default $PRIORITY)
  --histogram US        histogram range in microseconds (default $HISTOGRAM)
  --cpus LIST           CPUs to measure (default all online CPUs allowed to this shell)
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
            --duration|--threads-per-cpu|--interval|--priority|--histogram|--cpus|--mem-mb|--io-mb|--max-latency-goal-us|--engine|--cyclictest|--required)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
                case "$1" in
                    --duration) DURATION=$2 ;;
                    --threads-per-cpu) THREADS_PER_CPU=$2 ;;
                    --interval) INTERVAL=$2 ;;
                    --priority) PRIORITY=$2 ;;
                    --histogram) HISTOGRAM=$2 ;;
                    --cpus) CPUS=$2 ;;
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

# rt_concurrency_cleanup
# Stop a running measurement and this suite's background load.
rt_concurrency_cleanup() {
    rcc_rc=0
    rt_latency_cancel || rcc_rc=1
    if [ -n "${LOAD_DIR:-}" ]; then
        rt_workload_stop "$LOAD_DIR" || rcc_rc=1
    fi
    return "$rcc_rc"
}

parse_args "$@"
for value in "$DURATION" "$THREADS_PER_CPU" "$INTERVAL" "$PRIORITY" "$HISTOGRAM" "$MEM_MB" "$IO_MB"; do
    is_unsigned_number "$value" || test_result_finish FAIL "Numeric options need unsigned integers, got '$value'"
done
[ "$DURATION" -ge 10 ] || test_result_finish FAIL "--duration must be at least 10 seconds"
[ "$THREADS_PER_CPU" -ge 1 ] || test_result_finish FAIL "--threads-per-cpu must be at least 1"
[ "$INTERVAL" -ge 100 ] || test_result_finish FAIL "--interval must be at least 100 us"
if [ "$PRIORITY" -lt 1 ] || [ "$PRIORITY" -gt 99 ]; then
    test_result_finish FAIL "--priority must be 1..99"
fi
[ "$HISTOGRAM" -ge 10 ] || test_result_finish FAIL "--histogram must be at least 10 us"
if [ "$MEM_MB" -lt 1 ] || [ "$IO_MB" -lt 1 ]; then
    test_result_finish FAIL "--mem-mb and --io-mb must be at least 1"
fi
case "$REQUIRED" in 0|1) ;; *) test_result_finish FAIL "--required must be 0 or 1" ;; esac
if [ -n "$GOAL_US" ] && ! is_unsigned_number "$GOAL_US"; then
    test_result_finish FAIL "--max-latency-goal-us must be an unsigned integer, got '$GOAL_US'"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed grep sort tr wc cat sleep dd; then
    test_result_finish SKIP "Image-provided utilities for the RT load concurrency test are unavailable (awk sed grep sort tr wc cat sleep dd)"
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
NTHREADS=$((NCPUS * THREADS_PER_CPU))
[ "$PRIORITY" -gt "$NTHREADS" ] || test_result_finish FAIL "--priority $PRIORITY cannot be spread over $NTHREADS threads, use a higher priority or fewer threads"
command -v setsid >/dev/null 2>&1 || test_result_finish SKIP "Image-provided setsid is required to own and stop the background load"
rt_latency_provenance "$OUT_DIR/provenance.txt" "$TESTNAME"
EXPECTED_CYCLES=$((DURATION * 1000000 / INTERVAL))
ONLINE=$(read_first_line /sys/devices/system/cpu/online)
log_info "Workload: $THREADS_PER_CPU SCHED_FIFO threads per CPU on $CPUS ($NTHREADS threads, priorities $PRIORITY down to $((PRIORITY - NTHREADS + 1)), ${INTERVAL} us period) for ${DURATION} s under load on CPUs $ONLINE"

LOAD_DIR="$OUT_DIR/load"
# shellcheck disable=SC2034 # Consumed by test_result_finish.
TEST_RESULT_CLEANUP=rt_concurrency_cleanup
trap 'test_result_finish FAIL "Interrupted by a signal, measurement and background load stopped"' HUP INT TERM
MARK=$(kernel_log_mark) || MARK=""

load_end=$(( $(get_monotonic_seconds) + DURATION + 180 ))
if ! rt_mixed_load_start "$LOAD_DIR" "$ONLINE" "$load_end" "$MEM_MB" "$IO_MB" >"$OUT_DIR/load.txt"; then
    cat "$OUT_DIR/load.txt"
    test_result_finish FAIL "The mixed background load could not start, see $LOAD_DIR"
fi
while IFS= read -r line; do
    log_info "load $line"
done <"$OUT_DIR/load.txt"
[ -z "$RT_LOAD_SKIPPED" ] || log_info "load not available on this image: $RT_LOAD_SKIPPED"
sleep 3
progress_before=$(rt_mixed_load_progress "$LOAD_DIR")
cpu_stat_snapshot "$OUT_DIR/cpustat.before" || log_warn "/proc/stat has no per-CPU counters, CPU load cannot be confirmed"

MDIR="$OUT_DIR/measure"
rt_latency_measure "$MDIR" "$CPUS" "$THREADS_PER_CPU" "$PRIORITY" "$INTERVAL" "$DURATION" "$HISTOGRAM"
measure_rc=$?

busy=""
if [ -s "$OUT_DIR/cpustat.before" ] && cpu_stat_snapshot "$OUT_DIR/cpustat.after"; then
    busy=$(cpu_busy_percent "$OUT_DIR/cpustat.before" "$OUT_DIR/cpustat.after")
fi
progress_after=$(rt_mixed_load_progress "$LOAD_DIR")
gone=$(rt_workload_check "$LOAD_DIR")
load_alive=$?

# The engine and its statistics.
if [ "$measure_rc" -ne 0 ]; then
    log_file_with_label engine-stdout "$MDIR/stdout.log" 40
    test_result_record FAIL "$RT_LAT_ENGINE did not complete under load (rc=$RT_LAT_RC): $(tail -n 3 "$MDIR/stdout.log" 2>/dev/null | tr '\n' ' ')"
elif [ "$RT_LAT_THREADS" -ne "$NTHREADS" ]; then
    test_result_record FAIL "$RT_LAT_ENGINE reported $RT_LAT_THREADS of $NTHREADS measurement threads, see $MDIR/latency.json"
else
    test_result_record PASS "$NTHREADS SCHED_FIFO measurement threads completed under load: min=${RT_LAT_MIN} avg=${RT_LAT_AVG} p99=${RT_LAT_P99} max=${RT_LAT_MAX} us"
fi

if [ -s "$MDIR/threads.tsv" ]; then
    # Every measurement task ran SCHED_FIFO.
    if [ "$RT_LAT_FIFO_TASKS" -ge "$NTHREADS" ]; then
        test_result_record PASS "All $NTHREADS measurement tasks ran SCHED_FIFO (sched.tsv)"
    else
        test_result_record FAIL "Only $RT_LAT_FIFO_TASKS of $NTHREADS measurement tasks ran SCHED_FIFO during the run, see $MDIR/sched.tsv"
    fi
    # No starvation: each thread got (nearly) every period.
    if starved=$(rt_latency_starved_threads "$MDIR/threads.tsv" "$EXPECTED_CYCLES" "$MIN_CYCLES_PCT"); then
        test_result_record FAIL "SCHED_FIFO threads were starved under load, below ${MIN_CYCLES_PCT}% of $EXPECTED_CYCLES wakeups (thread cpu cycles): $(printf '%s\n' "$starved" | tr '\n' ';')"
    else
        min_cycles=$(awk '!/^#/ && (m == "" || $3 < m) { m = $3 } END { print m }' "$MDIR/threads.tsv")
        test_result_record PASS "No SCHED_FIFO thread was starved: the fewest wakeups of any thread were $min_cycles of $EXPECTED_CYCLES"
    fi
    if moved=$(rt_latency_fifo_cpu_mismatch "$MDIR/sched.tsv" "$CPUS" "$THREADS_PER_CPU"); then
        test_result_record FAIL "Measurement threads did not run on their pinned CPU: $(printf '%s\n' "$moved" | tr '\n' ';')"
    fi
    log_info "Per-CPU latency under load (us): cpu threads cycles min avg max p50 p99 p999 overflow"
    grep -v '^#' "$MDIR/cpus.tsv" | while IFS= read -r row; do
        log_info "  $row"
    done
    log_info "Histogram: $(rt_latency_hist_ranges "$MDIR/hist.tsv" "$RT_LAT_OVERFLOW" "$HISTOGRAM")"
    if [ -n "$GOAL_US" ]; then
        if [ "$RT_LAT_MAX" -le "$GOAL_US" ]; then
            test_result_record PASS "Worst latency under load $RT_LAT_MAX us is within the goal of $GOAL_US us"
        else
            test_result_record FAIL "Worst latency under load $RT_LAT_MAX us exceeds the goal of $GOAL_US us, see $MDIR/cpus.tsv"
        fi
    fi
fi

# The load really ran throughout the measurement.
if [ "$load_alive" -eq 0 ]; then
    test_result_record PASS "Every load component kept running through the measurement"
else
    test_result_record FAIL "Load components ended during the measurement: $(printf '%s\n' "$gone" | tr '\n' ' ')see $LOAD_DIR"
fi
if stalled=$(rt_mixed_load_stalled "$progress_before" "$progress_after"); then
    test_result_record FAIL "Load components made no progress during the measurement: $(printf '%s\n' "$stalled" | tr '\n' ' ')(before: $progress_before, after: $progress_after)"
else
    test_result_record PASS "Load components progressed during the measurement: $progress_after (from $progress_before)"
    log_info "[LOAD] progress before: $progress_before"
    log_info "[LOAD] progress after: $progress_after"
fi
if [ -n "$busy" ]; then
    log_info "[CPU-BUSY] per-CPU busy percent during the measurement: $(printf '%s\n' "$busy" | awk '{ printf "%s=%s%% ", $1, $2 }')"
    low=$(printf '%s\n' "$busy" | awk -v m="$MIN_BUSY_PCT" '$2 < m { printf "%s=%s%% ", $1, $2 }')
    if [ -z "$low" ]; then
        test_result_record PASS "Every online CPU stayed at least ${MIN_BUSY_PCT}% busy under the load"
    else
        test_result_record FAIL "The load left CPUs below ${MIN_BUSY_PCT}% busy: ${low}so latency was not measured under full CPU load"
    fi
fi

if ! rt_workload_stop "$LOAD_DIR"; then
    test_result_record FAIL "The background load could not be stopped, see $LOAD_DIR"
fi
if rt_mixed_load_verify "$LOAD_DIR" >"$OUT_DIR/load-verify.txt"; then
    load_verify_ok=1
else
    load_verify_ok=0
fi
log_file_with_label load-report "$OUT_DIR/load-verify.txt"
if [ "$load_verify_ok" -eq 0 ]; then
    test_result_record FAIL "The background load reported a failure: $RT_LOAD_VERIFY_REASON"
fi

# A clean kernel log for the RT scheduler fault classes.
if [ -z "$MARK" ]; then
    test_result_record FAIL "The kernel log is unreadable, RT scheduler faults under load could not be checked"
else
    faults=$(rt_kernel_fault_window "$MARK" "$OUT_DIR/kernel-window.log")
    case $? in
        0)
            printf '%s\n' "$faults" >"$OUT_DIR/kernel-faults.log"
            log_file_with_label kernel-fault "$OUT_DIR/kernel-faults.log" 60
            test_result_record FAIL "The kernel reported RT scheduler faults under load, the first: $(printf '%s\n' "$faults" | sed -n '1p'), see $OUT_DIR/kernel-window.log"
            ;;
        1)
            if kernel_config_is_enabled CONFIG_RT_GROUP_SCHED; then
                test_result_record PASS "No RT throttling, atomic-context bug, RCU stall, lockup, hung task or OOM kill under load"
            else
                test_result_record PASS "No atomic-context bug, RCU stall, lockup, hung task or OOM kill under load; RT throttling is reported only with CONFIG_RT_GROUP_SCHED ($(kernel_config_state CONFIG_RT_GROUP_SCHED 2>/dev/null || printf 'unknown'))"
            fi
            ;;
        *) test_result_record FAIL "The kernel log since the start mark could not be read, RT scheduler faults could not be checked" ;;
    esac
fi

test_result_finish
