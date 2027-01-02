#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Soak PREEMPT_RT scheduling under a mixed load for DURATION seconds: the
# loaded latency measurement of RT_Latency_Load_Concurrency repeats in
# back-to-back intervals while the CPU, memory, storage and network load runs
# throughout. Each interval reports its maximum latency and must keep every
# SCHED_FIFO thread running, the load alive and progressing, the kernel log
# free of RT scheduler faults and memory, slab, task and file-handle counts
# bounded. The first bad interval is reported.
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

TESTNAME="RT_Latency_Load_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

DURATION=180
INTERVAL_S=30
THREADS_PER_CPU=1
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
# Resource growth over the soak that counts as a leak (see README).
MAX_TASK_GROWTH=64
MAX_FILE_HANDLE_GROWTH=1024
MAX_SLAB_GROWTH_KB=32768
MAX_KERNEL_MEM_GROWTH_KB=65536
MAX_MEMAVAIL_DROP_PCT=20

usage() {
    cat <<USAGE
Usage: $0 [options]

  --duration S          total soak in seconds (default $DURATION)
  --interval-length S   length of each measured interval (default $INTERVAL_S)
  --threads-per-cpu N   SCHED_FIFO measurement threads per CPU (default $THREADS_PER_CPU)
  --interval US         wakeup period of each thread (default $INTERVAL)
  --priority P          priority of the first thread, the others step down (default $PRIORITY)
  --histogram US        histogram range in microseconds (default $HISTOGRAM)
  --cpus LIST           CPUs to measure (default all online CPUs allowed to this shell)
  --mem-mb N            memory load buffer in MiB (default $MEM_MB)
  --io-mb N             storage load file in MiB (default $IO_MB)
  --max-latency-goal-us N  an interval whose maximum exceeds N us is bad (default none)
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
            --duration|--interval-length|--threads-per-cpu|--interval|--priority|--histogram|--cpus|--mem-mb|--io-mb|--max-latency-goal-us|--engine|--cyclictest|--required)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
                case "$1" in
                    --duration) DURATION=$2 ;;
                    --interval-length) INTERVAL_S=$2 ;;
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

# rt_stability_cleanup
# Stop a running measurement and this suite's background load.
# rt_stability_snapshot
# system_resource_snapshot with tasks replaced by the threads outside the
# load sessions in LOAD_SIDS: the load keeps spawning and reaping hackbench
# and dd workers, which would read as task growth.
rt_stability_snapshot() {
    rss_snap=$(system_resource_snapshot)
    # shellcheck disable=SC2086 # One argument per session id.
    rss_tasks=$(thread_count_outside_sessions $LOAD_SIDS) || rss_tasks=-1
    printf '%s\n' "$rss_snap" | sed "s/ tasks=[^ ]*/ tasks=$rss_tasks/"
}

rt_stability_cleanup() {
    rsc_rc=0
    rt_latency_cancel || rsc_rc=1
    if [ -n "${LOAD_DIR:-}" ]; then
        rt_workload_stop "$LOAD_DIR" || rsc_rc=1
    fi
    return "$rsc_rc"
}

parse_args "$@"
for value in "$DURATION" "$INTERVAL_S" "$THREADS_PER_CPU" "$INTERVAL" "$PRIORITY" "$HISTOGRAM" "$MEM_MB" "$IO_MB"; do
    is_unsigned_number "$value" || test_result_finish FAIL "Numeric options need unsigned integers, got '$value'"
done
[ "$INTERVAL_S" -ge 10 ] || test_result_finish FAIL "--interval-length must be at least 10 seconds"
[ "$DURATION" -ge "$INTERVAL_S" ] || test_result_finish FAIL "--duration must be at least one --interval-length ($INTERVAL_S s)"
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
    test_result_finish SKIP "Image-provided utilities for the RT load stability test are unavailable (awk sed grep sort tr wc cat sleep dd)"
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
INTERVALS=$((DURATION / INTERVAL_S))
EXPECTED_CYCLES=$((INTERVAL_S * 1000000 / INTERVAL))
ONLINE=$(read_first_line /sys/devices/system/cpu/online)
log_info "Soak: $INTERVALS intervals of ${INTERVAL_S} s, $THREADS_PER_CPU SCHED_FIFO threads per CPU on $CPUS ($NTHREADS threads, ${INTERVAL} us period), load on CPUs $ONLINE"

LOAD_DIR="$OUT_DIR/load"
# shellcheck disable=SC2034 # Consumed by test_result_finish.
TEST_RESULT_CLEANUP=rt_stability_cleanup
trap 'test_result_finish FAIL "Interrupted by a signal, measurement and background load stopped"' HUP INT TERM
RUN_MARK=$(kernel_log_mark) || RUN_MARK=""

# Kernel-held memory is judged once, after the load has stopped, against this
# snapshot taken before it starts. Under load kernel_kb swings by tens of MB
# both ways (per-CPU page lists, loopback TCP socket pages, pages in flight),
# so a snapshot taken while the load runs cannot tell a leak from that churn.
pre=$(rt_stability_snapshot)
log_info "Before the load: kernel=$(system_resource_field "$pre" kernel_kb) kB pcp=$(system_resource_field "$pre" pcp_kb) kB slab=$(system_resource_field "$pre" slab_kb) kB MemAvailable=$(system_resource_field "$pre" mem_available_kb) kB"

