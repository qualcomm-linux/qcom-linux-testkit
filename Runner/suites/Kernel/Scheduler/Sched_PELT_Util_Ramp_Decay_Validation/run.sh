#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Sched_PELT_Util_Ramp_Decay_Validation: the PELT utilization of a CFS task
# pinned to one CPU must follow the PELT time response. When the task turns
# 100% busy, util_avg must pass 80% of the CPU capacity within the time the
# 32 ms half-life allows at that CPU's capacity and frequency range; when it
# turns light again, util_avg must fall to a quarter of the busy value within
# the decay time, and util_est (when exposed) must track it. Runs on every
# SoC, symmetric CPU capacities or not.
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

TESTNAME="Sched_PELT_Util_Ramp_Decay_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=3
CPU=auto
WARM_MS=1500
HEAVY_MS=3000
LIGHT_MS=3000
QUIET_MAX=50
MIN_SHARE=90
BUDGET_S=600
# Workload shape of sched_load_client.py phase: samples every SAMPLE_MS while
# busy, the light load runs 800 us every PERIOD_MS.
SAMPLE_MS=4
PERIOD_MS=16
# A sample gap in the last TAIL_MS of the busy phase (a preemption) lowers
# util_avg and raises runnable_avg at the light-phase start; such a cycle is
# not judged.
TAIL_MS=160
# Other tasks keep a sleeping task's PELT clock (cfs_rq_clock_pelt()) at
# capacity x frequency rate while they run, which slows its decay. A cycle
# whose first LIGHT_WIN_MS of light phase had more than FOREIGN_MAX percent
# of the CPU taken by other tasks is not judged.
LIGHT_WIN_MS=480
FOREIGN_MAX=10
# update_idle_rq_clock_pelt() (kernel/sched/pelt.h) counts the time a busy
# rq ran below full rate as lost idle time only once its util_sum reached
# ((LOAD_AVG_MAX - 1024) << 10) - LOAD_AVG_MAX = 47791490; below that,
# clock_pelt jumps to clock_task at the first idle and util_avg drops at
# once. util_avg is util_sum / (46718 + period_contrib), so that threshold
# is util_avg 1001 to 1023 depending on period_contrib. Only util_avg 1023
# (1023 * 46718 = 47792514) proves the rq saturated for any period_contrib.
SAT_UTIL=1023
COMM="tkpeltrd$$"

usage() {
    cat <<EOF
Usage: $0 [--iterations N] [--cpu N|auto] [--warm-ms MS] [--heavy-ms MS]
          [--light-ms MS] [--quiet-max PCT] [--min-share PCT] [--budget-s S]

  --iterations N    judged cycles, 1 to 20 (default $ITERATIONS)
  --cpu N|auto      CPU the task is pinned to (default $CPU: a CPU of the
                    lowest capacity class whose CPUFreq policy can reach 80%
                    of its reference frequency, cpu0 last)
  --warm-ms MS      light warm-up, 500 to 10000 (default $WARM_MS)
  --heavy-ms MS     busy phase, 1000 to 20000 (default $HEAVY_MS)
  --light-ms MS     light phase after it, 1000 to 20000 (default $LIGHT_MS)
  --quiet-max PCT   before each cycle wait (up to 10 s) for a 0.5 s window
                    with the CPU at most PCT busy, 1 to 100 (default $QUIET_MAX)
  --min-share PCT   a busy phase in which the task ran less than PCT of the
                    time (other tasks on its CPU) is not judged, 50 to 100
                    (default $MIN_SHARE)
  --budget-s S      start no new cycle after S seconds, 60 to 3600
                    (default $BUDGET_S)

The light load is 800 us busy every 16 ms (about 5%). No scheduler tunable
is changed.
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
            --iterations|--cpu|--warm-ms|--heavy-ms|--light-ms|--quiet-max|--min-share|--budget-s)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --iterations) ITERATIONS="$2" ;;
                    --cpu) CPU="$2" ;;
                    --warm-ms) WARM_MS="$2" ;;
                    --heavy-ms) HEAVY_MS="$2" ;;
                    --light-ms) LIGHT_MS="$2" ;;
                    --quiet-max) QUIET_MAX="$2" ;;
                    --min-share) MIN_SHARE="$2" ;;
                    *) BUDGET_S="$2" ;;
                esac
                shift 2
                ;;
            *)
                return 1
                ;;
        esac
    done
    is_decimal_in_range "$ITERATIONS" 1 20 || return 1
    [ "$CPU" = auto ] || is_unsigned_number "$CPU" || return 1
    is_decimal_in_range "$WARM_MS" 500 10000 || return 1
    is_decimal_in_range "$HEAVY_MS" 1000 20000 || return 1
    is_decimal_in_range "$LIGHT_MS" 1000 20000 || return 1
    is_decimal_in_range "$QUIET_MAX" 1 100 || return 1
    is_decimal_in_range "$MIN_SHARE" 50 100 || return 1
    is_decimal_in_range "$BUDGET_S" 60 3600 || return 1
}

# cleanup: stop the workload.
cleanup() {
    bounded_timeout_cancel >/dev/null 2>&1 || true
}

