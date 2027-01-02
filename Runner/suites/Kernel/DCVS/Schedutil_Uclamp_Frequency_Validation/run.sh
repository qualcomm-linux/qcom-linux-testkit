#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Schedutil_Uclamp_Frequency_Validation: per-task utilization clamps set
# through sched_setattr() must reach the run queue clamps schedutil reads for
# the task's CPU and steer the frequency of its CPUFreq policy: uclamp.min
# raises a light task's request to the level the clamp maps to, uclamp.max
# holds a CPU-bound task's request down to its level, and a reset returns to
# the unclamped behaviour. The sched_setattr() argument checks are in
# Kernel/Scheduler/Sched_Uclamp_ABI_Validation.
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
# shellcheck disable=SC1091
. "$TOOLS/lib_performance.sh"

TESTNAME="Schedutil_Uclamp_Frequency_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=2
PHASE_MS=1500
SETTLE_MS=200
GAP_MS=400
POLICIES=""
OTHERS_MAX=30
COMM="tkuclamp$$"
CPU_ROOT="${CPUFREQ_SYS_CPU_ROOT:-/sys/devices/system/cpu}"
EOPNOTSUPP=95
SNAP=""
EM_ROOT=""
TRACE_DIR=""
TRACE_MS=500
TRACE_KB=4096
KP_GROUP="tkuclamp$$"
KPROBES=""
SCHED_DEBUG=""
JUDGED_MIN=0
JUDGED_MAX=0
JUDGED_RESET=0
JUDGED_FREQ_MIN=0
JUDGED_FREQ_MAX=0
JUDGED_FREQ_RESET=0
OTHERS_LOAD_MAX=10

usage() {
    cat <<EOF
Usage: $0 [--iterations N] [--phase-ms MS] [--settle-ms MS] [--policies LIST]

  --iterations N   clamp sequences per policy, 1 to 10 (default $ITERATIONS)
  --phase-ms MS    measured time per clamp phase, 500 to 10000 (default $PHASE_MS)
  --settle-ms MS   time after a clamp change before samples count, 0 to 2000
                   (default $SETTLE_MS)
  --policies LIST  comma separated CPUFreq policy names (policy0,policy4,...),
                   default every policy with an allowed online CPU

The clamped task is idle for $GAP_MS ms before each phase, so its PELT signals
and the frequency fall under schedutil's own control; the policy limits are
not written. The light load is 8 ms busy every 32 ms (25%), the heavy load is
CPU bound. Needs root for a governor change, which is restored on exit, for
debugfs (the energy model's inefficient frequencies, a sched/debug snapshot
in phase 4) and for a private tracefs instance that records the first
$TRACE_MS ms of phases 0, 1, 2 and 5 and all of phase 4 (cpu_frequency,
cpu_frequency_limits, sched_switch and, when the kernel has kprobe events,
schedutil's frequency requests and the inputs it reads per CPU: the run
queue clamps and the utilization). It is removed on exit with the kprobe
events.

With the input trace, the clamps are judged per CPU first: the task CPU's
run queue uclamp.min (phases 1, 2; its share of the evaluations must clearly
exceed the unclamped phase 0's), uclamp.max (phase 4, not judged when other
tasks ran more than $OTHERS_LOAD_MAX% on that CPU) and the reset (phase 5).
The frequency of a shared policy is the highest request of its CPUs. A
median at or below the uclamp.max level (and below the unclamped one) PASSes
whatever the other CPUs asked for, because they can only raise it. A median
above the level is judged only when, over the samples it judges (from
--settle-ms to the end of phase 4), every other CPU of the policy asked for
at most the clamp level (or the policy has one CPU); otherwise the log
names the CPUs that held the policy and their input. It is not judged either
when schedutil's own raw request was above the level and a policy CPU's bound
max(min, max) was above it too (an input the model leaves out there, such as
the iowait boost); when every bound stayed at most the level, a raw request
above it FAILs. Without the input trace a median above the level is judged
for one-CPU policies and for policies whose other CPUs are quiet in the
sched/debug snapshot, and is skipped otherwise.

The result is SKIP, unless a check failed, when no uclamp.max check was
judged on any policy; the final line names the checks not judged and counts
the per-CPU run queue checks and the frequency checks separately. A PASS
without a judged frequency check says "partial coverage".

A phase is not judged when the governor was not schedutil throughout or the
policy minimum (scaling_min_freq, the frequency QoS floor) was at or above
the frequency the phase expects: the floor, not schedutil, sets the
frequency then. The log names the floor and, from the trace, the task that
set it.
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
            --iterations|--phase-ms|--settle-ms|--policies)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --iterations) ITERATIONS="$2" ;;
                    --phase-ms) PHASE_MS="$2" ;;
                    --settle-ms) SETTLE_MS="$2" ;;
                    *) POLICIES="$2" ;;
                esac
                shift 2
                ;;
            *)
                return 1
                ;;
        esac
    done
    is_decimal_in_range "$ITERATIONS" 1 10 || return 1
    is_decimal_in_range "$PHASE_MS" 500 10000 || return 1
    is_decimal_in_range "$SETTLE_MS" 0 2000 || return 1
    case "$POLICIES" in
        *[!a-z0-9,]*) return 1 ;;
    esac
}

# cleanup: restore the governor of every policy switched to schedutil and,
# for the userspace governor, its scaling_setspeed request. The policy
# limits are never written, so they are not restored: a write of the saved
# maximum could lift a cap set while the test ran. Remove the trace instance
# and release a debugfs mount this run made.
cleanup() {
    bounded_timeout_cancel >/dev/null 2>&1 || true
    if [ -n "$SNAP" ] && [ -s "$SNAP" ]; then
        while read -r snap_pol snap_gov snap_request; do
            [ -n "$snap_pol" ] || continue
            [ "$snap_request" != - ] || snap_request=""
            if cpufreq_write "$snap_pol/scaling_governor" "$snap_gov" 2>/dev/null &&
               { [ -z "$snap_request" ] || cpufreq_write "$snap_pol/scaling_setspeed" "$snap_request" 2>/dev/null; }; then
                log_info "Restore: ${snap_pol##*/} governor $snap_gov${snap_request:+, setspeed $snap_request kHz}"
            else
                log_warn "Restore: ${snap_pol##*/} did not read back governor $snap_gov${snap_request:+ and setspeed $snap_request kHz} (now $(read_first_line "$snap_pol/scaling_governor")${snap_request:+ $(read_first_line "$snap_pol/scaling_setspeed")})"
            fi
        done <"$SNAP"
        : >"$SNAP"
    fi
    if [ -n "$TRACE_DIR" ]; then
        tracefs_instance_remove "$TRACE_DIR" >/dev/null 2>&1 ||
            log_warn "Could not remove the trace instance $TRACE_DIR"
        TRACE_DIR=""
    fi
    if [ -n "$KPROBES" ]; then
        # shellcheck disable=SC2086 # one event name per word
        tracefs_kprobe_remove "$KP_GROUP" $KPROBES ||
            log_warn "Could not remove the kprobe events $KP_GROUP/{$KPROBES} (kprobe_events)"
        KPROBES=""
    fi
    debugfs_release_owned_mount || log_warn "Could not unmount the debugfs this test mounted"
}

# trace_at_cap <trace-file> <client-output> <phase> <label>
# Print the activity (sched_trace_cpu_activity) of the policy CPUs ($affected)
# in the client's TRACE window of <phase>. Diagnostic only: shows which tasks
# ran on the policy and which frequencies were set while a phase ran higher
# than expected. Returns 1 when the phase has no trace window.
trace_at_cap() {
    tac_win=$(grep "^TRACE phase=$3 " "$2")
    [ -n "$tac_win" ] && [ -s "$1" ] || return 1
    sched_trace_cpu_activity "$1" "$affected" "$(system_resource_field "$tac_win" start_ns)" \
        "$(system_resource_field "$tac_win" end_ns)" 15 >"$1.p$3.txt" || return 1
    log_info "$4: trace of the phase's traced window, $(( ($(system_resource_field "$tac_win" end_ns) - $(system_resource_field "$tac_win" start_ns)) / 1000000 )) ms (tasks on cpus $affected by runtime; frequency changes and policy limit updates with the task that made them; schedutil raw requests, cpufreq targets and the run queue clamps when kprobes are available; raw trace $1):"
    log_file_with_label TRACE "$1.p$3.txt"
}

# floor_holder <trace-summary> <kHz>
# Name what held the policy minimum at <kHz>: the task of the last
# cpu_frequency_limits event with that minimum in the phase's trace summary,
# else that it was set before the traced window or that the phase was not
# traced, plus a running urm (the userspace resource manager, which writes
# scaling_min_freq for its boost signals).
floor_holder() {
    if [ ! -s "$1" ]; then
        fh_src="phase not traced"
    else
        fh_src=$(grep "^limits .* min=$2 " "$1" | sed -n 's/.* by=//p' | tail -n 1)
        fh_src=${fh_src:+set by $fh_src in the traced window}
        fh_src=${fh_src:-set before the traced window (no cpu_frequency_limits event)}
    fi
    fh_urm=$(get_one_pid_by_name urm all 2>/dev/null | tr ' ' ',')
    printf '%s%s\n' "$fh_src" "${fh_urm:+; urm (pid $fh_urm) is running and writes scaling_min_freq for its boost signals}"
}

