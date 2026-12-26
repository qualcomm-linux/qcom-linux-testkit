#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Robustly find and source init_env
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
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

# Only source if not already loaded (idempotent)
if [ -z "$__INIT_ENV_LOADED" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
fi
# Always source functestlib.sh, using $TOOLS exported by init_env
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_memlat.sh"

# Checks that an idle system does not hold its memory-latency votes at the
# top level. With no test load, after --settle-s, every vote is sampled once a
# second for --window-s while the CPU idle time is measured. A vote whose
# median idle sample sits at its top level (the bus held at its maximum for
# at least half of the window) while its CPUs were idle is FAIL.
# The top and floor levels are measured, not assumed: on the CPU OPP path
# each policy is then pinned at its highest and at its lowest frequency, on
# the devfreq path they are the ends of available_frequencies. On the CPU OPP
# path each policy is sampled in its own window from a CPU of another policy.

TESTNAME="Memlat_Idle_Vote_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
SETTLE_S=10
WINDOW_S=20
MAX_BUSY_PCT=20

usage() {
    printf '%s\n' "Usage: $0 [options]" \
        "  --settle-s N       quiet time before sampling, 0 to 600, default $SETTLE_S" \
        "  --window-s N       idle sampling window, 5 to 600, default $WINDOW_S" \
        "  --max-busy-pct N   CPU busy percent above which a policy is not idle, 1 to 100, default $MAX_BUSY_PCT"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --settle-s|--window-s|--max-busy-pct)
            if [ "$#" -lt 2 ]; then
                usage >&2
                exit 2
            fi
            case "$1" in
                --settle-s) SETTLE_S=$2 ;;
                --window-s) WINDOW_S=$2 ;;
                --max-busy-pct) MAX_BUSY_PCT=$2 ;;
            esac
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            log_error "Unknown argument: $1"
            usage >&2
            exit 2
            ;;
    esac
done

SAVED_RANGES=""
TRACE_DIR=""
IDLE_LEAK_START=""
IDLE_LEAK_CPUS=""
IDLE_LEAK_NOTE=""

# cleanup
# Gives every pinned policy its original range back. Returns 1 when a range
# cannot be written.
# shellcheck disable=SC2317
cleanup() {
    cl_rc=0
    for cl_entry in $SAVED_RANGES; do
        cl_dir=${cl_entry%%=*}
        cl_range=${cl_entry#*=}
        if ! cpufreq_policy_set_range "$cl_dir" "${cl_range%:*}" "${cl_range#*:}"; then
            log_fail "Cleanup could not restore $cl_dir to ${cl_range%:*}..${cl_range#*:} kHz"
            cl_rc=1
        fi
    done
    if [ -n "$TRACE_DIR" ] && ! tracefs_instance_remove "$TRACE_DIR"; then
        log_warn "Cleanup could not remove the trace instance $TRACE_DIR"
    fi
    TRACE_DIR=""
    return "$cl_rc"
}

# cpu_busy_snapshot
# Print "<cpu> <busy-ticks> <total-ticks>" per CPU from /proc/stat.
# shellcheck disable=SC2317
cpu_busy_snapshot() {
    awk '$1 ~ /^cpu[0-9]+$/ {
        t = 0
        for (i = 2; i <= NF; i++) t += $i
        idle = $5 + $6
        print substr($1, 4), t - idle, t
    }' /proc/stat 2>/dev/null
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finalize FAIL "$TESTNAME FAIL: interrupted by a signal"; exit 130' HUP INT TERM

log_info "-----------------------------------------------------------------------------------------"
log_info "-------------------Starting $TESTNAME Testcase----------------------------"

is_decimal_in_range "$SETTLE_S" 0 600 ||
    test_result_finish FAIL "$TESTNAME FAIL: --settle-s must be an integer from 0 to 600, got '$SETTLE_S'"
is_decimal_in_range "$WINDOW_S" 5 600 ||
    test_result_finish FAIL "$TESTNAME FAIL: --window-s must be an integer from 5 to 600, got '$WINDOW_S'"
is_decimal_in_range "$MAX_BUSY_PCT" 1 100 ||
    test_result_finish FAIL "$TESTNAME FAIL: --max-busy-pct must be an integer from 1 to 100, got '$MAX_BUSY_PCT'"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr readlink; then
    test_result_finish SKIP "$TESTNAME SKIP: base utilities (awk grep sed sort tr readlink) are missing from the image"
fi

OUT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory under $SCRIPT_DIR/results"
log_info "Evidence: $OUT_DIR"
samples_file="$OUT_DIR/samples.txt"
: >"$samples_file"

memlat_path_discover
case $? in
    0) ;;
    1) test_result_finish FAIL "$TESTNAME FAIL: $MEMLAT_REASON" ;;
    *) test_result_finish SKIP "$TESTNAME SKIP: $MEMLAT_REASON" ;;
esac
memlat_policies >"$OUT_DIR/policies.txt" ||
    test_result_finish SKIP "$TESTNAME SKIP: no CPUFreq policy with an online CPU"
log_info "[MEMLAT-IDLE] kernel=$(uname -r 2>/dev/null) machine=$MEMLAT_MACHINE mode=$MEMLAT_MODE devfreq='$MEMLAT_DEVICES' cpu_consumers='$MEMLAT_CPU_CONSUMERS' settle=${SETTLE_S}s window=${WINDOW_S}s"
# The CPUFreq state behind the CPU OPP votes: an idle cluster keeps its last
# request, so the governor and range decide what an idle vote can be.
while read -r policy _ related; do
    pdir=/sys/devices/system/cpu/cpufreq/$policy
    printf '%s cpus=%s governor=%s min=%s max=%s cur=%s kHz\n' "$policy" "$related" \
        "$(read_first_line "$pdir/scaling_governor")" "$(read_first_line "$pdir/scaling_min_freq")" \
        "$(read_first_line "$pdir/scaling_max_freq")" "$(read_first_line "$pdir/scaling_cur_freq")"