# policy_now: the CPUFreq state of the selected CPU for a verdict line.
policy_now() {
    pn_state=$(cpufreq_cpu_policy_state "$CPU" 2>/dev/null) || pn_state=""
    printf '%s\n' "${pn_state:-none}"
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
    test_result_finish SKIP "python3 is not available: the workload (Runner/utils/sched_load_client.py) samples its own util_avg and util_est from /proc/self/sched on every activation and needs python3"
ALLOWED=$(cpu_allowed_online_list) ||
    test_result_finish FAIL "cannot determine the CPUs this test may use: Cpus_allowed_list in /proc/self/status or /sys/devices/system/cpu/online is unreadable"
log_info "Kernel $(uname -r), CPUs allowed (online, not isolated, Cpus_allowed_list): $ALLOWED"
# shellcheck disable=SC2086 # one argument per CPU
if CAPS=$(sched_capacity_map $ALLOWED); then
    SUMMARY=$(sched_capacity_summary "$CAPS")
    log_info "CPU capacity (cpu:capacity): $CAPS -> $SUMMARY"
    CANDIDATES=$(system_resource_field "$SUMMARY" min_cpus | tr ',' '\n' | sort -rn | tr '\n' ' ')
else
    CAPS=""
    log_warn "No readable cpuN/cpu_capacity: arch_scale_cpu_capacity() is then SCHED_CAPACITY_SCALE (1024) for every CPU, which the bounds use"
    # shellcheck disable=SC2086 # one line per CPU
    CANDIDATES=$(printf '%s\n' $ALLOWED | sort -rn | tr '\n' ' ')
fi
# shellcheck disable=SC2086 # one argument per CPU
TABLE=$(sched_policy_capacity_table $ALLOWED) || TABLE=""
printf '%s\n' "$TABLE" >"$OUT_DIR/capacity-table.txt"
log_info "Capacity source per CPUFreq policy (capacity: cpu_capacity, max_khz: cpuinfo_max_freq, dmips: capacity-dmips-mhz of the CPU DT nodes, parts: MIDR implementer:part):"
log_file_with_label CAPACITY "$OUT_DIR/capacity-table.txt"

# CPU selection: the lowest capacity class, where update_rq_clock_pelt()
# scales PELT time by both arch_scale_cpu_capacity() and
# arch_scale_freq_capacity() (the whole class on a symmetric SoC), highest
# number first so cpu0 (housekeeping, most interrupts) comes last; the first
# CPU whose policy can reach 80% of its reference frequency.
if [ "$CPU" = auto ]; then
    CPU=""
    why=""
    for c in $CANDIDATES; do
        if ! pol=$(cpufreq_policy_of_cpu "$c"); then
            [ -n "$CPU" ] || { CPU=$c; why="no CPUFreq policy"; }
            continue
        fi
        state=$(cpufreq_policy_reach_below "$pol" 80)
        case $? in
            0)
                [ -n "$CPU" ] || { CPU=$c; why="${pol##*/} cannot reach 80% of its reference now ($state), cycles are retried until it can"; }
                continue
                ;;
            2)
                [ -n "$CPU" ] || { CPU=$c; why="${pol##*/} policy values unreadable (scaling_governor, scaling_max_freq, scaling_setspeed or the reference frequency), so its reach cannot be checked"; }
                continue
                ;;
        esac
        CPU=$c
        why="${pol##*/} can reach 80% of its reference frequency ($state)"
        break
    done
    [ -n "$CPU" ] || test_result_finish FAIL "no CPU to pin the task to among $ALLOWED"
    log_info "Selection: cpu$CPU, lowest capacity class ($(printf '%s' "$CANDIDATES" | tr ' ' ',' | sed 's/,$//')), $why"
else
    cpu_in_list "$CPU" "$(printf '%s' "$ALLOWED" | tr ' ' ',')" ||
        test_result_finish FAIL "invalid --cpu $CPU: not one of the CPUs this test may use ($ALLOWED)"
    log_info "Selection: cpu$CPU (--cpu)"
fi

CAP=$(printf '%s\n' "$CAPS" | tr ',' '\n' | sed -n "s/^$CPU://p")
is_unsigned_number "$CAP" || CAP=1024
TARGET=$(awk -v c="$CAP" 'BEGIN { printf "%.1f", c * 0.8 }')
RATE_HI=$(awk -v c="$CAP" 'BEGIN { printf "%.6f", c / 1024 }')
FREF=""
FLOW=""
if POL=$(cpufreq_policy_of_cpu "$CPU"); then
    FREF=$(cpufreq_policy_ref_khz "$POL") || FREF=""
    FLOW=$(read_first_line "$POL/cpuinfo_min_freq")
    log_info "Policy ${POL##*/} of cpu$CPU: $(cpufreq_cpu_policy_state "$CPU" 2>/dev/null), reference ${FREF:-?} kHz (arch_scale_freq_ref), scaling_available_frequencies '$(read_first_line "$POL/scaling_available_frequencies")'"
    if is_unsigned_number "$FREF" && is_unsigned_number "$FLOW" && [ "$FLOW" -gt 0 ] && [ "$FLOW" -le "$FREF" ]; then
        RATE_LO=$(awk -v c="$CAP" -v lo="$FLOW" -v ref="$FREF" 'BEGIN { printf "%.6f", c / 1024 * lo / ref }')
    else
        RATE_LO=""
        sched_note_unavailable "cpuinfo_min_freq (${FLOW:-unreadable}) or the reference frequency (${FREF:-unreadable}) of ${POL##*/} is not usable, so the slowest PELT clock and the ramp bound are unknown; the ramp check did not run"
    fi