# phase_window <phase> [settle-ms]
# Set pw_applied, pw_from and pw_to (CLOCK_MONOTONIC ns) from the client's
# TRACE window of <phase>: the clamp change, that plus [settle-ms] (default
# 0) and the window end. Returns 1 when the phase has no trace window.
phase_window() {
    pw_win=$(grep "^TRACE phase=$1 " "$out")
    [ -n "$pw_win" ] && [ -n "$trace" ] && [ -s "$trace" ] || return 1
    pw_applied=$(system_resource_field "$pw_win" applied_ns)
    is_unsigned_number "$pw_applied" || pw_applied=$(system_resource_field "$pw_win" start_ns)
    pw_to=$(system_resource_field "$pw_win" end_ns)
    is_unsigned_number "$pw_applied" && is_unsigned_number "$pw_to" || return 1
    pw_from=$((pw_applied + ${2:-0} * 1000000))
    [ "$pw_from" -le "$pw_to" ] || pw_from=$pw_to
}

# phase_inputs <phase> <level> <file> [settle-ms]
# Write the schedutil inputs of the policy CPUs ($affected) from the clamp
# change of <phase> plus [settle-ms] to the end of its trace window
# (phase_window), counted against <level> (sched_trace_util_inputs), to
# <file>, empty when the window has no input of these CPUs. Returns 1
# without a cpu_util probe trace of the phase.
phase_inputs() {
    case " $kp_traced " in
        *" cpu_util "*) ;;
        *) return 1 ;;
    esac
    phase_window "$1" "${4:-0}" || return 1
    sched_trace_util_inputs "$trace" "$affected" "$pw_from" "$pw_to" "$2" >"$3"
    [ "$?" -le 2 ]
}

# evaluation_share <inputs-file> <cpu> <field>
# Set es_c, es_n and es_pm to the counter <field> (min_ge, min_eq, ...) of
# <cpu> in a phase_inputs file, its evaluations and the per-mille share; 0
# without its line or file.
evaluation_share() {
    es_l=$(grep "^input cpu=$2 " "$1" 2>/dev/null)
    es_c=$(system_resource_field "$es_l" "$3")
    es_n=$(system_resource_field "$es_l" n)
    is_unsigned_number "$es_c" || es_c=0
    is_unsigned_number "$es_n" || es_n=0
    es_pm=0
    [ "$es_n" -eq 0 ] || es_pm=$((es_c * 1000 / es_n))
}

# load_cpu_others <from-ns> <to-ns> <file>
# Write the sched_switch activity of $load between <from-ns> and <to-ns>
# (sched_trace_cpu_activity) to <file> and print "<share-pct> <tasks>"
# (sched_trace_task_share): the summed share of the tasks other than the
# idle task, the clamped task ($task_pid) and the sampler ($sampler_pid),
# and those tasks as comm/pid:share. Those tasks keep the default uclamp.max (unless their own
# clamps or cgroup limit it), and while one is queued the run queue
# uclamp.max is the highest of the queued tasks'. Returns 1 without a
# readable trace.
load_cpu_others() {
    sched_trace_cpu_activity "$trace" "$load" "$1" "$2" 40 >"$3" || return 1
    sched_trace_task_share "$3" "$task_pid" ${sampler_pid:+"$sampler_pid"}
}

# leak_notes <rq-summary-file> [cpu ...]
# Print, separated by "; ", "cpuN: <finding>" for every listed CPU (default
# the policy CPUs, $affected) whose line in a sched_debug_cpu_summary file
# shows a runnable accounting leak (sched_debug_runnable_leak, against the
# capacity $cap_cpu); nothing without one or without the file.
leak_notes() {
    ln_f=$1
    shift
    [ -n "$ln_f" ] && [ -s "$ln_f" ] || return 0
    # shellcheck disable=SC2086 # $affected is a space separated CPU list
    [ "$#" -gt 0 ] || set -- $affected
    ln_out=""
    for ln_c in "$@"; do
        ln_l=$(grep "^rq cpu=$ln_c " "$ln_f") || continue
        ln_m=$(sched_debug_runnable_leak "$ln_l" "$cap_cpu") || continue
        ln_out="$ln_out${ln_out:+; }cpu$ln_c: $ln_m"
    done
    printf '%s\n' "$ln_out"
}

# max_fail_context <load-activity-file>
# Diagnose a phase 4 run queue uclamp.max above the level on $load before
# it FAILs; logs on the console:
#   - the CGSTAT lines of the client (cgroups with a cpu.max quota and the
#     task's cgroup chain, nr_throttled and throttled_usec over phase 4);
#   - the run queue minimum of $load and how many evaluations read it at
#     the capacity $cap_cpu: on IRQ saturation effective_cpu_util() sets
#     min = max = capacity;
#   - scheduler warnings (uclamp_rq_dec_id, kernel/sched/core.c or fair.c)
#     in the kernel log since the iteration started ($it_mark);
#   - every task sched/debug lists for $load in the phase 4 snapshot.
# Sets mf_not to the reason the check is not judged, empty to FAIL: the
# phase 4 snapshot shows a throttled cfs_rq on $load, or a group throttled
# during phase 4 holds a task that ran on $load in the judged window (a
# throttled task keeps its uclamp bucket in the run queue clamp), or the
# evaluations above the level all read the IRQ-saturation minimum.
# Uses $out, $inputs, $trace, $p4_from, $p4_to, $snap, $rqsum, $il, $n, $le.
max_fail_context() {
    mf_not=""
    mf_cg="$OUT_DIR/$name-it$it-p4-cgstat.txt"
    grep '^CGSTAT phase=4 ' "$out" >"$mf_cg" 2>/dev/null
    if [ -s "$mf_cg" ]; then
        log_info "$what: CFS bandwidth throttling over phase 4 (cgroups with a cpu.max quota and the task's cgroup chain; cpu.stat deltas):"
        log_file_with_label CGSTAT "$mf_cg"
    else
        log_info "$what: no CFS bandwidth throttling report for phase 4"
    fi
    # groups throttled during the phase that hold a task which ran on $load
    mf_thr=""
    mf_pids=$(sed -n 's/^task pid=\([0-9]*\) .*/\1/p' "$1" 2>/dev/null)
    for mf_pid in $mf_pids; do
        case "$mf_pid" in
            0|"$task_pid"|"${sampler_pid:-0}") continue ;;
        esac
        mf_c=$(sed -n 's/^0:://p' "${SCHED_PROC_ROOT:-/proc}/$mf_pid/cgroup" 2>/dev/null | head -n 1)
        [ -n "$mf_c" ] || continue
        mf_g=$(awk -v c="$mf_c" '$1 == "CGSTAT" {
                for (i = 2; i <= NF; i++) { split($i, kv, "="); f[kv[1]] = kv[2] }
                if (f["nr_throttled"] ~ /^[0-9]+$/ && f["nr_throttled"] + 0 > 0 && (c == f["group"] || index(c, f["group"] "/") == 1))
                    printf "%s (nr_throttled +%s, throttled_usec +%s)\n", f["group"], f["nr_throttled"], f["throttled_usec"]
            }' "$mf_cg" | head -n 1)
        [ -z "$mf_g" ] || mf_thr="$mf_thr${mf_thr:+; }pid $mf_pid in $mf_c, group $mf_g"
    done
    mf_rqthr=$(system_resource_field "$(grep "^rq cpu=$load " "$rqsum" 2>/dev/null)" throttled)
    if [ -n "$mf_rqthr" ] && [ "$mf_rqthr" != - ]; then
        mf_not="sched/debug shows the cfs_rq of $mf_rqthr throttled on cpu$load by CFS bandwidth control, and a throttled task keeps its uclamp bucket in the run queue clamp"
    elif [ -n "$mf_thr" ]; then
        mf_not="a CFS bandwidth group throttled during phase 4 holds a task that ran on cpu$load in the judged window ($mf_thr), and a throttled task keeps its uclamp bucket in the run queue clamp"
    fi
    # the run queue minimum: at the capacity on IRQ saturation
    mf_sat=0
    if sched_trace_util_inputs "$trace" "$load" "$p4_from" "$p4_to" "$cap_cpu" >"$inputs.sat" 2>/dev/null; then
        mf_sat=$(system_resource_field "$(grep "^input cpu=$load " "$inputs.sat")" min_ge)
        is_unsigned_number "$mf_sat" || mf_sat=0
    fi
    log_info "$what: cpu$load run queue minimum in the judged window: highest $(system_resource_field "$il" min_max), last $(system_resource_field "$il" min_last); at the capacity $cap_cpu (IRQ saturation: effective_cpu_util() returns min = max = capacity) in $mf_sat of $n evaluations"
    if [ -z "$mf_not" ] && [ "$mf_sat" -gt 0 ] && [ "$mf_sat" -ge $((n - le)) ]; then
        mf_not="the $((n - le)) evaluations above $lvl are covered by $mf_sat at IRQ saturation, where effective_cpu_util() sets the maximum to the capacity"
    fi
    # scheduler warnings since the iteration started
    mf_k="$OUT_DIR/$name-it$it-kmsg.txt"
    if [ -n "${it_mark:-}" ] && kernel_log_since "$it_mark" "$mf_k.all" 2>/dev/null; then
        mf_kn=$(wc -l <"$mf_k.all" | tr -d ' ')
        grep -E 'uclamp_rq_dec_id|kernel/sched/(core|fair)\.c|WARNING:.*(enqueue|dequeue)_[a-z_]*fair' "$mf_k.all" | head -n 20 >"$mf_k"
        log_info "$what: context scan of the kernel log since the iteration started (dmesg since mark '$it_mark', window ${KERNEL_LOG_SINCE_STATUS:-unknown}, $mf_kn lines read, pattern 'uclamp_rq_dec_id|kernel/sched/(core|fair)\.c|WARNING:.*(enqueue|dequeue)_[a-z_]*fair', first 20 matches, not a verdict)"
        if [ -s "$mf_k" ]; then
            log_warn "$what: scheduler warnings in the kernel log since the iteration started (uclamp_rq_dec_id, kernel/sched/core.c, kernel/sched/fair.c):"
            log_file_with_label KMSG "$mf_k"
        else
            log_info "$what: no uclamp_rq_dec_id, kernel/sched/core.c or kernel/sched/fair.c warning in the kernel log since the iteration started"
        fi
        rm -f "$mf_k.all"
    else
        log_info "$what: the kernel log since the iteration started is unavailable"
    fi
    # every task sched/debug lists for the CPU, in any state
    if [ -s "$snap.p4.txt" ] && sched_debug_cpu_tasks "$snap.p4.txt" "$load" >"$OUT_DIR/$name-it$it-p4-tasks.txt"; then
        log_info "$what: tasks sched/debug lists for cpu$load in the phase 4 snapshot (every state):"
        log_file_with_label TASKS "$OUT_DIR/$name-it$it-p4-tasks.txt"
    else
        log_info "$what: no sched/debug task list for cpu$load (no phase 4 snapshot)"
    fi
}