done <"$OUT_DIR/policies.txt" >"$OUT_DIR/cpufreq-before.txt"
log_file_with_label "CPUFreq policies before the idle window" "$OUT_DIR/cpufreq-before.txt" 40
log_mark=$(kernel_log_mark 2>/dev/null || true)

# idle_sample_builtin
# For phase ISB_PHASE and consumer ISB_CONSUMER print one "<phase> <consumer>@<node> <peak> <ms>" line per node the
# consumer votes on, plus "node:<node>" aggregates, as memlat_sample does, but
# parse interconnect_summary with shell builtins only so sampling starts no
# process. Returns 1 when the consumer has no request.
# shellcheck disable=SC2317
idle_sample_builtin() {
    monotonic_ms_now
    isb_node=""
    isb_peak=""
    isb_seen=" "
    isb_rc=1
    set -f
    while IFS= read -r isb_line; do
        # shellcheck disable=SC2086 # split the summary line into its fields
        set -- $isb_line
        case "$isb_line" in
            ' '*|'	'*)
                ;;
            *)
                isb_node=""
                if [ "$#" -eq 3 ]; then
                    isb_node=$1
                    isb_peak=$3
                fi
                continue
                ;;
        esac
        if [ -z "$isb_node" ] || [ "$#" -ne 4 ] || [ "$1" != "$ISB_CONSUMER" ]; then
            continue
        fi
        case "$4" in
            ''|*[!0-9]*) continue ;;
        esac
        printf '%s %s@%s %s %s\n' "$ISB_PHASE" "$1" "$isb_node" "$4" "$MONOTONIC_MS"
        case "$isb_seen" in
            *" $isb_node "*) ;;
            *)
                printf '%s node:%s %s %s\n' "$ISB_PHASE" "$isb_node" "$isb_peak" "$MONOTONIC_MS"
                isb_seen="$isb_seen$isb_node "
                ;;
        esac
        isb_rc=0
    done <"$MEMLAT_ICC_DIR/interconnect_summary"
    set +f
    return "$isb_rc"
}

# idle_trace_start <related-cpus>
# Before the settle period of a CPU OPP policy: limit the instance's events to
# the policy's CPUs (sched_switch by the CPU it ran on, wakeups by target_cpu,
# frequency events by cpu_id), clear it, start it and mark the settle phase.
# The settle phase shows what ran on the cluster, and which frequency it
# requested, just before the idle window. Filters the kernel rejects are
# cleared; the summary filters the same way.
# shellcheck disable=SC2317
idle_trace_start() {
    [ -n "$TRACE_DIR" ] || return 0
    printf '0\n' >"$TRACE_DIR/tracing_on" 2>/dev/null || true
    for its_ev in power/cpu_frequency:cpu_id power/cpu_frequency_limits:cpu_id \
        sched/sched_switch:CPU sched/sched_wakeup:target_cpu sched/sched_wakeup_new:target_cpu; do
        its_file="$TRACE_DIR/events/${its_ev%%:*}/filter"
        [ -w "$its_file" ] || continue
        its_expr=$(printf '%s\n' "$1" | awk -F, -v f="${its_ev#*:}" '{ for (i = 1; i <= NF; i++) printf "%s%s == %s", (i > 1 ? " || " : ""), f, $i; print "" }')
        if ! printf '%s\n' "$its_expr" >"$its_file" 2>/dev/null; then
            printf '0\n' >"$its_file" 2>/dev/null || true
        fi
    done
    : >"$TRACE_DIR/trace" 2>/dev/null || true
    printf '1\n' >"$TRACE_DIR/tracing_on" 2>/dev/null || true
    printf '%s settle\n' "$IDLE_MARK" >"$TRACE_DIR/trace_marker" 2>/dev/null || true
}

# idle_policy_state <policy-dir> <phase>
# Print what bounds the policy's frequency requests: the range, the CPUs,
# schedutil's rate limit and boost.
# shellcheck disable=SC2317
idle_policy_state() {
    ips_rate=$(read_first_line "$1/schedutil/rate_limit_us")
    [ -n "$ips_rate" ] || ips_rate=$(read_first_line /sys/devices/system/cpu/cpufreq/schedutil/rate_limit_us)
    ips_boost=$(read_first_line "$1/boost")
    log_info "$2: policy state: related_cpus $(read_first_line "$1/related_cpus"), affected_cpus $(read_first_line "$1/affected_cpus"), scaling_min/max/cur $(read_first_line "$1/scaling_min_freq")/$(read_first_line "$1/scaling_max_freq")/$(read_first_line "$1/scaling_cur_freq") kHz, cpuinfo_min/max $(read_first_line "$1/cpuinfo_min_freq")/$(read_first_line "$1/cpuinfo_max_freq") kHz, governor $(read_first_line "$1/scaling_governor"), rate_limit_us ${ips_rate:-n/a}, cpufreq boost ${IDLE_BOOST:-n/a}, policy boost ${ips_boost:-n/a}"
}