load_end=$(( $(get_monotonic_seconds) + INTERVALS * (INTERVAL_S + 15) + 180 ))
if ! rt_mixed_load_start "$LOAD_DIR" "$ONLINE" "$load_end" "$MEM_MB" "$IO_MB" >"$OUT_DIR/load.txt"; then
    cat "$OUT_DIR/load.txt"
    test_result_finish FAIL "The mixed background load could not start, see $LOAD_DIR"
fi
while IFS= read -r line; do
    log_info "load $line"
done <"$OUT_DIR/load.txt"
[ -z "$RT_LOAD_SKIPPED" ] || log_info "load not available on this image: $RT_LOAD_SKIPPED"
sleep 3
LOAD_SIDS=$(rt_workload_sessions "$LOAD_DIR" | tr '\n' ' ')
base=$(rt_stability_snapshot)
base_mem=$(system_resource_field "$base" mem_available_kb)
log_info "Baseline under load: MemAvailable=$base_mem kB slab=$(system_resource_field "$base" slab_kb) kB kernel=$(system_resource_field "$base" kernel_kb) kB tasks_outside_load=$(system_resource_field "$base" tasks) files=$(system_resource_field "$base" file_handles)"

TABLE="$OUT_DIR/intervals.tsv"
printf '# interval min avg p99 max fewest_wakeups mem_avail_kb slab_kb kernel_kb tasks files verdict\n' >"$TABLE"
: >"$OUT_DIR/interval-max.txt"
FIRST_BAD=""
BAD_COUNT=0
i=1
while [ "$i" -le "$INTERVALS" ]; do
    idir="$OUT_DIR/interval$i"
    mark=$(kernel_log_mark) || mark=""
    progress_before=$(rt_mixed_load_progress "$LOAD_DIR")
    bad=""
    if ! rt_latency_measure "$idir" "$CPUS" "$THREADS_PER_CPU" "$PRIORITY" "$INTERVAL" "$INTERVAL_S" "$HISTOGRAM"; then
        bad="$bad $RT_LAT_ENGINE failed rc=$RT_LAT_RC ($(tail -n 2 "$idir/stdout.log" 2>/dev/null | tr '\n' ' ')),"
    fi
    fewest=-1
    if [ -s "$idir/threads.tsv" ]; then
        [ "$RT_LAT_THREADS" -eq "$NTHREADS" ] || bad="$bad $RT_LAT_THREADS of $NTHREADS threads reported,"
        [ "$RT_LAT_FIFO_TASKS" -ge "$NTHREADS" ] || bad="$bad only $RT_LAT_FIFO_TASKS of $NTHREADS tasks ran SCHED_FIFO,"
        if starved=$(rt_latency_starved_threads "$idir/threads.tsv" "$EXPECTED_CYCLES" "$MIN_CYCLES_PCT"); then
            bad="$bad threads starved below ${MIN_CYCLES_PCT}% of $EXPECTED_CYCLES wakeups (thread cpu cycles): $(printf '%s\n' "$starved" | tr '\n' ';'),"
        fi
        if moved=$(rt_latency_fifo_cpu_mismatch "$idir/sched.tsv" "$CPUS" "$THREADS_PER_CPU"); then
            bad="$bad $(printf '%s\n' "$moved" | tr '\n' ';'),"
        fi
        fewest=$(awk '!/^#/ && (m == "" || $3 < m) { m = $3 } END { print m }' "$idir/threads.tsv")
        printf '%s\n' "$RT_LAT_MAX" >>"$OUT_DIR/interval-max.txt"
        if [ -n "$GOAL_US" ] && [ "$RT_LAT_MAX" -gt "$GOAL_US" ]; then
            bad="$bad max latency $RT_LAT_MAX us above the goal of $GOAL_US us,"
        fi
    fi
    if gone=$(rt_workload_check "$LOAD_DIR"); then
        :
    else
        bad="$bad load components ended: $(printf '%s\n' "$gone" | tr '\n' ' '),"
    fi
    progress_after=$(rt_mixed_load_progress "$LOAD_DIR")
    if stalled=$(rt_mixed_load_stalled "$progress_before" "$progress_after"); then
        bad="$bad load made no progress: $(printf '%s\n' "$stalled" | tr '\n' ' '),"
    fi
    if [ -n "$mark" ]; then
        faults=$(rt_kernel_fault_window "$mark" "$idir/kernel-window.log")
        case $? in
            0)
                printf '%s\n' "$faults" >"$idir/kernel-faults.log"
                log_file_with_label "interval-$i-kernel-fault" "$idir/kernel-faults.log" 40
                bad="$bad kernel fault: $(printf '%s\n' "$faults" | sed -n '1p'),"
                ;;
            1) ;;
            *) bad="$bad kernel log unreadable,";;
        esac
    else
        bad="$bad kernel log unreadable,"
    fi
    sample=$(rt_stability_snapshot)
    mem=$(system_resource_field "$sample" mem_available_kb)
    slab=$(system_resource_field "$sample" slab_kb)
    kmem=$(system_resource_field "$sample" kernel_kb)
    tasks=$(system_resource_field "$sample" tasks)
    files=$(system_resource_field "$sample" file_handles)
    # kernel_kb is logged per interval but judged after the load (see pre).
    if growth=$(system_resource_growth "$base" "$sample" "$MAX_FILE_HANDLE_GROWTH" "$MAX_TASK_GROWTH" "$MAX_SLAB_GROWTH_KB" -); then
        :
    else
        bad="$bad $(printf '%s' "$growth" | tr '\n' ',' | sed 's/,/, /g'),"
    fi
    # MemAvailable also moves with page cache; only a large drop counts.
    drop=$(awk -v bm="$base_mem" -v m="$mem" -v mp="$MAX_MEMAVAIL_DROP_PCT" 'BEGIN {
            if (bm > 0 && m >= 0 && (bm - m) * 100 > bm * mp) printf " MemAvailable fell by %d kB, over %d%% of %d kB,", bm - m, mp, bm
        }')
    bad="$bad$drop"
    if [ -n "$bad" ]; then
        verdict=BAD
        BAD_COUNT=$((BAD_COUNT + 1))
        [ -n "$FIRST_BAD" ] || FIRST_BAD="interval $i:${bad%,}"
        log_fail "Interval $i/$INTERVALS:${bad%,}"
    else
        verdict=OK
    fi
    printf '%s %s %s %s %s %s %s %s %s %s %s %s\n' "$i" "${RT_LAT_MIN:--}" "${RT_LAT_AVG:--}" "${RT_LAT_P99:--}" "${RT_LAT_MAX:--}" \
        "$fewest" "$mem" "$slab" "$kmem" "$tasks" "$files" "$verdict" >>"$TABLE"
    log_info "Interval $i/$INTERVALS: max=${RT_LAT_MAX:--} p99=${RT_LAT_P99:--} avg=${RT_LAT_AVG:--} us fewest_wakeups=$fewest/$EXPECTED_CYCLES MemAvailable=$mem kB slab=$slab kB kernel=$kmem kB tasks=$tasks files=$files $verdict"
    i=$((i + 1))