# rq_view <cpu>: the sched/debug summary of <cpu> in the phase 4 snapshot
# ($rqsum, sched_debug_cpu_summary) without its "rq cpu=N" prefix.
rq_view() {
    rv=""
    [ -z "$rqsum" ] || rv=$(sed -n "s/^rq cpu=$1 //p" "$rqsum")
    printf '%s\n' "${rv:-no sched/debug snapshot}"
}

# sibling_holders <inputs-file> <level>
# Print, separated by "; ", every policy CPU other than $load whose
# schedutil input can hold the shared frequency above <level>: its last perf
# is above <level>, more than a tenth of its evaluations were, or the trace
# has no input of it. Each names the input and where it came from (the run
# queue minimum, CFS utilization or the RT, DL and IRQ part) and its
# sched/debug summary, with a runnable accounting leak when that shows one
# (leak_notes). Prints nothing when every other CPU stayed below. With a
# third argument "cpus", print only the numbers of those CPUs, one per line.
sibling_holders() {
    sh_out=""
    for sh_c in $affected; do
        [ "$sh_c" != "$load" ] || continue
        sh_l=$(grep "^input cpu=$sh_c " "$1")
        if [ -z "$sh_l" ]; then
            [ "${3:-}" != cpus ] || { printf '%s\n' "$sh_c"; continue; }
            sh_out="$sh_out${sh_out:+; }cpu$sh_c (no schedutil input in the trace window)"
            continue
        fi
        sh_n=$(system_resource_field "$sh_l" n)
        sh_ab=$(system_resource_field "$sh_l" above)
        sh_p=$(system_resource_field "$sh_l" perf_last)
        [ "$sh_p" -gt "$2" ] || [ $((sh_ab * 10)) -gt "$sh_n" ] || continue
        [ "${3:-}" != cpus ] || { printf '%s\n' "$sh_c"; continue; }
        sh_r=$(system_resource_field "$sh_l" ret_last)
        sh_cfs=$(system_resource_field "$sh_l" cfs_last)
        sh_min=$(system_resource_field "$sh_l" min_last)
        if [ "$sh_min" -gt "$2" ]; then
            sh_src="the run queue minimum $sh_min (uclamp.min, IRQ and deadline bandwidth)"
        elif [ "$sh_cfs" -ge 0 ] && [ $((sh_cfs * 4)) -ge $((sh_r * 3)) ]; then
            sh_src="CFS utilization $sh_cfs of utilization $sh_r"
        elif [ "$sh_cfs" -ge 0 ]; then
            sh_src="RT, DL or IRQ utilization (utilization $sh_r, CFS $sh_cfs)"
        else
            sh_src="utilization $sh_r"
        fi
        sh_leak=$(leak_notes "$rqsum" "$sh_c")
        sh_out="$sh_out${sh_out:+; }cpu$sh_c at perf $sh_p (above $2 in $sh_ab of $sh_n evaluations, highest $(system_resource_field "$sh_l" perf_max)) from $sh_src, sched/debug $(rq_view "$sh_c")${sh_leak:+ [${sh_leak#cpu"$sh_c": }]}"
    done
    [ "${3:-}" = cpus ] || printf '%s\n' "$sh_out"
}

# quiet_by_rq <level>
# Print, separated by "; ", the policy CPUs other than $load that are not
# quiet in the phase 4 sched/debug snapshot: CFS utilization (the highest of
# util_avg, runnable_avg and util_est) plus schedutil's 25% headroom above
# <level>, or a queued RT task. sched/debug shows no RT, DL or IRQ
# utilization. Prints nothing when all are quiet; returns 1 without a
# snapshot.
quiet_by_rq() {
    [ -n "$rqsum" ] || return 1
    qr_out=""
    for qr_c in $affected; do
        [ "$qr_c" != "$load" ] || continue
        qr_l=$(grep "^rq cpu=$qr_c " "$rqsum")
        if [ -z "$qr_l" ]; then
            qr_out="$qr_out${qr_out:+; }cpu$qr_c (not in the snapshot)"
            continue
        fi
        qr_u=0
        for qr_k in cfs_util_avg cfs_runnable_avg cfs_util_est; do
            qr_v=$(system_resource_field "$qr_l" "$qr_k")
            is_unsigned_number "$qr_v" && [ "$qr_v" -gt "$qr_u" ] && qr_u=$qr_v
        done
        qr_rt=$(system_resource_field "$qr_l" rt_running)
        if [ $((qr_u + qr_u / 4)) -gt "$1" ] || { is_unsigned_number "$qr_rt" && [ "$qr_rt" -gt 0 ]; }; then
            qr_out="$qr_out${qr_out:+; }cpu$qr_c (${qr_l#"rq cpu=$qr_c "})"
        fi
    done
    printf '%s\n' "$qr_out"
}