# idle_sched_util <related-cpus> <label>
# Print each CPU's run-queue state from the scheduler's debugfs dump (the
# utilisation schedutil reads, with the CPU capacity) and keep the highest
# root cfs util_avg in IDLE_UTIL_MAX. IDLE_LEAK_CPUS lists the CPUs whose
# root cfs h_nr_runnable exceeds h_nr_queued while nr_running is 0: a task
# cannot be runnable without being queued, and schedutil reads the runnable
# count through runnable_avg, so such a CPU looks fully loaded while idle.
# shellcheck disable=SC2317
idle_sched_util() {
    IDLE_UTIL_MAX=""
    IDLE_LEAK_CPUS=""
    if isu_lines=$(sched_debug_cpu_util "$1") && [ -n "$isu_lines" ]; then
        isu_cap=""
        for isu_cpu in $(printf '%s\n' "$1" | tr ',' ' '); do
            isu_cap="$isu_cap cpu$isu_cpu=$(read_first_line "/sys/devices/system/cpu/cpu$isu_cpu/cpu_capacity")"
        done
        log_info "$2 run queues (sched/debug; cpu_capacity$isu_cap): $(printf '%s\n' "$isu_lines" | awk '{ printf "%s%s", sep, $0; sep = "; " }')"
        IDLE_UTIL_MAX=$(printf '%s\n' "$isu_lines" | awk '{ for (i = 1; i < NF; i++) if ($i == "cfs_util_avg" && $(i + 1) + 0 > m) m = $(i + 1) + 0 } END { print m + 0 }')
        IDLE_LEAK_CPUS=$(printf '%s\n' "$isu_lines" | awk '
            function num(k,   i) {
                for (i = 2; i < NF; i++) if ($i == k && $(i + 1) ~ /^[0-9]+$/) return $(i + 1)
                return ""
            }
            {
                nr = num("nr_running"); hr = num("cfs_h_nr_runnable"); hq = num("cfs_h_nr_queued")
                if (nr == "" || hr == "" || hq == "") next
                if (nr + 0 == 0 && hr + 0 > hq + 0) {
                    printf "%s%s(h_nr_runnable %s, h_nr_queued %s, runnable_avg %s, util_avg %s)", sep, $1, hr, hq, num("cfs_runnable_avg"), num("cfs_util_avg")
                    sep = " "
                }
            }')
        log_info "$2: root cfs h_nr_runnable > h_nr_queued with nr_running 0 on: ${IDLE_LEAK_CPUS:-none}"
    else
        log_info "$2 run queues: sched/debug is not readable (debugfs or CONFIG_SCHED_DEBUG), utilisation not recorded"
    fi
}

# idle_freq_evidence_start <policy-dir> <related-cpus> <phase>
# After the settle period: save the policy's cpufreq stats/time_in_state,
# print the run queues and mark the start of the idle window in the trace.
# This runs from the sampler's CPU, outside the judged policy.
# shellcheck disable=SC2317
idle_freq_evidence_start() {
    [ -n "$1" ] || return 0
    idle_sched_util "$2" "$3 window start"
    : >"$OUT_DIR/tis-before.txt"
    [ -r "$1/stats/time_in_state" ] && cat "$1/stats/time_in_state" >"$OUT_DIR/tis-before.txt" 2>/dev/null
    IDLE_LEAK_START=$IDLE_LEAK_CPUS
    [ -z "$TRACE_DIR" ] || printf '%s window\n' "$IDLE_MARK" >"$TRACE_DIR/trace_marker" 2>/dev/null || true
}

# idle_task_label <pid> <prio> <comm>
# Print "comm/pid (class, kthread|user|exited)"; class is DL, RT<prio> or CFS.
# shellcheck disable=SC2317
idle_task_label() {
    if [ "$2" -lt 0 ]; then
        itl_class=DL
    elif [ "$2" -lt 100 ]; then
        itl_class="RT prio $2"
    else
        itl_class=CFS
    fi
    task_is_kthread "$1"
    case $? in
        0) itl_kind=kthread ;;
        1) itl_kind=user ;;
        *) itl_kind=exited ;;
    esac
    printf '%s/%s (%s, %s)' "$3" "$1" "$itl_class" "$itl_kind"
}

# idle_task_uclamp <pid>
# Print " [policy P, uclamp.min/max R/R, effective E/E]" from /proc/<pid>/sched
# when the task still exists and the kernel reports uclamp there.
# shellcheck disable=SC2317
idle_task_uclamp() {
    [ -r "/proc/${1:-x}/sched" ] || return 0
    awk -F: '{ k = $1; v = $2; gsub(/^ +| +$/, "", k); gsub(/ /, "", v) }
        k == "policy" { p = v }
        k == "uclamp.min" { a = v }
        k == "uclamp.max" { b = v }
        k == "effective uclamp.min" { c = v }
        k == "effective uclamp.max" { d = v }
        END { if (p != "" || a != "") printf " [policy %s, uclamp.min/max %s/%s, effective %s/%s]", p, a, b, c, d }' "/proc/$1/sched" 2>/dev/null
}

