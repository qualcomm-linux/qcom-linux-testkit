#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Sched_PELT_Load_Change_Migration: a CFS task whose load changes migrates
# with its PELT utilization on an asymmetric CPU capacity system. When it
# turns busy on a minimum-capacity CPU its util_avg must ramp past the
# fits_capacity() margin and misfit load balancing must move it to a
# higher-capacity CPU; when it turns light again util_avg must decay. Where
# the light task then runs is reported, not judged (EAS placement is the
# subject of its own suite).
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
. "$TOOLS/lib_sched.sh"

TESTNAME="Sched_PELT_Load_Change_Migration"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=3
WARM_MS=1500
HEAVY_MS=3000
LIGHT_MS=3000
UP_TIMEOUT_MS=2000
QUIET_MAX=50
BUSY_MAX=50
TRACE_DIR=""
TRACE_CLOCK=""
COMM="tkpelt$$"

usage() {
    cat <<EOF
Usage: $0 [--iterations N] [--warm-ms MS] [--heavy-ms MS] [--light-ms MS]
          [--up-timeout-ms MS] [--quiet-max PCT] [--busy-max PCT]

  --iterations N        judged load-change cycles, 1 to 20 (default $ITERATIONS)
  --warm-ms MS          light warm-up pinned to the minimum-capacity CPUs,
                        500 to 10000 (default $WARM_MS)
  --heavy-ms MS         busy phase, 1000 to 20000 (default $HEAVY_MS)
  --light-ms MS         light phase after it, 1000 to 20000 (default $LIGHT_MS)
  --up-timeout-ms MS    the busy task must reach a higher-capacity CPU within
                        this time, 100 to 20000 (default $UP_TIMEOUT_MS)
  --quiet-max PCT       before each cycle wait (up to 10 s) for a 0.5 s window
                        with every CPU at most PCT busy, 1 to 100 (default $QUIET_MAX)
  --busy-max PCT        a higher-capacity CPU counts as available when other
                        tasks kept it at most PCT busy, 1 to 100 (default $BUSY_MAX)

The light load is 800 us busy every 16 ms (about 5%). No scheduler tunable
is changed. As root a private tracefs instance records sched_migrate_task of
the workload; it is removed on exit.
EOF
}

# parse_args <args...>: read the options. Returns 1 on bad input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h)
                usage
                exit 0
                ;;
            --iterations|--warm-ms|--heavy-ms|--light-ms|--up-timeout-ms|--quiet-max|--busy-max)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --iterations) ITERATIONS="$2" ;;
                    --warm-ms) WARM_MS="$2" ;;
                    --heavy-ms) HEAVY_MS="$2" ;;
                    --light-ms) LIGHT_MS="$2" ;;
                    --up-timeout-ms) UP_TIMEOUT_MS="$2" ;;
                    --quiet-max) QUIET_MAX="$2" ;;
                    *) BUSY_MAX="$2" ;;
                esac
                shift 2
                ;;
            *)
                return 1
                ;;
        esac
    done
    is_decimal_in_range "$ITERATIONS" 1 20 || return 1
    is_decimal_in_range "$WARM_MS" 500 10000 || return 1
    is_decimal_in_range "$HEAVY_MS" 1000 20000 || return 1
    is_decimal_in_range "$LIGHT_MS" 1000 20000 || return 1
    is_decimal_in_range "$UP_TIMEOUT_MS" 100 20000 || return 1
    is_decimal_in_range "$QUIET_MAX" 1 100 || return 1
    is_decimal_in_range "$BUSY_MAX" 1 100 || return 1
}

# cleanup: stop the workload and remove the trace instance.
cleanup() {
    bounded_timeout_cancel >/dev/null 2>&1 || true
    if [ -n "$TRACE_DIR" ]; then
        tracefs_instance_remove "$TRACE_DIR" >/dev/null 2>&1 ||
            log_warn "Could not remove the trace instance $TRACE_DIR"
        TRACE_DIR=""
    fi
}