# judged <min|max|reset> <PASS|FAIL> <message> [freq]: record a verdict of a
# central check of the uclamp.min boost, the uclamp.max limit or the reset;
# "freq" marks a policy frequency check (else a per-CPU run queue check),
# counted per kind in JUDGED_FREQ_MIN, JUDGED_FREQ_MAX and JUDGED_FREQ_RESET.
judged() {
    case "$1:${4:-}" in
        min:freq) JUDGED_FREQ_MIN=$((JUDGED_FREQ_MIN + 1)) ;;
        max:freq) JUDGED_FREQ_MAX=$((JUDGED_FREQ_MAX + 1)) ;;
        reset:freq) JUDGED_FREQ_RESET=$((JUDGED_FREQ_RESET + 1)) ;;
    esac
    case "$1" in
        min) JUDGED_MIN=$((JUDGED_MIN + 1)) ;;
        max) JUDGED_MAX=$((JUDGED_MAX + 1)) ;;
        *) JUDGED_RESET=$((JUDGED_RESET + 1)) ;;
    esac
    test_result_record "$2" "$3"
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
# and the console timestamps are not 1970; the phases are timed on
# CLOCK_MONOTONIC.
CLOCK_BEFORE=$(date -u '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null)
ensure_reasonable_clock || log_warn "System clock is still before 2020 (no usable RTC or kernel build time); durations stay monotonic"
log_info "Clock: before seeding ${CLOCK_BEFORE:-unreadable}, now $(date -u '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"
SNAP="$OUT_DIR/policy-snapshot.txt"
: >"$SNAP"

command -v python3 >/dev/null 2>&1 ||
    test_result_finish SKIP "python3 is not available: the clamped workload (Runner/utils/sched_load_client.py) sets uclamp through the sched_setattr() syscall and samples the policy frequency while it runs"
ALLOWED=$(cpu_allowed_online_list) ||
    test_result_finish FAIL "cannot determine the CPUs this test may use: Cpus_allowed_list in /proc/self/status or /sys/devices/system/cpu/online is unreadable"
log_info "Kernel $(uname -r), CPUs allowed (online, not isolated, Cpus_allowed_list): $ALLOWED"
clamp_sysctls=""
for k in sched_util_clamp_min sched_util_clamp_max sched_util_clamp_min_rt_default; do
    v=$(read_first_line "/proc/sys/kernel/$k" 2>/dev/null)
    clamp_sysctls="$clamp_sysctls $k=${v:-absent}"
done
kcfg_uclamp=$(kernel_config_value CONFIG_UCLAMP_TASK 2>/dev/null) || kcfg_uclamp=""
log_info "Kernel config: ${kcfg_uclamp:-CONFIG_UCLAMP_TASK not in a readable kernel config}"
log_info "System clamp limits:$clamp_sysctls (left unchanged; expectations use the effective clamps; an RT task's uclamp.min is sched_util_clamp_min_rt_default, which raises the frequency of the CPU it runs on)"
set -- "$CPU_ROOT"/cpufreq/policy[0-9]*
[ -d "$1" ] ||
    test_result_finish SKIP "no CPUFreq policy under $CPU_ROOT/cpufreq: schedutil does not scale any CPU frequency on this target"

if [ "$(id -u 2>/dev/null)" = 0 ] && debugfs_root_mount_owned; then
    [ ! -d "$DEBUGFS_ROOT/energy_model" ] || EM_ROOT=$DEBUGFS_ROOT
    [ ! -r "$DEBUGFS_ROOT/sched/debug" ] || SCHED_DEBUG="$DEBUGFS_ROOT/sched/debug"
fi
if [ -n "$EM_ROOT" ]; then
    log_info "Energy model debugfs: $EM_ROOT/energy_model (inefficient frequencies, which schedutil's CPUFREQ_RELATION_LE skips, are read per policy)"
else
    log_warn "Energy model debugfs is unavailable (not root, no debugfs or no energy_model directory): the inefficient frequencies are unknown, so the uclamp.max limit allows one table step above the computed frequency"
fi
if [ -n "$SCHED_DEBUG" ]; then
    log_info "Scheduler debugfs: $SCHED_DEBUG is copied $TRACE_MS ms into phases 0 and 4 (per CPU root cfs_rq util_avg, runnable_avg, util_est and the queued tasks)"
else
    log_info "No $DEBUGFS_ROOT/sched/debug (not root, no debugfs or no CONFIG_SCHED_DEBUG): no run queue snapshot in phases 0 and 4"
fi

urm=$(get_one_pid_by_name urm all 2>/dev/null) &&
    log_info "urm (userspace resource manager) runs as pid $urm: its signals can write scaling_min_freq/scaling_max_freq, cgroup cpu.uclamp.* and move new processes into its cgroups; each phase logs the policy minimum and the task's cgroup"

# The trace shows which tasks ran on the policy CPUs and which frequency
# requests were made. Best-effort kprobe events: schedutil's raw request (the
# frequency passed to cpufreq_driver_resolve_freq), the requests reaching the
# cpufreq core and, per CPU schedutil evaluates, the inputs of
# effective_cpu_util(): the CFS utilization passed in, the run queue clamps
# returned through its min/max pointers and the utilization it returns. The
# per-CPU clamp checks use the latter. sugov_effective_cpu_perf() is not
# probed: schedutil's own call is inlined, the out-of-line copy serves
# energy-aware placement, so the perf level is computed from the inputs.
trace_events="power/cpu_frequency power/cpu_frequency_limits sched/sched_switch"
kp_traced=""
if [ "$(id -u 2>/dev/null)" = 0 ]; then
    # Return probes name their caller, so the summary keeps the schedutil
    # calls only; they need $argN at function exit (kernel 6.10 and later).
    # The request falls back to an entry probe without the resolved
    # frequency. pol= is the policy pointer: the requests are grouped by it.
    # shellcheck disable=SC2016 # kprobe fetch arguments, not shell expansions
    KPROBES=$(tracefs_kprobe_add "$KP_GROUP" 'r:sugov_request cpufreq_driver_resolve_freq pol=$arg1:x64 target=$arg2:u32 freq=$retval:u32' 2>/dev/null ||
        tracefs_kprobe_add "$KP_GROUP" 'p:sugov_request cpufreq_driver_resolve_freq pol=$arg1:x64 target=$arg2:u32' 2>/dev/null)
    # shellcheck disable=SC2016 # kprobe fetch arguments, not shell expansions
    kp_more=$(tracefs_kprobe_add "$KP_GROUP" \
        'p:cpufreq_target __cpufreq_driver_target pol=$arg1:x64 target=$arg2:u32 relation=$arg3:u32' \
        'p:cpufreq_fast cpufreq_driver_fast_switch pol=$arg1:x64 target=$arg2:u32' \
        'r:cpu_util effective_cpu_util cpu=$arg1:s32 cfs=$arg2:u64 min=+0($arg3):u64 max=+0($arg4):u64 ret=$retval:u64' 2>/dev/null)
    KPROBES="${KPROBES:+$KPROBES }$kp_more"
    KPROBES=${KPROBES% }
    kp_events=""
    for kp in $KPROBES; do
        kp_events="$kp_events $KP_GROUP/$kp"
    done
    # the fullest event set the kernel offers: with the kprobes, without
    # them, and without cpu_frequency_limits
    for try in kp full base; do
        case "$try" in
            kp) [ -n "$kp_events" ] || continue; evs="$trace_events$kp_events" ;;
            full) evs=$trace_events ;;
            *) evs="power/cpu_frequency sched/sched_switch" ;;
        esac
        # shellcheck disable=SC2086 # one event per word
        if TRACE_DIR=$(sched_trace_open "testkit-uclamp-$$" "$TRACE_KB" "" $evs 2>"$OUT_DIR/trace.err"); then
            [ "$try" != kp ] || kp_traced=$KPROBES
            trace_events=$evs
            break
        fi
        TRACE_DIR=""
        log_info "Trace instance with $evs unavailable: $(cat "$OUT_DIR/trace.err" 2>/dev/null)"
    done
fi
if [ -n "$TRACE_DIR" ]; then
    if grep -q '\[mono\]' "$TRACE_DIR/trace_clock" 2>/dev/null; then
        log_info "Trace instance $TRACE_DIR ($trace_events; mono clock${kp_traced:+; kprobes $KP_GROUP: $kp_traced}) records the first $TRACE_MS ms of phases 0, 1, 2 and 5 and all of phase 4 (${TRACE_KB} KiB per CPU)"
        case " $kp_traced " in
            *" cpu_util "*) ;;
            *) log_info "No effective_cpu_util return probe (no CONFIG_KPROBE_EVENTS, the symbol is not probeable or the event cannot be enabled): the run queue clamps are not judged per CPU, the uclamp.max frequency check runs only for one-CPU policies and policies whose other CPUs are quiet in sched/debug" ;;
        esac
    else
        log_warn "The trace instance has no mono trace_clock, so its timestamps cannot be matched to the phases: no trace diagnostics"
        tracefs_instance_remove "$TRACE_DIR" >/dev/null 2>&1 || true
        TRACE_DIR=""
    fi
else
    log_warn "No trace ($(cat "$OUT_DIR/trace.err" 2>/dev/null || printf 'not root')): the run queue clamps are not judged per CPU, the uclamp.max frequency check runs only for one-CPU policies and policies whose other CPUs are quiet in sched/debug"
fi