# idle_sched_evidence <summary-file> <related-cpus> <phase>
# Print, for the settle period and the idle window, the tasks that ran on and
# were woken onto the policy's CPUs (top 5 by runtime and by wakeups), the
# last task switched in, the RT and deadline runtime and the frequency
# events, then one line naming what the governor had to act on. Sets
# IDLE_SCHED_NOTE for the verdict, IDLE_CAUSE to none, rt-user, rt-kernel or
# tasks and IDLE_CAUSE_TASKS to the tasks behind it.
# shellcheck disable=SC2317
idle_sched_evidence() {
    IDLE_SCHED_NOTE=""
    IDLE_CAUSE=""
    IDLE_CAUSE_TASKS=""
    ise_tab=$(printf '\t')
    for ise_ph in settle window; do
        ise_dur=$(awk -F'\t' -v p="$ise_ph" '$1 == "P" && $2 == p { print int($3 / 1000) }' "$1")
        ise_s=$(awk -F'\t' -v p="$ise_ph" '$1 == "S" && $2 == p { printf "%d task switch-in(s), %d wakeup(s), runtime %.1f ms (RT %.1f ms, deadline %.1f ms)", $3, $4, $5 / 1000, $6 / 1000, $7 / 1000 }' "$1")
        log_info "$3 $ise_ph (${ise_dur:-0} ms) on cpus $2: ${ise_s:-no sched event}"
        ise_top=""
        while IFS="$ise_tab" read -r _ _ ise_pid ise_rt ise_sw ise_prio ise_comm; do
            [ -n "$ise_pid" ] || continue
            ise_top="$ise_top${ise_top:+; }$(idle_task_label "$ise_pid" "$ise_prio" "$ise_comm") $(awk -v v="$ise_rt" 'BEGIN { printf "%.1f", v / 1000 }') ms x$ise_sw$(idle_task_uclamp "$ise_pid")"
        done <<EOT
$(awk -F'\t' -v p="$ise_ph" '$1 == "R" && $2 == p' "$1" | sort -t "$ise_tab" -k4,4nr | head -n 5)
EOT
        [ -z "$ise_top" ] || log_info "$3 $ise_ph top runtime: $ise_top"
        ise_wtop=""
        while IFS="$ise_tab" read -r _ _ ise_pid ise_n ise_prio ise_waker ise_comm; do
            [ -n "$ise_pid" ] || continue
            ise_wtop="$ise_wtop${ise_wtop:+; }$(idle_task_label "$ise_pid" "$ise_prio" "$ise_comm") x$ise_n by $ise_waker"
        done <<EOT
$(awk -F'\t' -v p="$ise_ph" '$1 == "W" && $2 == p' "$1" | sort -t "$ise_tab" -k4,4nr | head -n 5)
EOT
        [ -z "$ise_wtop" ] || log_info "$3 $ise_ph top wakeups: $ise_wtop"
        ise_last=$(awk -F'\t' -v p="$ise_ph" '$1 == "L" && $2 == p { printf "%s\t%s\t%s\t%d", $4, $5, $6, $3 / 1000 }' "$1")
        if [ -n "$ise_last" ]; then
            IFS="$ise_tab" read -r ise_pid ise_prio ise_comm ise_gap <<EOT
$ise_last
EOT
            log_info "$3 $ise_ph: last task switched in: $(idle_task_label "$ise_pid" "$ise_prio" "$ise_comm"), $ise_gap ms before the $ise_ph ended"
        fi
        awk -F'\t' -v p="$ise_ph" '$1 == "F" && $2 == p { printf "%s %s %s\n", $3, $4, $5 }' "$1" >"$OUT_DIR/freq-events.txt"
        ise_nf=$(awk 'END { print NR }' "$OUT_DIR/freq-events.txt")
        if [ "$ise_nf" -gt 0 ]; then
            log_info "$3 $ise_ph: $ise_nf frequency event(s) (seconds, event, fields):"
            log_file_with_label "$3 $ise_ph frequency events" "$OUT_DIR/freq-events.txt" 40
        fi
    done
    # The verdict: what ran on the cluster in the window.
    ise_nsw=$(awk -F'\t' '$1 == "S" && $2 == "window" { print $3 + 0 }' "$1")
    ise_rt=""
    ise_rt_user=""
    while IFS="$ise_tab" read -r _ _ ise_pid _ _ ise_prio ise_comm; do
        [ -n "$ise_pid" ] || continue
        if [ "$ise_prio" -ge 0 ] && [ "$ise_prio" -lt 100 ]; then
            ise_label=$(idle_task_label "$ise_pid" "$ise_prio" "$ise_comm")
            ise_rt="$ise_rt${ise_rt:+, }$ise_label"
            case $ise_label in
                *", user)") ise_rt_user="$ise_rt_user${ise_rt_user:+, }$ise_label" ;;
            esac
        fi
    done <<EOT
$(awk -F'\t' '$1 == "R" && $2 == "window"' "$1" | sort -t "$ise_tab" -k4,4nr)
EOT
    ise_main=$(awk -F'\t' '$1 == "R" && $2 == "window"' "$1" | sort -t "$ise_tab" -k4,4nr | head -n 3 |
        while IFS="$ise_tab" read -r _ _ ise_pid ise_rt_us _ ise_prio ise_comm; do
            printf '%s %s ms; ' "$(idle_task_label "$ise_pid" "$ise_prio" "$ise_comm")" "$(awk -v v="$ise_rt_us" 'BEGIN { printf "%.1f", v / 1000 }')"
        done)
    ise_main=${ise_main%; }
    if [ "${ise_nsw:-0}" -eq 0 ]; then
        IDLE_CAUSE=none
        IDLE_SCHED_NOTE="no task was switched in on cpus $2 during the window (highest cfs util_avg at the window end ${IDLE_UTIL_MAX:-not read}), so no enqueue or tick on these CPUs drove a schedutil update; only a remote blocked-load update could lower the request made before the window"
    elif [ -n "$ise_rt_user" ]; then
        IDLE_CAUSE=rt-user
        IDLE_CAUSE_TASKS=$ise_rt_user
        IDLE_SCHED_NOTE="userspace RT task(s) ran on cpus $2 during the window: $ise_rt_user; with uclamp unused schedutil requests the maximum while an RT task is runnable"
    elif [ -n "$ise_rt" ]; then
        IDLE_CAUSE=rt-kernel
        IDLE_CAUSE_TASKS=$ise_rt
        IDLE_SCHED_NOTE="RT kernel thread(s) ran on cpus $2 during the window: $ise_rt; top runtime: $ise_main"
    else
        IDLE_CAUSE=tasks
        IDLE_CAUSE_TASKS=$ise_main
        IDLE_SCHED_NOTE="$ise_nsw CFS/deadline switch-in(s) on cpus $2 during the window, top runtime: $ise_main"
    fi
    log_info "$3: $IDLE_SCHED_NOTE"
}