else
    POL=""
    RATE_LO=$RATE_HI
    log_info "cpu$CPU has no CPUFreq policy: arch_freq_scale stays at SCHED_CAPACITY_SCALE (drivers/base/arch_topology.c), so its PELT clock runs at capacity / 1024 of wall time"
fi
HZ_LINE=$(kernel_config_value CONFIG_HZ 2>/dev/null) || HZ_LINE=""
KERNEL_HZ=${HZ_LINE#CONFIG_HZ=}
is_unsigned_number "$KERNEL_HZ" && [ "$KERNEL_HZ" -gt 0 ] || KERNEL_HZ=100
TICK_MS=$(((1000 + KERNEL_HZ - 1) / KERNEL_HZ))
# Readings lag by up to a scheduler tick (a running task's util_avg is
# updated from entity_tick()) and by the sampling step; two of each plus
# 10 ms of wakeup slack.
MARGIN_MS=$((2 * TICK_MS + 2 * SAMPLE_MS + 10))
if [ -n "$POL" ]; then
    SLOW_AT="cpuinfo_min_freq $FLOW kHz"
else
    SLOW_AT="no CPUFreq policy, arch_freq_scale 1024"
fi
log_info "Bounds: util_avg crosses ${TARGET} (80% of capacity $CAP, fits_capacity()); PELT clock rate while busy between ${RATE_LO:-?} (${SLOW_AT}) and $RATE_HI (reference ${FREF:-?} kHz) of wall time; half-life 32.768 ms; margin ${MARGIN_MS} ms (HZ=$KERNEL_HZ${HZ_LINE:+ from the kernel config}, ${SAMPLE_MS} ms samples)"
if [ -n "$RATE_LO" ]; then
    WORST=$(sched_pelt_ramp_ms 0 "$TARGET" "$RATE_LO") || WORST=""
    if [ -n "$WORST" ] && ! decimal_compare "$(awk -v w="$WORST" -v m="$MARGIN_MS" 'BEGIN { print w * 1.2 + m }')" lt "$HEAVY_MS"; then
        test_result_finish FAIL "invalid --heavy-ms $HEAVY_MS: the ramp bound from util_avg 0 at cpuinfo_min_freq is ${WORST} ms + 20% + ${MARGIN_MS} ms, so the busy phase cannot show a slow ramp; raise --heavy-ms"
    fi
fi
UE_STATE=$(sched_feature_state UTIL_EST) || true
log_info "UTIL_EST scheduler feature: $UE_STATE (debugfs sched/features; unknown means unreadable, the feature defaults to enabled)"

# Let a pending NTP step land before the workload, not during it (the
# verdicts use monotonic time; this keeps the console timestamps steady).
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"
# The time budget starts after the sync wait.
START_S=$(get_monotonic_seconds)
CYCLE_S=$(((WARM_MS + HEAVY_MS + LIGHT_MS) / 1000 + 13))
BOUND=$(((WARM_MS + HEAVY_MS + LIGHT_MS) / 1000 + 30))
MARK=$(kernel_log_mark 2>/dev/null || true)
judged=0
attempt=0
est_seen=0
ramp_n=0
decay_n=0
est_n=0
est_t_n=0
warm_high=0
foreign_n=0
: >"$OUT_DIR/kpi.txt"
while [ "$judged" -lt "$ITERATIONS" ] && [ "$attempt" -lt $((ITERATIONS * 2)) ]; do
    elapsed=$(($(get_monotonic_seconds) - START_S))
    if [ $((elapsed + CYCLE_S)) -gt "$BUDGET_S" ]; then
        log_warn "time budget: ${elapsed} s used of --budget-s $BUDGET_S, a cycle can take ${CYCLE_S} s; no further cycle is started"
        break
    fi
    attempt=$((attempt + 1))
    out="$OUT_DIR/cycle$attempt.txt"
    if [ -n "$POL" ] && limited=$(cpufreq_policy_reach_below "$POL" 80); then
        log_warn "cycle $attempt not judged: ${POL##*/} of cpu$CPU cannot reach 80% of its reference frequency ($limited), so the policy, not PELT, would set the ramp; retrying in 5 s (a thermal cap may clear)"
        sleep 5
        continue
    fi
    log_info "Cycle $attempt: light ${WARM_MS} ms, busy ${HEAVY_MS} ms, light ${LIGHT_MS} ms, pinned to cpu$CPU"
    sched_load_client_run "$BOUND" "$out" "$OUT_DIR/cycle$attempt.err" phase \
        --start-cpus "$CPU" --cpus "$CPU" --caps "$CPU:$CAP" --warm-ms "$WARM_MS" \
        --heavy-ms "$HEAVY_MS" --light-ms "$LIGHT_MS" --sample-ms "$SAMPLE_MS" \
        --period-us $((PERIOD_MS * 1000)) --comm "$COMM" --quiet-max "$QUIET_MAX" \
        --busy-max 100 --light-window-ms "$LIGHT_WIN_MS"
    rc=$?
    line=$(grep '^PHASE ' "$out" | head -n 1)
    if [ "$rc" -ne 0 ] || [ -z "$line" ]; then
        log_file_tail_with_label CLIENT-ERR "$OUT_DIR/cycle$attempt.err" 5
        test_result_record FAIL "cycle $attempt: the workload on cpu$CPU failed (exit $rc): $(read_last_line "$OUT_DIR/cycle$attempt.err")"
        break
    fi
    quiet=$(grep '^QUIET ' "$out" | head -n 1)
    hshare=$(system_resource_field "$line" heavy_share)
    lshare=$(system_resource_field "$line" light_share)
    log_info "cycle $attempt: $quiet; task ran ${hshare} of the busy phase and ${lshare} of the light phase (-1 = unknown); end cpu $(system_resource_field "$line" heavy_end_cpu), migrations $(system_resource_field "$line" migrations)"
    if [ "$(system_resource_field "$quiet" ok)" = 0 ]; then
        log_warn "cycle $attempt not judged: no 0.5 s window with cpu$CPU at most ${QUIET_MAX}% busy within 10 s ($(system_resource_field "$quiet" busy)); retrying"
        continue
    fi
    if decimal_compare "$hshare" ge 0 && decimal_compare "$hshare" lt "$(awk -v m="$MIN_SHARE" 'BEGIN { print m / 100 }')"; then
        log_warn "cycle $attempt not judged: the busy task ran only ${hshare} of the busy phase on cpu$CPU (other tasks took the rest; util_avg grows only while it runs), below --min-share ${MIN_SHARE}%; retrying"
        continue
    fi
    tail_gap=$(sched_samples_lost_ms "$out" heavy "$HEAVY_MS" "$SAMPLE_MS" $((HEAVY_MS - TAIL_MS))) || tail_gap=""
    if [ -n "$tail_gap" ] && [ "$(system_resource_field "$tail_gap" gaps)" != 0 ]; then
        log_warn "cycle $attempt not judged: the busy task did not run for part of the last ${TAIL_MS} ms of the busy phase ($tail_gap), so util_avg and runnable_avg at the light-phase start do not show a full busy phase; retrying"
        continue
    fi
    win_busy=$(system_resource_field "$line" light_win_busy)
    win_share=$(system_resource_field "$line" light_win_share)
    win_ms=$(system_resource_field "$line" light_win_ms)
    foreign=""
    if decimal_compare "$win_busy" ge 0 && decimal_compare "$win_share" ge 0; then
        foreign=$(awk -v b="$win_busy" -v s="$win_share" 'BEGIN { f = b - 100 * s; if (f < 0) f = 0; printf "%.1f", f }')
        log_info "cycle $attempt light window: first ${win_ms} ms, cpu$CPU busy ${win_busy}% (/proc/stat), the task ran $(awk -v s="$win_share" 'BEGIN { printf "%.1f", 100 * s }')%, other tasks ${foreign}%"
    else
        log_info "cycle $attempt light window: CPU busy share unknown (light_win_busy=${win_busy:--} light_win_share=${win_share:--}), other load in the decay window cannot be excluded"
    fi
    if [ -n "$foreign" ] && decimal_compare "$foreign" gt "$FOREIGN_MAX"; then
        foreign_n=$((foreign_n + 1))
        log_warn "cycle $attempt not judged: other tasks ran ${foreign}% of cpu$CPU in the first ${win_ms} ms of the light phase (more than ${FOREIGN_MAX}%), which slows the decay of the sleeping task's util_avg and util_est (cfs_rq_clock_pelt()); retrying"
        continue
    fi

    # Readings the checks start from: util_avg at the end of the warm-up and
    # at the first busy sample, the busy value (median of the last 10 busy
    # samples) and the last busy sample.
    first=$(grep '^SAMPLE phase=heavy ' "$out" | head -n 1)
    u_first=$(system_resource_field "$first" util)
    u_warm=$(system_resource_field "$line" warm_end_util)
    hutil=$(system_resource_field "$line" heavy_end_util)
    u_last=$(system_resource_field "$(grep '^SAMPLE phase=heavy ' "$out" | tail -n 1)" util)
    if ! decimal_compare "$u_first" ge 0 || ! decimal_compare "$hutil" ge 0; then
        sched_note_unavailable "util_avg of the workload is unavailable: se.avg.util_avg is missing from /proc/<pid>/sched (kernel/sched/debug.c, which also backs debugfs sched/debug, so there is no other source), so the ramp and decay checks did not run"
        judged=$((judged + 1))
        break
    fi
    decimal_compare "$u_warm" ge 0 || u_warm=$u_first
    u0_lo=$u_first
    u0_hi=$u_first
    decimal_compare "$u_warm" lt "$u0_lo" && u0_lo=$u_warm
    decimal_compare "$u_warm" gt "$u0_hi" && u0_hi=$u_warm
    decimal_compare "$u_last" ge "$hutil" || u_last=$hutil
    if decimal_compare "$u0_hi" ge "$TARGET"; then
        # After --warm-ms (at least 500 ms, about 15 half-lives) of a load
        # that ran wshare of the time, util_avg read at an activation start
        # is at most 1024 * wshare plus what one activation adds: the series
        # forgets the earlier state (decay_load()).
        wshare=$(system_resource_field "$line" warm_share)
        wceil=""
        decimal_compare "$wshare" ge 0 && wceil=$(awk -v s="$wshare" 'BEGIN { printf "%.1f", 1024 * s + 32 }')
        if [ -n "$wceil" ] && decimal_compare "$u_warm" ge "$TARGET" && decimal_compare "$wceil" lt "$TARGET"; then
            judged=$((judged + 1))
            decay_n=$((decay_n + 1))
            test_result_record FAIL "cycle $attempt: util_avg on cpu$CPU is still $u_warm after the ${WARM_MS} ms light warm-up, in which the task ran ${wshare} of the time; PELT leaves at most $wceil (1024 x the run share + one activation), so util_avg did not decay; the ramp could not be judged"
        else
            warm_high=$((warm_high + 1))
            log_warn "cycle $attempt not judged: util_avg is already $u0_hi after the light warm-up (warm-up end $u_warm, first busy sample $u_first), at or above the ramp target $TARGET; the warm-up ran ${wshare:--1} of the time (-1 = unknown), so a decay defect cannot be told from other load; retrying"
        fi
        continue
    fi
    judged=$((judged + 1))

    # PELT ramp: the 100% busy task's util_avg climbs toward 1024 with a
    # 32.768 ms half-life of PELT time, which runs at capacity / 1024 times
    # arch_scale_freq_capacity() / 1024 of wall time. The fastest ramp is at
    # the reference frequency, the slowest at cpuinfo_min_freq.
    cross=$(sched_samples_first_cross "$out" heavy util ge "$TARGET")
    ramp_ms=$(system_resource_field "$cross" t_ms)
    fast=$(sched_pelt_ramp_ms "$u0_hi" "$TARGET" "$RATE_HI")
    lo=$(awk -v f="$fast" 'BEGIN { printf "%.1f", f * 0.8 }')
    # Time the task did not run before the crossing: util_avg does not grow
    # then and decays, and near the target climbing back takes up to
    # T / (1024 - T) times as long, so each lost ms adds 1024 / (1024 - T).
    lost=$(sched_samples_lost_ms "$out" heavy "${ramp_ms:-$HEAVY_MS}" "$SAMPLE_MS") || lost="lost_ms=0.0 gaps=0 longest_ms=0.0"
    lost_ms=$(system_resource_field "$lost" lost_ms)
    hi="-"
    slow=""
    if [ -n "$RATE_LO" ]; then
        slow=$(sched_pelt_ramp_ms "$u0_lo" "$TARGET" "$RATE_LO")
        hi=$(awk -v s="$slow" -v m="$MARGIN_MS" -v l="$lost_ms" -v t="$TARGET" 'BEGIN { printf "%.1f", s * 1.2 + m + l * 1024 / (1024 - t) }')
    fi
    log_info "cycle $attempt ramp: start util_avg $u0_lo (warm-up end $u_warm, first busy sample $u_first), crossing ${ramp_ms:-none} ms; fastest $fast ms (reference frequency), slowest ${slow:-?} ms (cpuinfo_min_freq); time not run before the crossing: $lost"
    log_info "cycle $attempt busy-phase samples up to the crossing (t_ms cpu util_avg util_est):"
    sched_samples_compact "$out" heavy 8 "$(awk -v r="${ramp_ms:-$HEAVY_MS}" 'BEGIN { print r + 40 }')" >"$OUT_DIR/cycle$attempt-heavy.txt" || true
    log_file_with_label HEAVY "$OUT_DIR/cycle$attempt-heavy.txt" 120
    speed="-"
    if [ -n "$ramp_ms" ] && decimal_compare "$ramp_ms" gt 0; then
        speed=$(awk -v f="$fast" -v r="$ramp_ms" 'BEGIN { printf "%.0f", 100 * f / r }')
    fi
    if [ -z "$RATE_LO" ]; then
        :
    elif [ -z "$ramp_ms" ] && decimal_compare "$hi" ge "$HEAVY_MS"; then
        log_warn "cycle $attempt ramp not judged: util_avg stayed below $TARGET for the ${HEAVY_MS} ms busy phase, but with $lost_ms ms not run the bound is $hi ms, longer than the phase"
    elif [ -z "$ramp_ms" ]; then
        ramp_n=$((ramp_n + 1))
        test_result_record FAIL "cycle $attempt: util_avg of the busy task on cpu$CPU never reached $TARGET (80% of capacity $CAP) in ${HEAVY_MS} ms; it ended at $hutil (start $u0_lo). The PELT bound ($SLOW_AT) is $hi ms; policy: $(policy_now)"
    elif decimal_compare "$ramp_ms" lt "$lo"; then
        ramp_n=$((ramp_n + 1))
        test_result_record FAIL "cycle $attempt: util_avg on cpu$CPU reached $(system_resource_field "$cross" value) after $ramp_ms ms, faster than PELT allows: from $u0_hi at capacity $CAP and the reference frequency the 32.768 ms half-life needs $fast ms (lower bound $lo ms = 80%)"
    elif decimal_compare "$ramp_ms" gt "$hi"; then
        ramp_n=$((ramp_n + 1))
        test_result_record FAIL "cycle $attempt: util_avg on cpu$CPU took $ramp_ms ms to reach $TARGET, beyond the PELT bound $hi ms (from $u0_lo at capacity $CAP, $SLOW_AT: $slow ms, +20% + ${MARGIN_MS} ms + $lost_ms ms not run); policy: $(policy_now)"
    else
        ramp_n=$((ramp_n + 1))
        test_result_record PASS "cycle $attempt: util_avg on cpu$CPU rose from $u0_lo to $(system_resource_field "$cross" value) (>= $TARGET, 80% of capacity $CAP) in $ramp_ms ms, within the PELT bounds [$lo, $hi] ms; implied average frequency ${speed}% of the reference"
    fi

    # PELT decay: the light task runs a small share of the time (lshare), so
    # its util_avg decays toward at most 1024 * lshare. It starts from the
    # first light sample, read before the first sleep: that is the value the
    # decay runs from and util_est resets to.
    u_l0=$(system_resource_field "$(grep '^SAMPLE phase=light ' "$out" | head -n 1)" util)
    log_info "cycle $attempt light-phase samples (t_ms cpu util_avg util_est):"
    sched_samples_compact "$out" light 16 400 >"$OUT_DIR/cycle$attempt-light.txt" || true
    log_file_with_label LIGHT "$OUT_DIR/cycle$attempt-light.txt" 40
    if ! decimal_compare "$u_l0" ge 0; then
        sched_note_unavailable "the light phase has no util_avg sample, so the decay and util_est checks did not run"
        continue
    fi
    quarter=$(awk -v h="$u_l0" 'BEGIN { printf "%.1f", h / 4 }')
    dcross=$(sched_samples_first_cross "$out" light util le "$quarter")
    decay_ms=$(system_resource_field "$dcross" t_ms)
    dlo=$(sched_pelt_decay_ms "$u_l0" "$quarter" 0) || dlo=""
    dlo=$(awk -v d="${dlo:-0}" 'BEGIN { printf "%.1f", d * 0.8 }')
    sat=1
    if decimal_compare "$u_l0" lt "$SAT_UTIL"; then
        sat=0
        log_info "cycle $attempt decay lower bound not applied: util_avg started the light phase at $u_l0, below $SAT_UTIL (util_sum >= 47791490 holds for every period_contrib only from util_avg 1023), so the rq may not have saturated in the busy phase; update_idle_rq_clock_pelt() (kernel/sched/pelt.h) then moves clock_pelt to clock_task at the first idle and util_avg drops at once; the upper bound is still judged"
    fi
    floor=""
    dhi="-"
    if decimal_compare "$lshare" ge 0; then
        floor=$(awk -v s="$lshare" 'BEGIN { printf "%.1f", 1024 * s }')
        if dslow=$(sched_pelt_decay_ms "$u_l0" "$quarter" "$floor"); then
            dhi=$(awk -v s="$dslow" -v m="$MARGIN_MS" -v p="$PERIOD_MS" 'BEGIN { printf "%.1f", s * 1.2 + m + p }')
        fi
    fi
    log_info "cycle $attempt decay: light-phase start util_avg $u_l0 (busy median $hutil), quarter $quarter, crossing ${decay_ms:-none} ms; bounds [${dlo}, ${dhi}] ms (light load ran ${lshare} of the time, level ${floor:-?})"
    if [ -z "$floor" ]; then
        sched_note_unavailable "the light-phase run share of the task is unknown (no se.sum_exec_runtime in /proc/self/schedstat or /proc/self/sched), so the decay bound could not be computed"
    elif [ "$dhi" = "-" ]; then
        log_warn "cycle $attempt decay not judged: the light load ran ${lshare} of the time, so util_avg settles near $floor, not below a quarter ($quarter) of the light-phase start value $u_l0"
    elif [ -z "$decay_ms" ]; then
        decay_n=$((decay_n + 1))
        test_result_record FAIL "cycle $attempt: util_avg on cpu$CPU is still above $quarter (a quarter of the light-phase start value $u_l0) after ${LIGHT_MS} ms of light load (last $(system_resource_field "$line" light_end_util)); the PELT bound is $dhi ms"
    elif [ "$sat" = 1 ] && decimal_compare "$decay_ms" lt "$dlo"; then
        decay_n=$((decay_n + 1))
        test_result_record FAIL "cycle $attempt: util_avg on cpu$CPU fell from $u_l0 to $(system_resource_field "$dcross" value) in $decay_ms ms, faster than two 32.768 ms half-lives allow (lower bound $dlo ms = 80%)"
    elif decimal_compare "$decay_ms" gt "$dhi"; then
        decay_n=$((decay_n + 1))
        test_result_record FAIL "cycle $attempt: util_avg on cpu$CPU took $decay_ms ms to fall from $u_l0 to $quarter, beyond the PELT bound $dhi ms (toward the light-load level $floor: $dslow ms, +20% + ${MARGIN_MS} ms + one ${PERIOD_MS} ms period)"
    else
        decay_n=$((decay_n + 1))
        [ "$sat" = 1 ] || dlo="-"
        test_result_record PASS "cycle $attempt: util_avg on cpu$CPU fell from $u_l0 to $(system_resource_field "$dcross" value) (<= $quarter) in $decay_ms ms, within the PELT bounds [$dlo, $dhi] ms (light load ran ${lshare} of the time)"
    fi

    # util_est (kernel/sched/fair.c util_est_update()): the first sleeping
    # dequeue after the busy phase resets the EWMA up to util_avg, later
    # ones move it a quarter of the way down, so it never drops below the
    # util_avg the next activation starts with, and reaches the quarter
    # later than util_avg. A decrease is skipped while the task's
    # runnable_avg is more than UTIL_EST_MARGIN above its util_avg.
    est_ms="-"
    if [ "$(sched_samples_first_cross "$out" light est ge 0 >/dev/null; echo $?)" = 0 ]; then
        est_seen=1
        # The reset copies util_avg at a sleeping dequeue: at the first
        # activation (DEQUEUE_SLEEP), or a later one when the first saw no
        # PELT change (UTIL_AVG_UNCHANGED).
        ereset=$(sched_samples_est_reset "$out" light 10 3) || ereset=""
        reset_t=$(system_resource_field "$ereset" t_ms)
        ecross=""
        [ -z "$ereset" ] || ecross=$(sched_samples_first_cross "$out" light est le "$quarter" "$reset_t")
        est_ms=$(system_resource_field "$ecross" t_ms)
        ehi="-"
        if [ -n "$floor" ] && eslow=$(sched_util_est_decay_ms "$u_l0" "$quarter" "$floor" "$PERIOD_MS"); then
            ehi=$(awk -v s="$eslow" -v m="$MARGIN_MS" -v p="$PERIOD_MS" 'BEGIN { printf "%.1f", s * 1.2 + m + p }')
        fi
        # From the reset sample to the util_avg crossing: in that window
        # util_avg falls by far more than one activation adds.
        lag=""
        [ -z "$ereset" ] || lag=$(sched_samples_est_below_util "$out" light "$reset_t" 10 "${decay_ms:-$LIGHT_MS}") || lag=""
        # A dequeue at which runnable_avg holds the EWMA leaves it unchanged
        # for one activation (fair.c util_est_update()). util_avg keeps
        # falling, so each later step is at least as large: one hold delays
        # the crossing by at most one period.
        held=""
        [ -z "$ereset" ] || held=$(sched_samples_util_est_held "$out" light "$reset_t" "${est_ms:-$LIGHT_MS}" 10) || held=""
        held_n=$(system_resource_field "$held" held)
        is_unsigned_number "$held_n" || held_n=0
        if [ -z "$held" ]; then
            hold_note="; runnable_avg not shown, so an EWMA hold cannot be excluded"
        elif [ "$held_n" = 0 ]; then
            hold_note="; runnable_avg never held the EWMA ($(system_resource_field "$held" checked) samples)"
        else
            hold_note="; bound extended by $held_n x ${PERIOD_MS} ms for the activations at which runnable_avg held the EWMA (first at $(system_resource_field "$held" first_t_ms) ms: runnable_avg $(system_resource_field "$held" first_run) > util_avg $(system_resource_field "$held" first_util) + 10)"
        fi
        [ "$ehi" = "-" ] || ehi=$(awk -v e="$ehi" -v n="$held_n" -v p="$PERIOD_MS" 'BEGIN { printf "%.1f", e + n * p }')
        if [ "$UE_STATE" = disabled ]; then
            log_info "cycle $attempt util_est not judged: NO_UTIL_EST is set in debugfs sched/features"
        elif [ -z "$ereset" ]; then
            est_n=$((est_n + 1))
            test_result_record FAIL "cycle $attempt: util_est on cpu$CPU did not rise to the util_avg of any of the first three light activations (light-phase start util_avg $u_l0, util_est $(system_resource_field "$(grep '^SAMPLE phase=light ' "$out" | sed -n 4p)" est) at the fourth); util_est_update() resets it to util_avg at a sleeping dequeue (is NO_UTIL_EST set? sched/features reads $UE_STATE)"
        elif [ -n "$lag" ] && [ "$(system_resource_field "$lag" below)" != 0 ]; then
            est_n=$((est_n + 1))
            test_result_record FAIL "cycle $attempt: util_est on cpu$CPU fell below util_avg by more than UTIL_EST_MARGIN (10) in $(system_resource_field "$lag" below) of $(system_resource_field "$lag" checked) light samples from the reset at $reset_t ms (worst at $(system_resource_field "$lag" worst_t_ms) ms: util_avg $(system_resource_field "$lag" worst_util), util_est $(system_resource_field "$lag" worst_est)); util_est_update() only smooths decreases"
        elif [ "$ehi" = "-" ]; then
            est_n=$((est_n + 1))
            log_info "cycle $attempt util_est decay not judged: no bound (light-phase run share ${lshare}, level ${floor:-unknown})"
            test_result_record PASS "cycle $attempt: util_est on cpu$CPU reset to $(system_resource_field "$ereset" value) at activation $(system_resource_field "$ereset" activation) ($reset_t ms) and stayed at or above util_avg ($(system_resource_field "$lag" checked) samples); its decay was not timed"
        elif [ -z "$est_ms" ]; then
            est_n=$((est_n + 1))
            est_t_n=$((est_t_n + 1))
            test_result_record FAIL "cycle $attempt: util_est on cpu$CPU is still above $quarter after ${LIGHT_MS} ms of light load (last $(system_resource_field "$line" light_end_est)); the EWMA bound is $ehi ms$hold_note"
        elif decimal_compare "$est_ms" gt "$ehi"; then
            est_n=$((est_n + 1))
            est_t_n=$((est_t_n + 1))
            test_result_record FAIL "cycle $attempt: util_est on cpu$CPU took $est_ms ms to fall to $quarter, beyond the EWMA bound $ehi ms (replayed util_est_update() every ${PERIOD_MS} ms: $eslow ms, +20% + ${MARGIN_MS} ms + one period)$hold_note"
        else
            est_n=$((est_n + 1))
            est_t_n=$((est_t_n + 1))
            test_result_record PASS "cycle $attempt: util_est on cpu$CPU reset to $(system_resource_field "$ereset" value) at activation $(system_resource_field "$ereset" activation) ($reset_t ms), stayed at or above util_avg ($(system_resource_field "$lag" checked) samples) and fell to $(system_resource_field "$ecross" value) (<= $quarter) in $est_ms ms, within the EWMA bound $ehi ms$hold_note"
        fi
    else
        log_info "cycle $attempt: util_est not available (no se.avg.util_est or se.avg.util_est.ewma in /proc/<pid>/sched), not judged"
    fi
    printf 'cycle=%s cpu=%s ramp_ms=%s ramp_lo=%s ramp_hi=%s ramp_speed_pct=%s u0=%s busy_util=%s light_start_util=%s decay_ms=%s decay_lo=%s decay_hi=%s est_decay_ms=%s heavy_share=%s light_share=%s\n' \
        "$attempt" "$CPU" "${ramp_ms:--1}" "$lo" "$hi" "$speed" "$u0_lo" "$hutil" "$u_l0" "${decay_ms:--1}" "$dlo" "$dhi" "${est_ms:--1}" "$hshare" "$lshare" >>"$OUT_DIR/kpi.txt"
done

log_info "KPI per cycle:"
log_file_with_label KPI "$OUT_DIR/kpi.txt"
sched_kpi_summary "$OUT_DIR/kpi.txt" ramp_ms ramp_speed_pct busy_util decay_ms est_decay_ms
[ "$est_seen" = 1 ] || log_info "util_est was not exposed in any judged cycle"
sched_kernel_fault_check "$MARK" "$OUT_DIR" scheduler || true

log_info "Verdicts: $judged judged cycles in $attempt attempts; ramp $ramp_n, decay $decay_n, util_est $est_n (decay timed $est_t_n)"
if [ -n "$SCHED_UNAVAILABLE" ]; then
    test_result_finish_skip_unless_failed "$SCHED_UNAVAILABLE"
fi
if [ "$judged" -eq 0 ]; then
    warm_note=""
    [ "$foreign_n" -eq 0 ] || warm_note=", other tasks took more than ${FOREIGN_MAX}% of the CPU early in the light phase ($foreign_n attempts)"
    [ "$warm_high" -eq 0 ] || warm_note="$warm_note, util_avg stayed at or above the ramp target after the warm-up ($warm_high attempts, with the warm-up run share unknown or too high to call it a decay defect)"
    test_result_finish_skip_unless_failed "no cycle could be judged in $attempt attempts on cpu$CPU: other load kept it busy or preempted the end of the busy phase, its policy could not reach 80% of the reference frequency${warm_note}, or the time budget ran out (see the cycle lines above)"
fi
[ "$judged" -ge "$ITERATIONS" ] || log_warn "only $judged of $ITERATIONS cycles were judged in $attempt attempts"
if [ "$ramp_n" -eq 0 ]; then
    test_result_finish_skip_unless_failed "no ramp verdict in $judged judged cycles on cpu$CPU: util_avg never crossed $TARGET within a busy phase shorter than its PELT bound (see the ramp lines above; raise --heavy-ms)"
fi
if [ "$decay_n" -eq 0 ]; then
    test_result_finish_skip_unless_failed "no decay verdict in $judged judged cycles on cpu$CPU: the light load ran too large a share of the time for util_avg to fall to a quarter (see the decay lines above)"
fi
if [ "$est_seen" = 1 ] && [ "$UE_STATE" != disabled ] && [ "$est_t_n" -eq 0 ]; then
    test_result_finish_skip_unless_failed "util_est is exposed but its decay was never timed in $judged judged cycles on cpu$CPU: the light load ran too large a share of the time for a bound (see the util_est lines above)"
fi
test_result_finish