# A pending NTP step lands before the traced phases, not inside one.
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"
MARK=$(kernel_log_mark 2>/dev/null || true)
measured=0
: >"$OUT_DIR/kpi.txt"
for pol in "$@"; do
    name=${pol##*/}
    if [ -n "$POLICIES" ]; then
        case ",$POLICIES," in
            *",$name,"*) ;;
            *) continue ;;
        esac
    fi
    affected=$(read_first_line "$pol/affected_cpus")
    ncpus=0
    for c in $affected; do
        ncpus=$((ncpus + 1))
    done
    load=""
    for c in $affected; do
        cpu_in_list "$c" "$(printf '%s' "$ALLOWED" | tr ' ' ',')" || continue
        load=$c
    done
    if [ -z "$load" ]; then
        log_info "$name: no allowed online CPU in affected_cpus '$affected', not measured"
        continue
    fi
    sampler=""
    for c in $ALLOWED; do
        case " $affected " in
            *" $c "*) ;;
            *) [ -n "$sampler" ] || sampler=$c ;;
        esac
    done
    if [ -z "$sampler" ]; then
        for c in $affected; do
            [ "$c" != "$load" ] && cpu_in_list "$c" "$(printf '%s' "$ALLOWED" | tr ' ' ',')" && sampler=$c && break
        done
    fi
    [ -n "$sampler" ] || sampler=$load
    gov=$(read_first_line "$pol/scaling_governor")
    if [ "$gov" != schedutil ] && ! grep -qw schedutil "$pol/scaling_available_governors" 2>/dev/null; then
        log_warn "$name: governor $gov, schedutil is not in scaling_available_governors: not measured"
        continue
    fi
    cooling=$(cpufreq_policy_cooling_active "$pol") || cooling=""
    user_max=$(cpufreq_policy_user_max_khz "$pol") || user_max=$(read_first_line "$pol/scaling_max_freq")
    if [ "$gov" != schedutil ]; then
        # Snapshot for cleanup: the governor and, for the userspace
        # governor, its scaling_setspeed request.
        request=""
        [ "$gov" != userspace ] || request=$(read_first_line "$pol/scaling_setspeed")
        printf '%s %s %s\n' "$pol" "$gov" "${request:--}" >>"$SNAP"
        if cpufreq_write "$pol/scaling_governor" schedutil 2>/dev/null; then
            log_info "$name: governor $gov -> schedutil for the test${request:+ (userspace request $request kHz restored after)}"
        else
            log_warn "$name: governor $gov, schedutil cannot be selected (reads $(read_first_line "$pol/scaling_governor")): not measured"
            continue
        fi
    fi
    if [ -n "$cooling" ]; then
        log_warn "$name: cpufreq cooling device active ($cooling): scaling_max_freq shows the thermal cap (user maximum $user_max kHz), the expectations use the observed cap; the limits are not written"
    fi
    ineff=""
    ineff_known=0
    if [ -n "$EM_ROOT" ]; then
        ineff=$(energy_model_inefficient_khz "$EM_ROOT" "$load")
        case $? in
            0) ineff_known=1; log_info "$name: energy model inefficient frequencies (kHz): ${ineff:-none}" ;;
            2) ineff_known=1; log_info "$name: no energy model perf domain covers cpu$load, cpufreq skips no frequency" ;;
            *) log_warn "$name: $EM_ROOT/energy_model is unreadable, the inefficient frequencies are unknown" ;;
        esac
    fi
    hw_max=$(read_first_line "$pol/cpuinfo_max_freq")
    ref_high=$(cpufreq_policy_ref_khz "$pol") || ref_high=$hw_max
    table=$(cpufreq_policy_spread_freqs "$pol" 0 | tr '\n' ' ')
    nfreq=$(printf '%s\n' "$table" | wc -w | tr -d ' ')
    log_info "$name: cpus '$affected', load cpu$load, sampler cpu$sampler, $(cpufreq_cpu_policy_state "$load" 2>/dev/null)"
    rate_limit=$(read_first_line "$pol/schedutil/rate_limit_us" 2>/dev/null)
    [ -n "$rate_limit" ] || rate_limit=$(read_first_line "$CPU_ROOT/cpufreq/schedutil/rate_limit_us" 2>/dev/null)
    log_info "$name: driver $(read_first_line "$pol/scaling_driver" 2>/dev/null), schedutil rate_limit_us ${rate_limit:-unknown}"
    if is_unsigned_number "$rate_limit" && [ "$rate_limit" -gt $((SETTLE_MS * 1000)) ]; then
        log_warn "$name: schedutil changes the frequency at most every $((rate_limit / 1000)) ms (rate_limit_us $rate_limit), longer than the $SETTLE_MS ms settle time: a phase can be measured before schedutil reacted"
    fi
    log_info "$name: frequencies (kHz): $table"
    if [ "$nfreq" -lt 2 ]; then
        log_warn "$name: fewer than two frequencies in scaling_available_frequencies, a clamp cannot change the frequency: not measured"
        continue
    fi
    ref_low=$hw_max
    log_info "$name: schedutil reference frequency between $ref_low kHz (cpuinfo_max_freq) and $ref_high kHz (highest table frequency, boost entries included)"
    cap_cpu=$(read_first_line "$CPU_ROOT/cpu$load/cpu_capacity" 2>/dev/null)
    is_unsigned_number "$cap_cpu" || cap_cpu=1024
    half=$((cap_cpu / 2))
    phases="light:def light:min=1024 light:min=$half heavy:min=0 heavy:max=$half light:reset"
    log_info "$name: cpu$load capacity $cap_cpu (uclamp values are on the 0-1024 capacity scale, schedutil requests ref_freq * min(clamp, capacity) / capacity); phases: $phases"

    it=0
    while [ "$it" -lt "$ITERATIONS" ]; do
        it=$((it + 1))
        out="$OUT_DIR/$name-it$it.txt"
        # RT and deadline threads last seen on the policy CPUs: a running RT
        # task holds its CPU's uclamp.min at sched_util_clamp_min_rt_default.
        if sched_rt_dl_tasks "$affected" 20 >"$OUT_DIR/$name-it$it-rtdl.txt"; then
            log_info "$name iteration $it: RT/deadline threads last on cpus '$affected' (most CPU time first):"
            log_file_with_label RT-DL "$OUT_DIR/$name-it$it-rtdl.txt"
        fi
        trace=""
        if [ -n "$TRACE_DIR" ]; then
            : >"$TRACE_DIR/trace" 2>/dev/null || true
            trace="$OUT_DIR/$name-it$it.trace"
            # effective_cpu_util() runs for every CPU energy-aware placement
            # considers: keep the policy CPUs' calls only
            if [ -w "$TRACE_DIR/events/$KP_GROUP/cpu_util/filter" ]; then
                printf '%s\n' "$affected" | awk '{ for (i = 1; i <= NF; i++) printf "%s%s", (i > 1 ? " || " : ""), "cpu == " $i; print "" }' \
                    >"$TRACE_DIR/events/$KP_GROUP/cpu_util/filter" 2>/dev/null || true
            fi
        fi
        snap="$OUT_DIR/$name-it$it-sched"
        it_mark=$(kernel_log_mark 2>/dev/null || true)
        bound=$(( 6 * (PHASE_MS + SETTLE_MS + GAP_MS) / 1000 + 40 ))
        log_info "$name iteration $it: clamped workload on cpu$load, sampler on cpu$sampler"
        sched_load_client_run "$bound" "$out" "$OUT_DIR/$name-it$it.err" uclamp \
            --cpu "$load" --sampler-cpu "$sampler" --policy-dir "$pol" --phases "$phases" \
            --phase-ms "$PHASE_MS" --settle-ms "$SETTLE_MS" --gap-ms "$GAP_MS" --comm "$COMM" \
            --trace-ms "$TRACE_MS" ${trace:+--trace-on "$TRACE_DIR/tracing_on" --trace-phases 0,1,2,4,5 --trace-full-phases 4} \
            ${SCHED_DEBUG:+--snapshot-from "$SCHED_DEBUG" --snapshot-phases 0,4 --snapshot-prefix "$snap"} \
            --cgroup-stat-phases 4
        rc=$?
        if [ -n "$trace" ]; then
            printf '0\n' >"$TRACE_DIR/tracing_on" 2>/dev/null || true
            cp "$TRACE_DIR/trace" "$trace" 2>/dev/null || : >"$trace"
            overruns=$(tracefs_instance_overruns "$TRACE_DIR" 2>/dev/null || printf '0')
            [ "${overruns:-0}" = 0 ] || log_warn "$name iteration $it: the trace buffer overran ($overruns events lost), the trace summary is partial and the phase 4 frequency check is not judged from it"
        fi
        traced_kept=0
        setup=$(grep '^UCLAMP-SETUP ' "$out")
        task_pid=$(system_resource_field "$setup" pid)
        sampler_pid=$(system_resource_field "$setup" sampler_pid)
        log_info "$name iteration $it: $setup"
        if grep -q "^UCLAMP phase=.* setattr_errno=$EOPNOTSUPP " "$out" ||
           grep -q EOPNOTSUPP "$OUT_DIR/$name-it$it.err" 2>/dev/null; then
            if [ "$kcfg_uclamp" = "CONFIG_UCLAMP_TASK=y" ]; then
                test_result_finish FAIL "sched_setattr() rejects utilization clamps with EOPNOTSUPP although the kernel config has CONFIG_UCLAMP_TASK=y: the uclamp syscall interface is broken"
            fi
            test_result_finish_skip_unless_failed "sched_setattr() rejects utilization clamps with EOPNOTSUPP: the kernel has no CONFIG_UCLAMP_TASK (${kcfg_uclamp:-no readable kernel config})"
        fi
        if ! grep -q '^UCLAMP-END ' "$out" || [ "$rc" -ne 0 ]; then
            log_file_tail_with_label CLIENT-ERR "$OUT_DIR/$name-it$it.err" 5
            test_result_record FAIL "$name iteration $it: the clamped workload failed (exit $rc): $(read_last_line "$OUT_DIR/$name-it$it.err")"
            break
        fi
        grep '^UCLAMP ' "$out" | sed 's/ changes=.*//' >"$OUT_DIR/$name-it$it-summary.txt"
        log_file_with_label "$name" "$OUT_DIR/$name-it$it-summary.txt"
        log_info "$name iteration $it frequency changes (ms after the clamp change:kHz) per phase:"
        sed -n 's/^UCLAMP phase=\([0-9]*\) .* changes=\(.*\)$/phase\1 \2/p' "$out" >"$OUT_DIR/$name-it$it-changes.txt"
        log_file_with_label CHANGES "$OUT_DIR/$name-it$it-changes.txt"
        rqsum=""
        if [ -s "$snap.p4.txt" ]; then
            rqsum="$OUT_DIR/$name-it$it-rq.txt"
            if sched_debug_cpu_summary "$snap.p4.txt" "$affected" >"$rqsum"; then
                log_info "$name iteration $it: sched/debug of cpus '$affected' $(system_resource_field "$(grep '^SNAPSHOT phase=4 ' "$out")" t_ms) ms into phase 4 (root cfs_rq signals, queued CFS tasks and those not delayed, RT/DL tasks queued, tasks in state R):"
                log_file_with_label RQ "$rqsum"
            else
                log_info "$name iteration $it: the sched/debug snapshot $snap.p4.txt lists none of cpus '$affected'"
                rqsum=""
            fi
        fi
        rqsum0=""
        if [ -s "$snap.p0.txt" ] && sched_debug_cpu_summary "$snap.p0.txt" "$affected" >"$OUT_DIR/$name-it$it-rq0.txt"; then
            rqsum0="$OUT_DIR/$name-it$it-rq0.txt"
        fi
        endl=$(grep '^UCLAMP-END ' "$out")
        [ "$(system_resource_field "$endl" leftover)" = 0 ] ||
            test_result_record FAIL "$name iteration $it: the clamped task was still present after the run"

        base_med=-1
        base_ok=0
        heavy_med=-1
        for idx in 0 1 2 3 4 5; do
            l=$(grep "^UCLAMP phase=$idx " "$out")
            [ -n "$l" ] || { test_result_record FAIL "$name iteration $it: phase $idx produced no result"; continue; }
            err=$(system_resource_field "$l" setattr_errno)
            rb=$(system_resource_field "$l" readback)
            med=$(system_resource_field "$l" med_khz)
            cap=$(system_resource_field "$l" cap_khz)
            busy_o=$(system_resource_field "$l" others_busy_max)
            busy_l=$(system_resource_field "$l" load_cpu_busy)
            # the task's own PELT signals over the judged samples, and the
            # frequency when the phase started after the idle gap
            pelt_ctx="task util_avg median $(system_resource_field "$l" util_med), util_est median $(system_resource_field "$l" util_est_med), start $(system_resource_field "$l" start_khz) kHz"
            effmin=$(system_resource_field "$l" sched | sed -n 's/.*eff=\([0-9-]*\)\/.*/\1/p')
            effmax=$(system_resource_field "$l" sched | sed -n 's/.*eff=[0-9-]*\/\([0-9-]*\),.*/\1/p')
            # the highest table frequency within the observed scaling_max_freq
            topcap=$(cpufreq_policy_resolve_khz "$pol" "$cap" "$cap" "$ineff") || topcap=$cap
            what="$name it$it phase$idx $(system_resource_field "$l" mode) min=$(system_resource_field "$l" req_min) max=$(system_resource_field "$l" req_max)"
            # preconditions another agent can change while the phase runs: the
            # governor, the policy minimum (frequency QoS floor) and the
            # task's cgroup (a cpu.uclamp.* limit narrows the effective clamps)
            pgov=$(system_resource_field "$l" governor)
            floor=$(system_resource_field "$l" floor_khz)
            is_unsigned_number "$floor" || floor=0
            log_info "$what: governor ${pgov:-unknown}, policy minimum $floor kHz (scaling_min_freq changes ms:kHz $(system_resource_field "$l" min_changes)), task cgroup $(system_resource_field "$l" cgroup) (cpu.uclamp.min/max $(system_resource_field "$l" cg_uclamp))"
            if [ "$err" != 0 ]; then
                test_result_record FAIL "$what: sched_setattr() failed with errno $err"
                continue
            fi
            if [ "$(system_resource_field "$l" samples)" -lt 5 ] 2>/dev/null; then
                test_result_record FAIL "$what: only $(system_resource_field "$l" samples) frequency samples were taken by the clamped task"
                continue
            fi
            case "$pgov" in
                ""|-|schedutil) ;;
                *)
                    log_warn "$what: not judged, the governor was $pgov during the phase (changed by another agent), schedutil did not set the frequency"
                    [ "$idx" != 0 ] || base_ok=0
                    [ "$idx" != 3 ] || heavy_med=-1
                    continue
                    ;;
            esac
            case "$idx" in
                0)
                    base_med=$med
                    if decimal_compare "$med" lt "$topcap"; then
                        base_ok=1
                        log_info "$what: unclamped light median $med kHz (cap $topcap kHz; $pelt_ctx)"
                    else
                        trace_at_cap "$trace" "$out" 0 "$what: unclamped light load at the cap" && traced_kept=1
                        held=""
                        decimal_compare "$floor" lt "$topcap" ||
                            held=", held there by the policy minimum $floor kHz ($(floor_holder "$trace.p0.txt" "$floor"))"
                        # the CFS utilization schedutil read on the load
                        # CPU, next to the task's own util_avg
                        cfs0=""
                        if phase_inputs 0 "$cap_cpu" "$OUT_DIR/$name-it$it-p0-inputs.txt"; then
                            cfs0=$(system_resource_field "$(grep "^input cpu=$load " "$OUT_DIR/$name-it$it-p0-inputs.txt")" cfs_max)
                        fi
                        leak0=$(leak_notes "$rqsum0")
                        log_warn "$what: the unclamped 25% load already runs at the cap ($med kHz >= $topcap kHz$held, other CPUs of the policy up to ${busy_o}% busy; $pelt_ctx; cpu$load CFS utilization schedutil read up to ${cfs0:-unknown (no schedutil input trace)} of capacity $cap_cpu${leak0:+; sched/debug in phase 0: $leak0}): the boost checks are not judged in this iteration"
                    fi
                    ;;
                1|2)
                    want=$( [ "$idx" = 1 ] && printf 1024 || printf '%s' "$half")
                    if [ "$rb" != "$want/1024" ]; then
                        test_result_record FAIL "$what: sched_getattr() reads clamps $rb after setting min=$want, expected $want/1024"
                        continue
                    fi
                    e=$effmin
                    is_unsigned_number "$e" || e=$want
                    [ "$e" -ge "$want" ] || log_warn "$what: effective uclamp.min is $e, below the requested $want (sched_util_clamp_min or the cgroup cpu.uclamp.min limit it); the expectation uses $e"
                    # The run queue uclamp.min is the task's while it is
                    # queued and drops when it sleeps, so schedutil reads it
                    # in part of the task CPU's evaluations. A queued RT
                    # task raises it too (sched_util_clamp_min_rt_default),
                    # so the share must clearly exceed the unclamped phase
                    # 0's at the same level: phase 1 counts evaluations at
                    # or above $e, phase 2 those at exactly $e.
                    inputs="$OUT_DIR/$name-it$it-p$idx-inputs.txt"
                    if phase_inputs "$idx" "$e" "$inputs"; then
                        if [ "$idx" = 1 ]; then
                            mf=min_ge
                            mw="at least $e"
                        else
                            mf=min_eq
                            mw="at $e"
                        fi
                        evaluation_share "$inputs" "$load" "$mf"
                        cnt=$es_c n=$es_n sh=$es_pm
                        phase_inputs 0 "$e" "$inputs.p0" || : >"$inputs.p0"
                        evaluation_share "$inputs.p0" "$load" "$mf"
                        cnt0=$es_c n0=$es_n sh0=$es_pm
                        shares="$mw in $cnt of $n evaluations ($sh per mille), unclamped phase 0 in $cnt0 of $n0 ($sh0 per mille)"
                        if [ "$n" -lt 10 ]; then
                            log_warn "$what: the run queue uclamp.min of cpu$load is not judged: schedutil evaluated it $n times in the trace window (fewer than 10)"
                        elif decimal_compare "$busy_l" lt 10; then
                            log_warn "$what: the run queue uclamp.min of cpu$load is not judged: the clamped task ran ${busy_l}% there"
                        elif [ "$cnt" -eq 0 ]; then
                            traced_kept=1
                            judged min FAIL "$what: schedutil never read cpu$load's run queue uclamp.min $mw in $n evaluations (highest $(system_resource_field "$(grep "^input cpu=$load " "$inputs")" min_max)) while the task with effective uclamp.min $e ran ${busy_l}% there: the run queue clamp did not take the task's uclamp.min (inputs $inputs)"
                        elif [ "$n0" -lt 10 ]; then
                            log_warn "$what: the run queue uclamp.min of cpu$load is not judged: schedutil read it $mw in $cnt of $n evaluations, but evaluated it $n0 times in the unclamped phase 0 (fewer than 10), so the share other tasks (an RT task at sched_util_clamp_min_rt_default) reach without the clamp is unknown"
                        elif [ "$cnt" -ge 3 ] && [ "$sh" -ge 100 ] && [ "$sh" -ge $((sh0 * 2)) ] && [ "$sh" -ge $((sh0 + 50)) ]; then
                            judged min PASS "$what: schedutil read cpu$load's run queue uclamp.min $shares; the 25% task is queued in part of them, so the CPU asked for at least perf $((e < cap_cpu ? e : cap_cpu))"
                        else
                            log_warn "$what: the run queue uclamp.min of cpu$load is not judged: schedutil read it $shares, not clearly more than without the clamp (at least 3, 100 per mille, twice and 50 per mille above phase 0's), so other tasks (an RT task at sched_util_clamp_min_rt_default) can explain it (inputs $inputs)"
                        fi
                    fi
                    [ "$e" -le "$cap_cpu" ] || e=$cap_cpu
                    exp=$(cpufreq_policy_resolve_khz "$pol" $((ref_low * e / cap_cpu)) "$cap" "$ineff")
                    if [ "$base_ok" -ne 1 ]; then
                        log_info "$what: median $med kHz, expected >= $exp kHz, not judged (baseline at the cap)"
                    elif ! decimal_compare "$base_med" lt "$exp"; then
                        log_info "$what: median $med kHz, not judged: the unclamped light load already ran at $base_med kHz, at or above the $exp kHz the boost expects, so the boost is not observable"
                    elif decimal_compare "$floor" ge "$exp"; then
                        log_warn "$what: median $med kHz, not judged: the policy minimum $floor kHz is at or above the $exp kHz the boost expects ($(floor_holder "$trace.p$idx.txt" "$floor")), the boost is not observable"
                    elif decimal_compare "$busy_o" gt "$OTHERS_MAX"; then
                        log_warn "$what: median $med kHz, expected >= $exp kHz, not judged: another CPU of the policy was ${busy_o}% busy (> $OTHERS_MAX), and its own demand can raise the shared frequency"
                    elif decimal_compare "$med" ge "$exp"; then
                        judged min PASS "$what: the boosted 25% load ran at median $med kHz (p10 $(system_resource_field "$l" p10_khz)), at least $exp kHz that effective uclamp.min $e of capacity $cap_cpu maps to (unclamped $base_med kHz); at the cap after $(system_resource_field "$l" at_cap_ms) ms" freq
                    else
                        judged min FAIL "$what: the boosted 25% load ran at median $med kHz (p10 $(system_resource_field "$l" p10_khz) p90 $(system_resource_field "$l" p90_khz)), below the $exp kHz that effective uclamp.min $e of capacity $cap_cpu maps to (ref $ref_low kHz, cap $cap kHz, unclamped $base_med kHz; $pelt_ctx): schedutil ignored uclamp.min" freq
                    fi
                    printf 'policy=%s it=%s phase=%s median_khz=%s expected_khz=%s min%s_at_cap_ms=%s\n' "$name" "$it" "$idx" "$med" "$exp" "$want" "$(system_resource_field "$l" at_cap_ms)" >>"$OUT_DIR/kpi.txt"
                    ;;
                3)
                    heavy_med=$med
                    log_info "$what: unclamped CPU-bound median $med kHz (cap $topcap kHz; $pelt_ctx)"
                    ;;
                4)
                    if [ "$rb" != "0/$half" ]; then
                        test_result_record FAIL "$what: sched_getattr() reads clamps $rb after setting min=0 max=$half, expected 0/$half"
                        continue
                    fi
                    e=$effmax
                    is_unsigned_number "$e" || e=$half
                    # effective_cpu_util() caps the run queue uclamp.max at
                    # the CPU capacity
                    lvl=$((e < cap_cpu ? e : cap_cpu))
                    fq_hold=""
                    fq_skip=""
                    p4_from=""
                    # Phase 4 is traced to its end: the inputs and the
                    # per-CPU check cover the samples the median judges,
                    # from --settle-ms after the clamp change.
                    inputs="$OUT_DIR/$name-it$it-p4-inputs.txt"
                    if phase_inputs 4 "$lvl" "$inputs" "$SETTLE_MS"; then
                        p4_applied=$pw_applied
                        p4_from=$pw_from
                        p4_to=$pw_to
                        log_info "$what: schedutil inputs per policy CPU over the judged samples, $SETTLE_MS ms after the clamp change to the end of the phase ($(( (p4_to - p4_from) / 1000000 )) ms; perf = max(min, min(ret + 25%, max)), the request of that CPU; counts against $lvl):"
                        log_file_with_label INPUTS "$inputs"
                        il=$(grep "^input cpu=$load " "$inputs")
                        n=$(system_resource_field "$il" n)
                        le=$(system_resource_field "$il" max_le)
                        if ! is_unsigned_number "$n" || [ "$n" -lt 10 ]; then
                            log_warn "$what: the run queue uclamp.max of cpu$load is not judged: schedutil evaluated it ${n:-0} times in the judged window (fewer than 10)"
                        elif [ $((le * 2)) -ge "$n" ]; then
                            judged max PASS "$what: schedutil read cpu$load's run queue uclamp.max at most $lvl (the task's effective uclamp.max $e) in $le of $n evaluations (lowest $(system_resource_field "$il" max_min), last $(system_resource_field "$il" max_last)): the CPU-bound task asked for perf $(system_resource_field "$il" perf_last) at the end of the window"
                        else
                            traced_kept=1
                            others=$(load_cpu_others "$p4_from" "$p4_to" "$OUT_DIR/$name-it$it-p4-load.txt") || others="unknown no-sched_switch-summary"
                            if decimal_compare "${others%% *}" gt "$OTHERS_LOAD_MAX"; then
                                log_warn "$what: the run queue uclamp.max of cpu$load is not judged: it was above $lvl in $((n - le)) of $n evaluations (lowest $(system_resource_field "$il" max_min), last $(system_resource_field "$il" max_last)), but other tasks ran ${others%% *}% of the window there (> $OTHERS_LOAD_MAX; ${others#* }), and while one with a higher uclamp.max is queued the run queue uclamp.max is that task's (activity $OUT_DIR/$name-it$it-p4-load.txt)"
                            elif max_fail_context "$OUT_DIR/$name-it$it-p4-load.txt" && [ -n "$mf_not" ]; then
                                log_warn "$what: the run queue uclamp.max of cpu$load is not judged: it was above $lvl in $((n - le)) of $n evaluations (lowest $(system_resource_field "$il" max_min), last $(system_resource_field "$il" max_last)), but $mf_not"
                            else
                                judged max FAIL "$what: schedutil read cpu$load's run queue uclamp.max above $lvl in $((n - le)) of $n evaluations (lowest $(system_resource_field "$il" max_min), last $(system_resource_field "$il" max_last)) while the CPU-bound task with effective uclamp.max $e ran there, other tasks ${others%% *}% (${others#* }): the run queue clamp did not follow the task's uclamp.max (sched/debug cpu$load: $(rq_view "$load"); inputs $inputs)"
                            fi
                        fi
                        holders=$(sibling_holders "$inputs" "$lvl")
                        if [ "${overruns:-0}" != 0 ]; then
                            fq_hold="the trace buffer overran ($overruns events lost), the inputs of the other CPUs of the policy in the judged window are incomplete"
                        elif [ -n "$holders" ]; then
                            traced_kept=1
                            # the highest perf of the holders only
                            top=""
                            for hc in $(sibling_holders "$inputs" "$lvl" cpus); do
                                hp=$(grep "^input cpu=$hc " "$inputs" | sed -n 's/.* perf_max=\([0-9]*\) .*/\1/p')
                                [ -n "$hp" ] || continue
                                [ -n "$top" ] && [ "$top" -ge "$hp" ] || top=$hp
                            done
                            if [ -n "$top" ]; then
                                fq_hold="other CPUs of the policy asked for more than perf $lvl, up to perf $top (about $(cpufreq_policy_resolve_khz "$pol" $((ref_low * (top < cap_cpu ? top : cap_cpu) / cap_cpu)) "$cap" "$ineff") kHz), and schedutil runs a shared policy at its highest request: $holders"
                            else
                                fq_hold="other CPUs of the policy have no traced schedutil input in the window, so their requests are unknown, and schedutil runs a shared policy at its highest request: $holders"
                            fi
                        fi
                    elif [ "$ncpus" -le 1 ]; then
                        :
                    elif sib=$(quiet_by_rq "$lvl"); then
                        [ -z "$sib" ] || fq_skip="no schedutil input trace, and sched/debug shows other CPUs of the policy that can ask for more than perf $lvl: $sib"
                    else
                        fq_skip="no schedutil input trace (kprobe events) and no sched/debug snapshot: the requests of the other CPUs of the policy are unknown"
                    fi
                    exp=$(cpufreq_policy_resolve_khz "$pol" $(( (ref_high * e + cap_cpu - 1) / cap_cpu )) "$cap" "$ineff")
                    if [ "$ineff_known" -ne 1 ]; then
                        exp_step=$(cpufreq_table_next_khz "$table" "$exp") || exp_step=$exp
                        [ "$exp_step" -le "$cap" ] 2>/dev/null || exp_step=$exp
                        log_info "$what: limit $exp kHz raised one table step to $exp_step kHz, because an inefficient $exp kHz would resolve higher and the energy model is not readable"
                        exp=$exp_step
                    fi
                    printf 'policy=%s it=%s phase=%s median_khz=%s expected_max_khz=%s heavy_khz=%s\n' "$name" "$it" "$idx" "$med" "$exp" "$heavy_med" >>"$OUT_DIR/kpi.txt"
                    if decimal_compare "$med" gt "$exp"; then
                        trace_at_cap "$trace" "$out" 4 "$what: median $med kHz above the $exp kHz uclamp.max level (cap $topcap kHz)" && traced_kept=1
                    fi
                    if ! decimal_compare "$heavy_med" gt "$exp"; then
                        log_info "$what: not judged, the unclamped CPU-bound load ran at $heavy_med kHz, not above the $exp kHz clamp level"
                    elif decimal_compare "$floor" gt "$exp"; then
                        log_warn "$what: not judged, median $med kHz: the policy minimum $floor kHz is above the $exp kHz uclamp.max level ($(floor_holder "$trace.p4.txt" "$floor")); schedutil cannot request below the policy minimum (cpufreq_driver_resolve_freq clamps to policy->min)"
                    elif decimal_compare "$med" le "$exp" && decimal_compare "$med" lt "$heavy_med"; then
                        # other CPUs of a shared policy can only raise it
                        judged max PASS "$what: the CPU-bound load was held at median $med kHz (p90 $(system_resource_field "$l" p90_khz)), at most the $exp kHz that effective uclamp.max $e maps to, below $heavy_med kHz unclamped${fq_hold:+, although other CPUs of the policy could have held it higher}${busy_o:+ (others up to ${busy_o}% busy)}" freq
                    elif decimal_compare "$busy_o" gt "$OTHERS_MAX"; then
                        log_warn "$what: median $med kHz above the $exp kHz uclamp.max level, not judged: another CPU of the policy was ${busy_o}% busy (> $OTHERS_MAX), and its own demand sets the shared frequency"
                    elif [ -n "$fq_hold" ]; then
                        log_warn "$what: the policy frequency (median $med kHz, above the uclamp.max level $exp kHz) is not judged: $fq_hold"
                    elif [ -n "$fq_skip" ]; then
                        test_result_record SKIP "$what: the policy frequency check (median $med kHz, above the uclamp.max level $exp kHz) is skipped: $fq_skip"
                    else
                        # Cross-check schedutil's own raw requests. A
                        # CPU's request is at most its bound max(min, max)
                        # whatever its utilization (sugov_effective_cpu_perf
                        # caps the iowait boost too), so a raw request above
                        # the level is explained only by a CPU whose bound
                        # was above it.
                        fq_not=""
                        raw_note=""
                        case " $kp_traced " in
                            *" sugov_request "*) has_req=1 ;;
                            *) has_req=0 ;;
                        esac
                        if [ "$has_req" = 1 ] && [ -n "$p4_from" ]; then
                            raw_lvl=$(( (ref_high * lvl + cap_cpu - 1) / cap_cpu ))
                            raw_top=$(sched_trace_raw_request "$trace" "$affected" "$p4_from" "$p4_to" top)
                            raw_src="in the judged window"
                            if [ -z "$raw_top" ]; then
                                raw_top=$(sched_trace_raw_request "$trace" "$affected" "$p4_applied" "$p4_from" last)
                                raw_src="made after the clamp change, before the judged window, and still in force"
                            fi
                            perf_top=$(sed -n 's/^input .* perf_max=\([0-9]*\) .*/\1/p' "$inputs" | sort -n | tail -n 1)
                            bound_top=$(sed -n 's/^input .* bound_max=\([0-9]*\).*/\1/p' "$inputs" | sort -n | tail -n 1)
                            bound_over=$(awk -v lvl="$lvl" '$1 == "input" { for (i = 2; i <= NF; i++) { split($i, kv, "="); f[kv[1]] = kv[2] } if (f["bound_max"] + 0 > lvl) printf "%scpu%s bound %s", (k++ ? ", " : ""), f["cpu"], f["bound_max"] }' "$inputs")
                            if [ -z "$raw_top" ]; then
                                fq_not="schedutil made no raw frequency request after the clamp change in the trace, so the request behind the frequency is unknown"
                            elif [ "$raw_top" -gt "$raw_lvl" ] && [ -n "$bound_over" ]; then
                                fq_not="schedutil requested up to $raw_top kHz raw ($raw_src), above the $raw_lvl kHz perf $lvl maps to, and a policy CPU's bound max(min, max) was above $lvl ($bound_over), so an input the model leaves out there, such as the iowait boost, can explain the request"
                            elif [ "$raw_top" -gt "$raw_lvl" ]; then
                                raw_note="; schedutil requested up to $raw_top kHz raw ($raw_src), above the $raw_lvl kHz perf $lvl maps to, while every policy CPU's bound max(min, max) stayed at most $lvl (highest ${bound_top:-?}; highest modelled perf ${perf_top:-?}), which caps any input including the iowait boost: schedutil's raw request exceeded the uclamp.max level"
                            else
                                raw_note="; schedutil's raw requests reached $raw_top kHz ($raw_src; perf $lvl maps to at most $raw_lvl kHz; highest modelled perf ${perf_top:-?})"
                            fi
                        fi
                        if [ -n "$fq_not" ]; then
                            log_warn "$what: the policy frequency (median $med kHz, uclamp.max level $exp kHz) is not judged: $fq_not"
                        else
                            judged max FAIL "$what: the CPU-bound load ran at median $med kHz (p10 $(system_resource_field "$l" p10_khz) p90 $(system_resource_field "$l" p90_khz)), above the $exp kHz that effective uclamp.max $e of capacity $cap_cpu maps to (ref up to $ref_high kHz; unclamped $heavy_med kHz; others ${busy_o}% busy; $pelt_ctx$raw_note), although no other CPU of the policy asked for more: schedutil ignored uclamp.max" freq
                        fi
                    fi
                    ;;
                5)
                    if [ "$rb" != "0/1024" ]; then
                        test_result_record FAIL "$what: sched_getattr() reads clamps $rb after the reset (-1), expected the defaults 0/1024"
                        continue
                    fi
                    # the run queue keeps the last uclamp.max while idle, so
                    # after the reset schedutil reads the default again
                    inputs="$OUT_DIR/$name-it$it-p5-inputs.txt"
                    if ! is_unsigned_number "$effmax" || [ "$effmax" -le "$half" ]; then
                        log_info "$what: the run queue uclamp.max is not judged, the effective uclamp.max after the reset is ${effmax:-unknown} (a cgroup cpu.uclamp.max limit)"
                    elif [ "$sampler" = "$load" ]; then
                        log_info "$what: the run queue uclamp.max of cpu$load is not judged: the sampler, at uclamp.max 0, shares that CPU (one allowed CPU), so the run queue reads 0 while only it is queued and keeps 0 when the CPU idles after it"
                    elif phase_inputs 5 "$half" "$inputs"; then
                        il=$(grep "^input cpu=$load " "$inputs")
                        n=$(system_resource_field "$il" n)
                        le=$(system_resource_field "$il" max_le)
                        if ! is_unsigned_number "$n" || [ "$n" -lt 10 ]; then
                            log_warn "$what: the run queue uclamp.max of cpu$load is not judged: schedutil evaluated it ${n:-0} times in the trace window (fewer than 10)"
                        elif [ $((le * 2)) -gt "$n" ]; then
                            traced_kept=1
                            judged reset FAIL "$what: after the reset schedutil still read cpu$load's run queue uclamp.max at most $half, the uclamp.max before it, in $le of $n evaluations (last $(system_resource_field "$il" max_last)): the reset did not restore the default uclamp.max (inputs $inputs)"
                        else
                            judged reset PASS "$what: after the reset schedutil read cpu$load's run queue uclamp.max above $half in $((n - le)) of $n evaluations (last $(system_resource_field "$il" max_last)): the uclamp.max limit was dropped"
                        fi
                    fi
                    if [ "$base_ok" -ne 1 ]; then
                        log_info "$what: median $med kHz, not judged (baseline at the cap)"
                    elif ! decimal_compare "$floor" lt "$topcap"; then
                        log_warn "$what: median $med kHz, not judged: the policy minimum $floor kHz is at the cap $topcap kHz ($(floor_holder "$trace.p5.txt" "$floor"))"
                    elif decimal_compare "$busy_o" gt "$OTHERS_MAX" || decimal_compare "$busy_l" gt 60; then
                        log_warn "$what: not judged, the policy CPUs were busy (others ${busy_o}%, load cpu ${busy_l}%)"
                    elif decimal_compare "$med" lt "$topcap"; then
                        judged reset PASS "$what: after the reset the 25% load ran at median $med kHz, below the cap $topcap kHz again (unclamped $base_med kHz)" freq
                    else
                        judged reset FAIL "$what: after the reset the 25% load still ran at median $med kHz, at the cap $topcap kHz (unclamped $base_med kHz before the boost; $pelt_ctx): the uclamp.min boost was not dropped" freq
                    fi
                    ;;
            esac
        done
        # keep a raw trace only when a phase was summarized from it, failed
        # or was held by other CPUs
        [ -z "$trace" ] || [ "$traced_kept" = 1 ] || rm -f "$trace"
        measured=$((measured + 1))
    done