# idle_freq_evidence_stop <policy-dir> <related-cpus> <phase>
# After the window: print the time_in_state delta per frequency with the share
# spent at the highest one, the policy state and the sched and frequency
# events of the policy's CPUs for the settle period and the window. Sets
# IDLE_FREQ_NOTE to a one-line summary for the verdict.
# shellcheck disable=SC2317
idle_freq_evidence_stop() {
    IDLE_FREQ_NOTE=""
    IDLE_LEAK_NOTE=""
    IDLE_SCHED_NOTE=""
    IDLE_CAUSE=""
    IDLE_CAUSE_TASKS=""
    [ -n "$1" ] || return 0
    ifes_policy=${1##*/}
    if [ -n "$TRACE_DIR" ]; then
        printf '%s end\n' "$IDLE_MARK" >"$TRACE_DIR/trace_marker" 2>/dev/null || true
        printf '0\n' >"$TRACE_DIR/tracing_on" 2>/dev/null || true
    fi
    ifes_tis="$OUT_DIR/tis-$ifes_policy.txt"
    if [ -s "$OUT_DIR/tis-before.txt" ] && [ -r "$1/stats/time_in_state" ]; then
        awk 'NR == FNR { b[$1] = $2; next }
            { d = $2 - b[$1]; if (d < 0) d = 0; print $1, d }' \
            "$OUT_DIR/tis-before.txt" "$1/stats/time_in_state" >"$ifes_tis" 2>/dev/null
        ifes_share=$(awk '{ t += $2; if ($1 + 0 > top) { top = $1 + 0; tv = $2 } }
            END { if (t > 0) printf "%d%% of %d ms at %d kHz", 100 * tv / t, 10 * t, top; else print "no time accounted" }' "$ifes_tis")
        log_info "$3: time_in_state delta (kHz, ms): $(awk '$2 > 0 { printf "%s%s=%d", sep, $1, 10 * $2; sep = " " }' "$ifes_tis"); $ifes_share"
        IDLE_FREQ_NOTE="time_in_state $ifes_share"
    else
        log_info "$3: cpufreq stats/time_in_state is not readable (CONFIG_CPU_FREQ_STAT), no residency recorded"
        IDLE_FREQ_NOTE="time_in_state not readable"
    fi
    idle_policy_state "$1" "$3"
    idle_sched_util "$2" "$3 window end"
    if [ -n "$IDLE_LEAK_START" ] && [ -n "$IDLE_LEAK_CPUS" ]; then
        IDLE_LEAK_NOTE="scheduler h_nr_runnable leak (fixed upstream by 029fd68a2633), idle clusters read as fully loaded: root cfs h_nr_runnable > h_nr_queued with nr_running 0 at the window start on $IDLE_LEAK_START and at the end on $IDLE_LEAK_CPUS"
        log_info "$3: $IDLE_LEAK_NOTE"
    fi
    [ -n "$TRACE_DIR" ] || {
        IDLE_FREQ_NOTE="$IDLE_FREQ_NOTE, not traced"
        return 0
    }
    ifes_raw="$OUT_DIR/trace-$ifes_policy.txt"
    cat "$TRACE_DIR/trace" >"$ifes_raw" 2>/dev/null || : >"$ifes_raw"
    if ifes_over=$(tracefs_instance_overruns "$TRACE_DIR") && [ "$ifes_over" -gt 0 ]; then
        log_warn "$3: the trace instance dropped $ifes_over event(s), the runtime and wakeup counts are lower bounds"
    fi
    ifes_sum="$OUT_DIR/sched-$ifes_policy.txt"
    tracefs_sched_cpu_summary "$ifes_raw" "$2" "$IDLE_MARK" >"$ifes_sum" 2>/dev/null || : >"$ifes_sum"
    ifes_events=$(awk -F'\t' '$1 == "F" && $2 == "window" && $4 == "cpu_frequency"' "$ifes_sum" | awk 'END { print NR }')
    ifes_states=$(awk -F'\t' '$1 == "F" && $2 == "window" && $4 == "cpu_frequency" { sub(/ .*/, "", $5); s[$5]++ }
        END { for (k in s) { printf "%s%s(x%d)", sep, k, s[k]; sep = " " } }' "$ifes_sum")
    log_info "$3: $ifes_events power:cpu_frequency event(s) on cpus $2 in the window${ifes_states:+: $ifes_states}"
    IDLE_FREQ_NOTE="$IDLE_FREQ_NOTE, $ifes_events power:cpu_frequency event(s)"
    if [ "${IDLE_SCHED_TRACED:-0}" = 1 ]; then
        idle_sched_evidence "$ifes_sum" "$2" "$3"
    else
        awk -F'\t' '$1 == "F" { printf "%s %s %s %s\n", $2, $3, $4, $5 }' "$ifes_sum" >"$OUT_DIR/freq-events.txt"
        [ ! -s "$OUT_DIR/freq-events.txt" ] || log_file_with_label "$3 frequency events (phase, seconds, event, fields)" "$OUT_DIR/freq-events.txt" 40
    fi
}

# idle_window <phase> <busy-file> [consumer]
# Settle, sample every vote for WINDOW_S and write the busy percent of every
# CPU over the window to <busy-file>. With IDLE_BUILTIN=1 the consumer is
# sampled every 5 s by idle_sample_builtin, so that sleep is the only process
# the sampler starts.
# shellcheck disable=SC2317
idle_window() {
    [ -z "${IW_PDIR:-}" ] || idle_trace_start "${IW_RELATED:-}"
    sleep "$SETTLE_S"
    cpu_busy_snapshot >"$OUT_DIR/stat-before.txt"
    idle_freq_evidence_start "${IW_PDIR:-}" "${IW_RELATED:-}" "$1"
    if [ "${IDLE_BUILTIN:-0}" = 1 ]; then
        monotonic_ms_now
        iw_end=$((MONOTONIC_MS + WINDOW_S * 1000))
        while :; do
            ISB_PHASE=$1
            ISB_CONSUMER=${3:-}
            idle_sample_builtin >>"$samples_file" || true
            monotonic_ms_now
            [ "$MONOTONIC_MS" -lt "$iw_end" ] || break
            sleep 5
        done
    else
        memlat_sample_window "$1" "$samples_file" "$((WINDOW_S * 1000))" 1000 "${3:-}" || true
    fi
    cpu_busy_snapshot >"$OUT_DIR/stat-after.txt"
    idle_freq_evidence_stop "${IW_PDIR:-}" "${IW_RELATED:-}" "$1"
    awk 'NR == FNR { b[$1] = $2; t[$1] = $3; next }
        ($1 in t) && $3 > t[$1] { printf "%s %d\n", $1, 100 * ($2 - b[$1]) / ($3 - t[$1]) }' \
        "$OUT_DIR/stat-before.txt" "$OUT_DIR/stat-after.txt" >"$2"
    log_info "CPU busy percent over the $1 window: $(awk '{ printf "%scpu%s=%s", sep, $1, $2; sep = " " }' "$2")"
}

# observer_cpu <related-cpus>
# Print the first online CPU outside <related-cpus> (comma separated) and the
# policy holding it, as "<cpu> <policy>"; nothing when every online CPU is in
# that list.
# shellcheck disable=SC2317
observer_cpu() {
    for oc_cpu in $(get_online_cpus 2>/dev/null); do
        case ",$1," in
            *",$oc_cpu,"*) continue ;;
        esac
        oc_policy=$(awk -v c="$oc_cpu" '{ n = split($3, a, ","); for (i = 1; i <= n; i++) if (a[i] == c) { print $1; exit } }' "$OUT_DIR/policies.txt")
        printf '%s %s\n' "$oc_cpu" "${oc_policy:-no-policy}"
        return 0
    done
    return 1
}

# policy_busy <related-cpus>
# Print the highest busy percent among the CPUs.
# shellcheck disable=SC2317
policy_busy() {
    awk -v cpus=",$1," 'index(cpus, "," $1 ",") && $2 > m { m = $2 } END { print m + 0 }' "$OUT_DIR/busy.txt"
}

# Affinity the sampler gets back after each pinned window.
ALL_CPUS=""
command -v taskset >/dev/null 2>&1 && ALL_CPUS=$(read_first_line /sys/devices/system/cpu/online)
# CPU OPP path: record the CPUFreq requests and the scheduling of the judged
# CPUs for each settle period and idle window in a private trace instance, so
# a vote held at the top can be tied to the governor's frequency requests (or
# their absence) and to the tasks that ran on the cluster or woke it.
IDLE_MARK=memlat_idle_mark
IDLE_SCHED_TRACED=0
IDLE_BOOST=$(read_first_line /sys/devices/system/cpu/cpufreq/boost)
if [ "$MEMLAT_MODE" != devfreq ]; then
    if TRACE_DIR=$(tracefs_instance_create "memlat_idle_$$"); then
        printf '0\n' >"$TRACE_DIR/tracing_on" 2>/dev/null || true
        if ifes_missing=$(tracefs_instance_enable_events "$TRACE_DIR" power/cpu_frequency); then
            ifes_on=power:cpu_frequency
            ifes_off=""
            for ifes_ev in power/cpu_frequency_limits sched/sched_switch sched/sched_wakeup sched/sched_wakeup_new; do
                if tracefs_instance_enable_events "$TRACE_DIR" "$ifes_ev" >/dev/null; then
                    ifes_on="$ifes_on ${ifes_ev%%/*}:${ifes_ev#*/}"
                else
                    ifes_off="$ifes_off ${ifes_ev%%/*}:${ifes_ev#*/}"
                fi
            done
            case " $ifes_on " in
                *" sched:sched_switch "*)
                    case " $ifes_on " in
                        *" sched:sched_wakeup "*) IDLE_SCHED_TRACED=1 ;;
                    esac
                    ;;
            esac
            log_info "Traced per settle period and idle window in $TRACE_DIR, on the judged CPUs only: $ifes_on"
            [ -z "$ifes_off" ] || log_warn "These events cannot be enabled and are not traced:$ifes_off"
        else
            log_warn "power:cpu_frequency cannot be enabled ($ifes_missing), the idle windows are not traced"
            tracefs_instance_remove "$TRACE_DIR" || true
            TRACE_DIR=""
        fi
    else
        TRACE_DIR=""
        log_warn "No tracefs instance could be created (tracefs not mounted or no instances directory), the idle windows are not traced"
    fi
    # uclamp state: with uclamp unused, schedutil requests the maximum while
    # an RT task is runnable; a cgroup or task uclamp.min raises requests.
    ifes_uc=""
    for ifes_f in sched_util_clamp_min sched_util_clamp_max sched_util_clamp_min_rt_default; do
        ifes_uc="$ifes_uc $ifes_f=$(read_first_line "/proc/sys/kernel/$ifes_f" 2>/dev/null || true)"
    done
    log_info "uclamp sysctls:$ifes_uc; cpufreq boost ${IDLE_BOOST:-n/a}"
    find /sys/fs/cgroup -maxdepth 4 \( -name cpu.uclamp.min -o -name cpu.uclamp.max \) 2>/dev/null |
        while read -r ifes_f; do
            ifes_v=$(read_first_line "$ifes_f")
            case "${ifes_f##*/}:$ifes_v" in
                cpu.uclamp.min:0.00 | cpu.uclamp.max:max) ;;
                *) printf '%s %s\n' "${ifes_f#/sys/fs/cgroup}" "$ifes_v" ;;
            esac
        done >"$OUT_DIR/cgroup-uclamp.txt"
    if [ -s "$OUT_DIR/cgroup-uclamp.txt" ]; then
        log_file_with_label "cgroups with a non-default uclamp" "$OUT_DIR/cgroup-uclamp.txt" 20
    else
        log_info "No cgroup (to depth 4) sets a non-default cpu.uclamp.min or cpu.uclamp.max"
    fi