done

load_stopped=1
if ! rt_workload_stop "$LOAD_DIR"; then
    load_stopped=0
    test_result_record FAIL "The background load could not be stopped, see $LOAD_DIR"
fi
if [ "$load_stopped" -eq 1 ]; then
    # Let the freed socket, page-list and in-flight pages of the load settle.
    sleep 2
    post=$(rt_stability_snapshot)
    log_info "After the load: kernel=$(system_resource_field "$post" kernel_kb) kB pcp=$(system_resource_field "$post" pcp_kb) kB slab=$(system_resource_field "$post" slab_kb) kB MemAvailable=$(system_resource_field "$post" mem_available_kb) kB"
    if kgrowth=$(system_resource_growth "$pre" "$post" - - - "$MAX_KERNEL_MEM_GROWTH_KB"); then
        log_pass "Kernel-held memory after the load: $(system_resource_field "$pre" kernel_kb) -> $(system_resource_field "$post" kernel_kb) kB, within +$MAX_KERNEL_MEM_GROWTH_KB kB of the value before the load"
    else
        test_result_record FAIL "$kgrowth after the load stopped, against the value before the load (pcp $(system_resource_field "$pre" pcp_kb) -> $(system_resource_field "$post" pcp_kb) kB)"
    fi
else
    log_info "Kernel-held memory after the load: not judged, the load is still running"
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

log_info "Per-interval results: interval min avg p99 max fewest_wakeups mem_avail_kb slab_kb kernel_kb tasks files verdict"
grep -v '^#' "$TABLE" | while IFS= read -r row; do
    log_info "  $row"
done
if summary=$(numeric_min_median_max "$OUT_DIR/interval-max.txt"); then
    log_info "[KPI] interval max latency (us): count min median max = $(printf '%s\n' "$summary" | awk '{ printf "%d %g %g %g", $1, $2, $3, $4 }')"
fi

if [ -z "$FIRST_BAD" ]; then
    test_result_record PASS "All $INTERVALS intervals of ${INTERVAL_S} s under load kept every SCHED_FIFO thread running with the load alive, no RT scheduler fault and bounded resources"
else
    test_result_record FAIL "$BAD_COUNT of $INTERVALS intervals were bad, the first: $FIRST_BAD, see $TABLE"
fi

# Faults logged between intervals are not in any interval window.
if [ -n "$RUN_MARK" ]; then
    if faults=$(rt_kernel_fault_window "$RUN_MARK" "$OUT_DIR/kernel-window.log"); then
        printf '%s\n' "$faults" >"$OUT_DIR/kernel-faults.log"
        log_file_with_label kernel-fault "$OUT_DIR/kernel-faults.log" 60
        test_result_record FAIL "The kernel reported RT scheduler faults during the soak, the first: $(printf '%s\n' "$faults" | sed -n '1p'), see $OUT_DIR/kernel-window.log"
    fi
fi

test_result_finish