done

log_info "KPI per policy, iteration and phase:"
log_file_with_label KPI "$OUT_DIR/kpi.txt"
sched_kpi_summary "$OUT_DIR/kpi.txt" min1024_at_cap_ms
sched_kernel_fault_check "$MARK" "$OUT_DIR" "scheduler or schedutil" || true

[ "$measured" -gt 0 ] ||
    test_result_finish_skip_unless_failed "no CPUFreq policy could be measured: none has an allowed online CPU, schedutil and two frequencies${POLICIES:+ among $POLICIES}"
coverage="uclamp.min checks judged $JUDGED_MIN ($JUDGED_FREQ_MIN policy frequency, $((JUDGED_MIN - JUDGED_FREQ_MIN)) per-CPU run queue clamp), uclamp.max $JUDGED_MAX ($JUDGED_FREQ_MAX frequency, $((JUDGED_MAX - JUDGED_FREQ_MAX)) run queue clamp), reset $JUDGED_RESET ($JUDGED_FREQ_RESET frequency, $((JUDGED_RESET - JUDGED_FREQ_RESET)) run queue clamp)"
log_info "Coverage: $coverage (a check not judged names its reason above)"
[ "$JUDGED_MAX" -gt 0 ] ||
    test_result_finish_skip_unless_failed "no uclamp.max check could be judged on any policy ($coverage): no run queue uclamp.max was traced (kprobe events) or decidable, and no uclamp.max frequency check was (the log names the reason per phase)"
if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ] && { [ "$JUDGED_MIN" -eq 0 ] || [ "$JUDGED_RESET" -eq 0 ] || [ "$JUDGED_FREQ_MAX" -eq 0 ]; }; then
    missing=""
    [ "$JUDGED_MIN" -gt 0 ] || missing="the uclamp.min boost"
    [ "$JUDGED_RESET" -gt 0 ] || missing="${missing:+$missing, }the reset"
    [ "$JUDGED_FREQ_MAX" -gt 0 ] || missing="${missing:+$missing, }the uclamp.max frequency check (uclamp.max was judged on the per-CPU run queue clamp only)"
    test_result_finish PASS "$TESTNAME PASS with partial coverage: $missing not judged ($coverage)"
fi
test_result_finish