fi
if [ "$MEMLAT_MODE" = devfreq ]; then
    # CPUCP firmware sets the devfreq votes, CPU frequency does not, so the
    # sampler is not pinned here.
    log_info "Sampler not pinned: the SCMI memlat votes are set by CPUCP firmware, not by the CPUFreq request of the sampling CPU"
    idle_window idle "$OUT_DIR/busy.txt"
    idle_stats=$(keyed_samples_stats "$samples_file" idle || true)
    [ -n "$idle_stats" ] ||
        test_result_finish FAIL "$TESTNAME FAIL: no memlat vote could be sampled, see $samples_file"
    all_busy=$(awk 'BEGIN { m = 0 } $2 > m { m = $2 } END { print m }' "$OUT_DIR/busy.txt")
    for dev_dir in $MEMLAT_DEVICES; do
        dev=${dev_dir##*/}
        freqs=$(tr -s ' \n' ' ' <"$dev_dir/available_frequencies" | sed 's/^ //; s/ $//')
        low=${freqs%% *}
        top=${freqs##* }
        n="" vmin="" vmed="" vmax=""
        read -r n vmin vmed vmax <<STATS
$(printf '%s\n' "$idle_stats" | awk -v k="$dev" '$1 == k { print $2, $3, $4, $5 }')
STATS
        if [ -z "$vmax" ]; then
            test_result_record FAIL "$dev: cur_freq could not be sampled at idle"
        elif [ "$all_busy" -gt "$MAX_BUSY_PCT" ]; then
            test_result_record SKIP "$dev: a CPU was ${all_busy}% busy during the window (> ${MAX_BUSY_PCT}%), the system was not idle"
        elif [ "$top" = "$low" ]; then
            test_result_record SKIP "$dev: available_frequencies has one level, an idle vote cannot be told apart"
        elif [ "$vmed" -ge "$top" ]; then
            test_result_record FAIL "$dev: idle vote min/median/max $vmin/$vmed/$vmax over $n samples holds the top level $top for at least half of the window (CPUs at most ${all_busy}% busy); an idle system must not hold the bus at its maximum"
        else
            test_result_record PASS "$dev: idle vote median $vmed is below the top level $top (min/median/max $vmin/$vmed/$vmax over $n samples (CPUs at most ${all_busy}% busy)"
        fi
    done
else
    while read -r policy _ related; do
        consumer=$(memlat_policy_consumer "$related") || continue
        pdir=/sys/devices/system/cpu/cpufreq/$policy
        # The sampler starts processes (awk, sleep) every sample, and
        # schedutil gives every new task a high initial utilisation, so a
        # sampler inside the judged policy can hold it at fmax by itself.
        IDLE_BUILTIN=0
        if obs=$(observer_cpu "$related") && [ -n "$ALL_CPUS" ] && taskset -pc "${obs%% *}" "$$" >/dev/null 2>&1; then
            log_info "$policy: sampler pinned to cpu${obs%% *} (${obs#* }), outside cpus $related, since the processes it starts would raise the judged policy's frequency"
        else
            IDLE_BUILTIN=1
            log_info "$policy: sampler not pinned (${obs:+taskset failed}${obs:-every online CPU is in $policy}), sampling every 5 s with shell builtins only so that sleep is the only process it starts"
        fi
        IW_PDIR=$pdir
        IW_RELATED=$related
        idle_window "idle-$policy" "$OUT_DIR/busy-$policy.txt" "$consumer"
        IW_PDIR=""
        if [ "$IDLE_BUILTIN" = 0 ]; then
            taskset -pc "$ALL_CPUS" "$$" >/dev/null 2>&1 ||
                log_warn "could not restore the sampler affinity to cpus $ALL_CPUS"
        fi
        cp "$OUT_DIR/busy-$policy.txt" "$OUT_DIR/busy.txt"
        idle_stats=$(keyed_samples_stats "$samples_file" "idle-$policy" || true)
        if [ -z "$idle_stats" ]; then
            test_result_record FAIL "$policy: no $consumer vote could be sampled at idle, see $samples_file"
            continue
        fi
        busy=$(policy_busy "$related")
        orig_min=$(read_first_line "$pdir/scaling_min_freq")
        orig_max=$(read_first_line "$pdir/scaling_max_freq")
        SAVED_RANGES="$SAVED_RANGES $pdir=$orig_min:$orig_max"
        hi=$(cpufreq_policy_spread_freqs "$pdir" 2 | tail -n 1)
        lo=$(cpufreq_policy_spread_freqs "$pdir" 2 | head -n 1)
        idle_cur=$(read_first_line "$pdir/scaling_cur_freq")
        gov=$(read_first_line "$pdir/scaling_governor")
        for level in top:$hi floor:$lo; do
            if cpufreq_policy_set_range "$pdir" "${level#*:}" "${level#*:}"; then
                sleep 1
                memlat_sample "${level%%:*}-$policy" "$samples_file" "$consumer" || true
            else
                test_result_record FAIL "$policy: pinning at ${level#*:} kHz to measure the ${level%%:*} vote failed"
            fi
        done
        cpufreq_policy_set_range "$pdir" "$orig_min" "$orig_max" ||
            test_result_record FAIL "$policy: restoring the range $orig_min..$orig_max kHz failed"
        top_stats=$(keyed_samples_stats "$samples_file" "top-$policy" || true)
        floor_stats=$(keyed_samples_stats "$samples_file" "floor-$policy" || true)
        at_top=""
        below=""
        for key in $(printf '%s\n' "$idle_stats" | awk -v c="$consumer@" 'index($1, c) == 1 { print $1 }'); do
            top=$(printf '%s\n' "$top_stats" | awk -v k="$key" '$1 == k { print $5 }')
            floor=$(printf '%s\n' "$floor_stats" | awk -v k="$key" '$1 == k { print $3 }')
            imin=$(printf '%s\n' "$idle_stats" | awk -v k="$key" '$1 == k { print $3 }')
            imed=$(printf '%s\n' "$idle_stats" | awk -v k="$key" '$1 == k { print $4 }')
            imax=$(printf '%s\n' "$idle_stats" | awk -v k="$key" '$1 == k { print $5 }')
            icnt=$(printf '%s\n' "$idle_stats" | awk -v k="$key" '$1 == k { print $2 }')
            if [ -z "$top" ] || [ -z "$floor" ] || [ "$top" -le "$floor" ]; then
                continue
            fi
            if [ "$imed" -ge "$top" ]; then
                at_top="$at_top ${key#*@}(idle min/median/max $imin/$imed/$imax n=$icnt, top $top, floor $floor)"
            else
                below="$below ${key#*@}(idle min/median/max $imin/$imed/$imax n=$icnt, top $top)"
            fi
        done
        if [ "$busy" -gt "$MAX_BUSY_PCT" ]; then
            test_result_record SKIP "$policy: a CPU of $related was ${busy}% busy during the window (> ${MAX_BUSY_PCT}%), the cluster was not idle"
        elif [ -z "$at_top$below" ]; then
            test_result_record SKIP "$policy: no $consumer vote differs between the highest ($hi kHz) and lowest ($lo kHz) OPP, an idle vote cannot be told apart"
        elif [ -n "$at_top" ] && [ "$IDLE_CAUSE" = rt-user ]; then
            test_result_record SKIP "$policy: userspace RT task(s) ran on cpus $related during the idle window and hold the top-OPP bandwidth by design ($IDLE_SCHED_NOTE): $IDLE_CAUSE_TASKS; the cluster was not idle of RT work, the governor is not judged ($IDLE_FREQ_NOTE;$at_top)"
        elif [ -n "$at_top" ]; then
            test_result_record FAIL "$policy: with cpus $related idle (at most ${busy}% busy, governor $gov, range $orig_min..$orig_max kHz, scaling_cur_freq $idle_cur kHz, $IDLE_FREQ_NOTE${IDLE_SCHED_NOTE:+; $IDLE_SCHED_NOTE}) $consumer holds the top-OPP bandwidth for at least half of the idle samples:$at_top; ${IDLE_LEAK_NOTE:-CPUFreq keeps an idle cluster at its last frequency}${IDLE_LEAK_NOTE:+, so schedutil holds the cluster near its maximum}; qcom-cpufreq-hw keeps the L3/DDR vote of that OPP"
        else
            test_result_record PASS "$policy: with cpus $related idle (at most ${busy}% busy, $IDLE_FREQ_NOTE${IDLE_SCHED_NOTE:+; $IDLE_SCHED_NOTE}${IDLE_LEAK_NOTE:+; $IDLE_LEAK_NOTE}) the median $consumer votes stay below the top OPP:$below"
        fi
    done <"$OUT_DIR/policies.txt"
fi

# Console evidence: the idle samples, the pinned top and floor votes and the
# CPU busy time.
memlat_log_samples idle "$samples_file" "" 120
for busy_file in "$OUT_DIR"/busy*.txt; do
    [ -f "$busy_file" ] && log_file_with_label "idle cpu busy percent (${busy_file##*/})" "$busy_file" 64
done

if [ -n "$log_mark" ] && kernel_log_since "$log_mark" "$OUT_DIR/kernel_log.txt" 2>/dev/null; then
    if memlat_scan_kernel_errors "$OUT_DIR/kernel_log.txt" "$OUT_DIR/kernel_errors.txt"; then
        test_result_record FAIL "memlat, CPUFreq or interconnect errors were logged during the test: $(head -n 2 "$OUT_DIR/kernel_errors.txt" | tr '\n' ' ')"
        memlat_log_kernel_errors "$OUT_DIR/kernel_errors.txt"
    fi
else
    log_warn "The kernel log is not readable, scaling errors during the test were not checked"
fi

test_result_finish