# start_policy_limited: print why the CPUFreq policy of a minimum-capacity
# CPU cannot run near full speed (its governor's reachable frequency is below
# 80% of the schedutil reference frequency: powersave, userspace at a low
# frequency or a low scaling_max_freq), so the PELT ramp and the misfit
# move would be slowed by the policy rather than the scheduler. Returns 1
# when every such policy can, or has no CPUFreq policy.
start_policy_limited() {
    for spl_cpu in $(printf '%s' "$MIN_CPUS" | tr ',' ' '); do
        spl_pol=$(cpufreq_policy_of_cpu "$spl_cpu") || continue
        if spl_state=$(cpufreq_policy_reach_below "$spl_pol" 80); then
            printf '%s of cpu%s: governor %s, scaling_max_freq %s kHz, can reach %s kHz, below 80%% of the reference %s kHz\n' \
                "${spl_pol##*/}" "$spl_cpu" "$(system_resource_field "$spl_state" governor)" \
                "$(system_resource_field "$spl_state" scaling_max_freq)" \
                "$(system_resource_field "$spl_state" reachable)" "$(system_resource_field "$spl_state" ref)"
            return 0
        fi
    done
    return 1
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $*, see --help for the ranges"
fi
# Seed the wall clock before the first step, so the evidence directory name
# and the console timestamps are not 1970; all durations stay monotonic.
CLOCK_BEFORE=$(date -u '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null)
ensure_reasonable_clock || log_warn "System clock is still before 2020 (no usable RTC or kernel build time); durations stay monotonic"
log_info "Clock: before seeding ${CLOCK_BEFORE:-unreadable}, now $(date -u '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"

command -v python3 >/dev/null 2>&1 ||
    test_result_finish SKIP "python3 is not available: the load-change workload (Runner/utils/sched_load_client.py) samples its own CPU and /proc/self/sched on every activation and needs python3"
ALLOWED=$(cpu_allowed_online_list) ||
    test_result_finish FAIL "cannot determine the CPUs this test may use: Cpus_allowed_list in /proc/self/status or /sys/devices/system/cpu/online is unreadable"
# shellcheck disable=SC2086 # one argument per CPU
CAPS=$(sched_capacity_map $ALLOWED) ||
    test_result_finish SKIP "no readable /sys/devices/system/cpu/cpuN/cpu_capacity for CPUs $ALLOWED: the kernel exposes no CPU capacity (arch_topology), so capacity-based placement cannot be checked"
SUMMARY=$(sched_capacity_summary "$CAPS")
MIN_CAP=$(system_resource_field "$SUMMARY" min)
MIN_CPUS=$(system_resource_field "$SUMMARY" min_cpus)
log_info "Kernel $(uname -r), CPUs allowed (online, not isolated, Cpus_allowed_list): $ALLOWED"
log_info "CPU capacity (cpu:capacity): $CAPS -> $SUMMARY"
for c in $ALLOWED; do
    log_info "cpu$c capacity=$(printf '%s\n' "$CAPS" | tr ',' '\n' | sed -n "s/^$c://p") $(cpufreq_cpu_policy_state "$c" 2>/dev/null || printf 'no CPUFreq policy')"
done
# shellcheck disable=SC2086 # one argument per CPU
TABLE=$(sched_policy_capacity_table $ALLOWED) || TABLE=""
printf '%s\n' "$TABLE" >"$OUT_DIR/capacity-table.txt"
log_info "Capacity source per CPUFreq policy (capacity: cpu_capacity, max_khz: cpuinfo_max_freq, dmips: capacity-dmips-mhz of the CPU DT nodes, parts: MIDR implementer:part):"
log_file_with_label CAPACITY "$OUT_DIR/capacity-table.txt"
if [ "$(system_resource_field "$SUMMARY" classes)" -lt 2 ]; then
    reason=$(sched_capacity_symmetry_reason "$TABLE")
    rrc=$?
    [ -n "$reason" ] || reason="symmetric SoC"
    judged_by="on this SoC PELT is judged by Sched_PELT_Util_Ramp_Decay_Validation (timed ramp, decay and util_est) and Sched_PELT_Util_Signal_Validation (duty-cycle ordering, decay after sleep)"
    if [ "$rrc" = 2 ]; then
        # The CPUs differ in max frequency or core type, data independent of
        # the DT capacity, but the DT does not describe their capacities:
        # a product defect, reported as FAIL with its issue, not hidden as
        # a SKIP.
        test_result_finish FAIL "every allowed CPU has capacity $MIN_CAP although the CPUs differ in hardware: $reason (on sm8750 and kaanapali this is qualcomm-linux/kernel#1794). Misfit migration cannot be tested until the DT describes the capacities; $judged_by"
    fi
    test_result_finish SKIP "every allowed CPU has capacity $MIN_CAP: $reason. Misfit migration needs asymmetric CPU capacities (update_misfit_status() returns early without sched_asym_cpucap_active()); $judged_by"
fi
em=$(energy_model_present 2>/dev/null) || em="no energy model found (debugfs energy_model or dmesg)"
log_info "Context for the light-phase placement line: sched_energy_aware='$(tr -d '\n' </proc/sys/kernel/sched_energy_aware 2>/dev/null || printf 'absent')', $em (placement is reported, not judged)"

if [ "$(id -u 2>/dev/null)" = 0 ] &&
   TRACE_DIR=$(sched_trace_prepare "testkit-pelt-$$" "$COMM" sched/sched_migrate_task 2>"$OUT_DIR/trace.err"); then
    TRACE_CLOCK=$(sed -n 's/.*\[\(.*\)\].*/\1/p' "$TRACE_DIR/trace_clock" 2>/dev/null)
    log_info "Tracing sched_migrate_task of $COMM in $TRACE_DIR (trace_clock ${TRACE_CLOCK:-unknown}; event times are compared with the workload only for mono)"
else
    TRACE_DIR=""
    log_warn "No sched_migrate_task trace ($(cat "$OUT_DIR/trace.err" 2>/dev/null || printf 'not root')): migration times come from the task's own CPU samples only"
fi

# Let a pending NTP step land before the workload, not during it (the
# verdicts use monotonic time; this keeps the console timestamps steady).
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"
seen=""
for c in $(printf '%s' "$MIN_CPUS" | tr ',' ' '); do
    if ! pol=$(cpufreq_policy_of_cpu "$c"); then
        log_info "Start cpu$c: no CPUFreq policy, its frequency is not checked"
        continue
    fi
    case " $seen " in
        *" $pol "*) continue ;;
    esac
    seen="$seen $pol"
    log_info "Start policy ${pol##*/} (cpu$c): governor $(read_first_line "$pol/scaling_governor"), scaling_max_freq $(read_first_line "$pol/scaling_max_freq") kHz, reachable $(cpufreq_policy_reachable_khz "$pol" || printf '?') kHz, reference $(cpufreq_policy_ref_khz "$pol" || printf '?') kHz"
done
CPUS_ARG=$(printf '%s' "$ALLOWED" | tr ' ' ',')
log_info "Selection: start (minimum-capacity) CPUs $MIN_CPUS, allowed $CPUS_ARG, warm ${WARM_MS} ms, busy ${HEAVY_MS} ms, light ${LIGHT_MS} ms, up within ${UP_TIMEOUT_MS} ms"
MARK=$(kernel_log_mark 2>/dev/null || true)
BOUND=$(((WARM_MS + HEAVY_MS + LIGHT_MS) / 1000 + 30))
judged=0
attempt=0
: >"$OUT_DIR/kpi.txt"
while [ "$judged" -lt "$ITERATIONS" ] && [ "$attempt" -lt $((ITERATIONS * 2)) ]; do
    attempt=$((attempt + 1))
    out="$OUT_DIR/cycle$attempt.txt"
    if limited=$(start_policy_limited); then
        log_warn "cycle $attempt not judged: $limited, so the start CPU cannot run near full speed; retrying"
        continue
    fi
    [ -z "$TRACE_DIR" ] || : >"$TRACE_DIR/trace" 2>/dev/null || true
    log_info "Cycle $attempt: light on cpus $MIN_CPUS, then busy and light on cpus $CPUS_ARG"
    run_with_bounded_timeout "$BOUND" python3 "$TOOLS/sched_load_client.py" phase \
        --start-cpus "$MIN_CPUS" --cpus "$CPUS_ARG" --caps "$CAPS" --warm-ms "$WARM_MS" \
        --heavy-ms "$HEAVY_MS" --light-ms "$LIGHT_MS" --comm "$COMM" \
        --quiet-max "$QUIET_MAX" --busy-max "$BUSY_MAX" \
        ${TRACE_DIR:+--trace-on "$TRACE_DIR/tracing_on"} >"$out" 2>"$OUT_DIR/cycle$attempt.err"
    rc=$?
    line=$(grep '^PHASE ' "$out" | head -n 1)
    if [ "$rc" -ne 0 ] || [ -z "$line" ]; then
        log_file_tail_with_label CLIENT-ERR "$OUT_DIR/cycle$attempt.err" 5
        test_result_record FAIL "cycle $attempt: the load-change workload failed (exit $rc): $(read_last_line "$OUT_DIR/cycle$attempt.err")"
        break
    fi
    quiet=$(grep '^QUIET ' "$out" | head -n 1)
    log_info "cycle $attempt: $quiet"
    log_info "cycle $attempt: $line"
    log_info "cycle $attempt: $(grep '^BUSY phase=heavy' "$out")"
    log_info "cycle $attempt: $(grep '^BUSY phase=light' "$out")"
    log_info "cycle $attempt busy-phase samples (t_ms cpu util_avg util_est):"
    sched_samples_compact "$out" heavy 250 >"$OUT_DIR/cycle$attempt-heavy.txt" || true
    log_file_with_label HEAVY "$OUT_DIR/cycle$attempt-heavy.txt"
    log_info "cycle $attempt light-phase samples (t_ms cpu util_avg util_est):"
    sched_samples_compact "$out" light 250 >"$OUT_DIR/cycle$attempt-light.txt" || true
    log_file_with_label LIGHT "$OUT_DIR/cycle$attempt-light.txt"
    if [ "$(system_resource_field "$quiet" ok)" = 0 ]; then
        log_warn "cycle $attempt not judged: no 0.5 s window with every CPU at most ${QUIET_MAX}% busy within 10 s ($(system_resource_field "$quiet" busy)); retrying"
        continue
    fi

    start_cap=$(system_resource_field "$line" start_cap)
    hend_cap=$(system_resource_field "$line" heavy_end_cap)
    up_ms=$(system_resource_field "$line" up_ms)
    up_trace="-"
    down_trace="-"
    if [ -n "$TRACE_DIR" ]; then
        cp "$TRACE_DIR/trace" "$OUT_DIR/cycle$attempt.trace" 2>/dev/null || true
        sched_trace_migrations "$OUT_DIR/cycle$attempt.trace" >"$OUT_DIR/cycle$attempt.migrations" 2>/dev/null || true
        log_info "cycle $attempt sched_migrate_task events of $COMM (timestamp pid orig_cpu dest_cpu), overruns $(tracefs_instance_overruns "$TRACE_DIR" 2>/dev/null || printf '?'):"
        log_file_with_label TRACE "$OUT_DIR/cycle$attempt.migrations" 40
        if [ "$TRACE_CLOCK" = mono ]; then
            hs=$(system_resource_field "$line" heavy_start_ns)
            ls_=$(system_resource_field "$line" light_start_ns)
            up_trace=$(sched_trace_first_move "$OUT_DIR/cycle$attempt.migrations" "$CAPS" "$hs" "$ls_" gt "$start_cap")
            down_trace=$(sched_trace_first_move "$OUT_DIR/cycle$attempt.migrations" "$CAPS" "$ls_" 99999999999999999999 lt "$hend_cap")
        fi
        [ -n "$up_trace" ] || up_trace="none"
        [ -n "$down_trace" ] || down_trace="none"
    fi

    # Upmigration: update_misfit_status() flags the task once util_fits_cpu()
    # fails (fits_capacity(): utilization above 80% of the capacity), and a
    # higher-capacity CPU pulls it through misfit load balancing, with active
    # balance (active_load_balance_cpu_stop()) for the running task.
    if decimal_compare "$up_ms" ge 0 && decimal_compare "$up_ms" le "$UP_TIMEOUT_MS"; then
        test_result_record PASS "cycle $attempt: busy task moved from cpu$(system_resource_field "$line" warm_cpu) (capacity $start_cap) to cpu$(system_resource_field "$line" up_cpu) (capacity $(system_resource_field "$line" up_cap)) after $up_ms ms (trace: $up_trace ms), util_avg before the move $(system_resource_field "$line" up_util) (-1 = unavailable)"
    elif [ "$(system_resource_field "$line" bigger_free)" = "-" ]; then
        log_warn "cycle $attempt not judged: the busy task stayed on capacity $start_cap (first move ${up_ms} ms) and every higher-capacity CPU was more than ${BUSY_MAX}% busy with other tasks ($(grep '^BUSY phase=heavy' "$out")); retrying"
        continue
    else
        test_result_record FAIL "cycle $attempt: busy task did not reach a higher-capacity CPU within ${UP_TIMEOUT_MS} ms (first move ${up_ms} ms, -1 = never; trace: $up_trace), although cpus $(system_resource_field "$line" bigger_free) of higher capacity were free; it ended on cpu$(system_resource_field "$line" heavy_end_cpu) with util_avg $(system_resource_field "$line" heavy_end_util) against capacity $start_cap"
    fi
    judged=$((judged + 1))

    # PELT ramp: a 100% busy task's util_avg must cross the misfit threshold
    # of its start CPU (80% of capacity) by the end of the busy phase.
    hutil=$(system_resource_field "$line" heavy_end_util)
    lutil=$(system_resource_field "$line" light_end_util)
    need=$((start_cap * 8 / 10))
    if ! decimal_compare "$hutil" ge 0; then
        sched_note_unavailable "util_avg of the workload is unavailable: se.avg.util_avg is missing from /proc/<pid>/sched (kernel/sched/debug.c), so the PELT ramp and decay checks did not run"
    elif decimal_compare "$hutil" ge "$need"; then
        test_result_record PASS "cycle $attempt: util_avg of the busy task reached $hutil (misfit threshold of capacity $start_cap is $need)"
    else
        test_result_record FAIL "cycle $attempt: util_avg of the busy task is $hutil after ${HEAVY_MS} ms, below 80% ($need) of its start CPU capacity $start_cap: PELT did not ramp; policy state: $(cpufreq_cpu_policy_state "$(system_resource_field "$line" heavy_end_cpu)" 2>/dev/null)"
    fi

    # PELT decay: util_avg of the light task must fall to at most a quarter
    # of the busy value (32 ms half-life, LOAD_AVG_PERIOD).
    if ! decimal_compare "$hutil" ge 0 || ! decimal_compare "$lutil" ge 0; then
        sched_note_unavailable "util_avg of the workload is unavailable: se.avg.util_avg is missing from /proc/<pid>/sched (kernel/sched/debug.c), so the PELT ramp and decay checks did not run"
    elif decimal_compare "$lutil" le "$(awk -v h="$hutil" 'BEGIN { printf "%.1f", h / 4 }')"; then
        test_result_record PASS "cycle $attempt: util_avg decayed from $hutil to $lutil (util_est $(system_resource_field "$line" light_end_est)) in the light phase"
    else
        test_result_record FAIL "cycle $attempt: util_avg is still $lutil after ${LIGHT_MS} ms of 5% load, above a quarter of the busy value $hutil: PELT did not decay"
    fi

    # Light-phase placement, reported only: find_energy_efficient_cpu()
    # picks the lowest-energy CPU, which need not have a lower capacity.
    down_ms=$(system_resource_field "$line" down_ms)
    if decimal_compare "$down_ms" ge 0; then
        log_info "cycle $attempt light-phase placement (not judged): first ran on a CPU below capacity $hend_cap after $down_ms ms (cpu$(system_resource_field "$line" down_cpu), capacity $(system_resource_field "$line" down_cap), trace $down_trace ms) with util_avg $(system_resource_field "$line" down_util) util_est $(system_resource_field "$line" down_est); share of the second half below capacity $hend_cap: $(system_resource_field "$line" light_tail_low_ratio); busiest CPU $(system_resource_field "$line" light_busiest)%"
    else
        log_info "cycle $attempt light-phase placement (not judged): stayed on capacity >= $hend_cap for ${LIGHT_MS} ms (first light CPU cpu$(system_resource_field "$line" light_first_cpu)); busiest CPU $(system_resource_field "$line" light_busiest)%"
    fi
    printf 'cycle=%s up_ms=%s up_trace_ms=%s heavy_end_util=%s light_end_util=%s up_util=%s light_down_ms=%s light_down_trace_ms=%s light_low_ratio=%s migrations=%s\n' \
        "$attempt" "$up_ms" "$up_trace" "$hutil" "$lutil" "$(system_resource_field "$line" up_util)" \
        "$down_ms" "$down_trace" "$(system_resource_field "$line" light_tail_low_ratio)" "$(system_resource_field "$line" migrations)" >>"$OUT_DIR/kpi.txt"
done

log_info "KPI per cycle:"
log_file_with_label KPI "$OUT_DIR/kpi.txt"
sched_kpi_summary "$OUT_DIR/kpi.txt" up_ms heavy_end_util light_end_util light_down_ms
sched_kernel_fault_check "$MARK" "$OUT_DIR" scheduler || true

if [ "$judged" -eq 0 ]; then
    test_result_finish_skip_unless_failed "no load-change cycle could be judged in $attempt attempts: other load kept the CPUs busy or the start CPU's policy could not run near full speed (see the cycle lines above)"
fi
[ "$judged" -ge "$ITERATIONS" ] || log_warn "only $judged of $ITERATIONS cycles were judged in $attempt attempts"
if [ -n "$SCHED_UNAVAILABLE" ]; then
    test_result_finish_skip_unless_failed "$SCHED_UNAVAILABLE"
fi
test_result_finish
