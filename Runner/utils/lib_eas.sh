#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Shared helpers for the Sched_EAS_* suites: Energy Aware Scheduling tunable,
# energy model detection, CPU capacity classification and the placement
# workload client. Sourced after functestlib.sh.

# shellcheck disable=SC2034 # Variables are consumed by the sourcing suites.
EAS_SYSCTL="${EAS_SYSCTL:-/proc/sys/kernel/sched_energy_aware}"
EAS_CPU_ROOT="${EAS_CPU_ROOT:-/sys/devices/system/cpu}"
EAS_EM_DEBUGFS="${EAS_EM_DEBUGFS:-/sys/kernel/debug/energy_model}"
EAS_CAPS=""
EAS_CAP_MIN=""
EAS_CAP_MAX=""
# Online maximum-capacity CPUs, comma separated (eas_build_caps).
EAS_BIG_CPUS=""
EAS_ORIG=""
EAS_ORIG_SAVED=0
# CPUs of the perf domain(s) the energy model makes cheapest for a light
# task (eas_em_domains), and the evidence behind the choice.
EAS_EXPECT_CPUS=""
EAS_EXPECT_NOTE=""
# Upper bound of the utilization a light task (800 us busy every 16.8 ms,
# about 5%) can add to the CPU it wakes on, on the 1024 scale: a 1024 CPU at
# its highest frequency. On a smaller or slower CPU it adds less, so
# eas_em_domains expects every domain where the task adds the least energy
# for some task utilization from 1 to this bound.
EAS_TASK_UTIL=64
# Scheduler debug file with the per-CPU cfs_rq utilization, empty for the
# sched/debug file beside EAS_EM_DEBUGFS.
EAS_SCHED_DEBUG="${EAS_SCHED_DEBUG:-}"
# Set by eas_em_domains when the runnable accounting is inflated.
EAS_LEAK_NOTE=""
# Perf domains whose cost is within this factor of the cheapest one are all
# accepted as the expected domain: find_energy_efficient_cpu() compares
# estimates that also depend on the utilization already on each domain.
EAS_EM_TIE=1.10
# Snapshots eas_em_domains_observable takes, EAS_EM_RESAMPLE_S seconds
# apart, while the expected domain holds a maximum-capacity CPU. A snapshot
# also sees the suite's own short-lived processes: a forked task starts
# with up to half the spare capacity of its CPU, all of it on an idle CPU
# (post_init_entity_util_avg()), and an exited one leaves an idle CPU's
# cfs_rq utilization only at its next blocked-load update. On a small CPU
# that raises its domain's state in the estimate, so a bigger domain can
# look cheapest for a light task.
# PELT halves such utilization every 32 ms, a load that persists shows in
# every snapshot.
EAS_EM_SAMPLES=4
EAS_EM_RESAMPLE_S=1
# Busy limit per CPU for the placement checks. The root domain is marked
# overutilized (check_update_overutilized_status() in fair.c) when a CPU's
# cpu_util_cfs() does not fit its capacity (cpu_overutilized(),
# util_fits_cpu(), 80% margin), and select_task_rq_fair() then skips
# find_energy_efficient_cpu(). rd->overutilized is not exposed to user
# space (no debugfs file, sched_overutilized_tp is a bare tracepoint), so
# the per-CPU busy time stands in for it: frequency-invariant utilization is
# at most the busy fraction times the capacity, so a CPU at or below this
# busy fraction does not overutilize the root domain.
EAS_BUSY_MAX=0.80
# Seconds at the start of a judged light run whose wakeups are not counted
# (client --ramp): a new task starts with the initial utilization
# post_init_entity_util_avg() gives it, up to half the spare capacity of its
# fork CPU, which needs a few 32 ms PELT half-lives to decay below a small
# CPU's fit margin.
EAS_LIGHT_SETTLE=0.5
# Seconds the client waits for an idle 0.5 s window before a placement check.
EAS_IDLE_WAIT=10
# Seconds the first idle-gated run of a suite waits for the system to settle
# (eas_settle). A suite started soon after boot can find one CPU held for
# tens of seconds by an asynchronous device probe (a kworker of the async
# workqueue), which is not the state a placement check judges. The wait
# ends at the first idle 0.5 s window, so a settled system loses 0.5 s.
EAS_SETTLE_WAIT=90
# Result of eas_settle: empty before it ran, then idle, busy or not-run.
EAS_SETTLE_STATE=""
# Samples outside the busy intervals needed to judge a ratio from a run that
# had busy intervals (eas_judge, eas_check_workers). Fewer is "not judged".
EAS_MIN_CLEAN=20
# Directory for the tunable write errno file, set by eas_preflight.
EAS_OUT_DIR=""
# Kernel log mark (kernel_log_mark) the suites take before they start
# (eas_log_mark), empty when the kernel log is unreadable.
EAS_LOG_MARK=""
# Fault blocks attributed to the scheduler and energy model: a WARN or BUG
# raised in the scheduler core, fair class, PELT, topology, schedutil or
# energy model code, or a stack through the sysctl handler, the
# sched-domain rebuild a write triggers, the affinity change of the widen
# check, the EAS energy estimate or the energy model. Hot paths such as
# select_task_rq_fair(), load balancing or the schedutil update hooks are
# matched by the file of the WARN only, because an unrelated fault in an
# interrupt can show them as interrupted frames. EAS_FAULT_EXCLUDE drops the __might_sleep()
# and __might_resched() reports, raised in core.c for a caller elsewhere.
EAS_FAULT_REGEX='kernel/sched/(core|fair|pelt|syscalls|topology|cpufreq_schedutil)\.c|kernel/sched/sched\.h|kernel/power/energy_model\.c|(^|[^[:alnum:]_])(sched_energy_aware_handler|sched_energy_set|build_perf_domains|partition_sched_domains[a-z_]*|rebuild_sched_domains[a-z_]*|build_sched_domains|cpu_attach_domain|affine_move_task|__set_cpus_allowed_ptr[a-z_]*|__sched_setaffinity|find_energy_efficient_cpu|compute_energy|em_cpu_energy|em_pd_[a-z_]+|em_dev_[a-z_]+)\+'
EAS_FAULT_EXCLUDE='(^|[^[:alnum:]_])__might_(sleep|resched)\+'

# eas_value
# Print the current tunable value, or nothing when it is unreadable.
eas_value() {
    sysfs_attr_read "$EAS_SYSCTL"
}

# eas_errfile
# Print the file that receives the errno string of a tunable write.
eas_errfile() {
    printf '%s/sysctl-write.err\n' "${EAS_OUT_DIR:-$PWD}"
}

# eas_set <0|1>
# Write the tunable and verify the readback. Logs value, rc, errno and
# readback.
eas_set() {
    eas_want="$1"
    if sysfs_attr_write "$EAS_SYSCTL" "$eas_want" "$(eas_errfile)"; then
        eas_wrc=0
    else
        eas_wrc=1
    fi
    eas_werr=$(cat "$(eas_errfile)" 2>/dev/null)
    eas_got=$(eas_value)
    log_info "EAS write=$eas_want rc=$eas_wrc err='${eas_werr:-none}' readback=${eas_got:-<none>}"
    [ "$eas_wrc" -eq 0 ] && [ "$eas_got" = "$eas_want" ]
}

# eas_save_orig
# Remember the tunable value so eas_restore can put it back.
eas_save_orig() {
    EAS_ORIG=$(eas_value)
    EAS_ORIG_SAVED=1
}

# eas_restore
# Restore the saved tunable value and verify the readback. Return 0 when the
# tunable holds the original value (an unchanged value is already clean) and
# 1 when the write failed or the readback differs.
eas_restore() {
    [ "$EAS_ORIG_SAVED" -eq 1 ] || return 0
    [ -n "$EAS_ORIG" ] || return 0
    if [ "$(eas_value)" != "$EAS_ORIG" ]; then
        sysfs_attr_write "$EAS_SYSCTL" "$EAS_ORIG" "$(eas_errfile)" ||
            log_warn "Could not restore sched_energy_aware to $EAS_ORIG: $(cat "$(eas_errfile)" 2>/dev/null)"
    fi
    eas_rgot=$(eas_value)
    if [ "$eas_rgot" != "$EAS_ORIG" ]; then
        log_warn "sched_energy_aware is '$eas_rgot' after restore, original '$EAS_ORIG'"
        return 1
    fi
    EAS_ORIG_SAVED=0
    return 0
}

# eas_debugfs_prepare
# Mount debugfs when EAS_EM_DEBUGFS is under an unmounted /sys/kernel/debug,
# so the energy model tables can be read (debugfs_root_mount_owned). When
# debugfs is mounted elsewhere, EAS_EM_DEBUGFS follows that mount.
# eas_cleanup removes a mount made here. Returns 1 when the tables stay
# unreachable.
eas_debugfs_prepare() {
    [ -d "$EAS_EM_DEBUGFS" ] && return 0
    case "$EAS_EM_DEBUGFS" in
        /sys/kernel/debug/*) ;;
        *) return 1 ;;
    esac
    if ! debugfs_root_mount_owned; then
        log_warn "debugfs is not mounted and could not be mounted, the energy model tables are unreadable"
        return 1
    fi
    if [ "${DEBUGFS_MOUNTED_BY_TEST:-0}" -eq 1 ]; then
        log_info "Mounted debugfs at $DEBUGFS_ROOT to read the energy model tables"
    fi
    EAS_EM_DEBUGFS="$DEBUGFS_ROOT/${EAS_EM_DEBUGFS#/sys/kernel/debug/}"
    [ -d "$EAS_EM_DEBUGFS" ]
}

# eas_cleanup
# Restore the tunable (eas_restore) and remove a debugfs mount made by
# eas_debugfs_prepare. Returns 1 when either fails, for TEST_RESULT_CLEANUP.
eas_cleanup() {
    eas_cl_rc=0
    eas_restore || eas_cl_rc=1
    if ! debugfs_release_owned_mount; then
        log_warn "Could not unmount the debugfs mount this test made at /sys/kernel/debug"
        eas_cl_rc=1
    fi
    return "$eas_cl_rc"
}

# eas_log_mark
# Set EAS_LOG_MARK to a kernel_log_mark mark for eas_kernel_log_check, empty
# when the kernel log is unreadable, and log it.
eas_log_mark() {
    EAS_LOG_MARK=$(kernel_log_mark 2>/dev/null) || EAS_LOG_MARK=""
    log_info "Kernel log mark: ${EAS_LOG_MARK:-none, the kernel log is unreadable}"
}

# eas_kernel_log_check <outdir>
# Check the kernel log since EAS_LOG_MARK for fault blocks attributed to
# EAS_FAULT_REGEX, without the blocks whose header EAS_FAULT_EXCLUDE matches
# (kernel_log_since, kernel_log_split_faults). The scan prints its
# parameters, the window status and size, every fault block it collected
# and every header it dropped (kernel_log_fault_annotate) with the class and
# the rule that decided it (benign: a header line dropped by
# EAS_FAULT_EXCLUDE; counted: attributed through EAS_FAULT_REGEX, with the
# text that matched; other: outside the checked code, not judged) and a
# summary. Counted blocks are also printed as EAS-KERNEL-FAULT. The window
# is kept in <outdir>/kernel-during-test.log, the blocks in kernel-faults.log
# and kernel-faults-other.log, the dropped headers in
# kernel-faults-benign.log and the block starts in kernel-faults-starts.log.
# EAS_KLOG_FIRST is set to the first counted header, for the caller's FAIL.
# Note the return code is the inverse of kernel_log_split_faults, for a
# verdict case: 0 when the window is clean, 1 when an attributed block was
# found, 2 when the check could not run (no mark or unreadable kernel log).
eas_kernel_log_check() {
    eas_klog="$1/kernel-during-test.log"
    EAS_KLOG_FIRST=""
    log_info "Kernel log scan: source=dmesg window=since mark ${EAS_LOG_MARK:-none} counted_rule=EAS_FAULT_REGEX '$EAS_FAULT_REGEX' benign_rule=EAS_FAULT_EXCLUDE '$EAS_FAULT_EXCLUDE' (might-sleep reports raised in core.c for a caller elsewhere)"
    if [ -z "$EAS_LOG_MARK" ]; then
        log_warn "Kernel log not readable, the kernel fault check was not run"
        return 2
    fi
    if ! kernel_log_since "$EAS_LOG_MARK" "$eas_klog" 2>/dev/null; then
        log_warn "Kernel log not readable, the kernel fault check was not run"
        return 2
    fi
    eas_kstatus="$KERNEL_LOG_SINCE_STATUS"
    kernel_log_split_faults "$eas_klog" "$EAS_FAULT_REGEX" "$1/kernel-faults.log" "$1/kernel-faults-other.log" "$EAS_FAULT_EXCLUDE" "" "$1/kernel-faults-starts.log"
    eas_krc=$?
    if [ "$eas_krc" -eq 2 ]; then
        log_warn "Kernel log window $eas_klog could not be split into fault blocks, the kernel fault check was not run"
        return 2
    fi
    log_info "Kernel log window: $(wc -l <"$eas_klog" | tr -d ' ') lines read, status=$eas_kstatus, saved in $eas_klog"
    if [ "$eas_kstatus" = lost ]; then
        log_warn "The kernel log mark left the ring buffer, the window is the whole retained kernel log"
    fi
    # Benign: the window lines of the headers EAS_FAULT_EXCLUDE dropped, as
    # kernel_log_filter_faults recorded them ("benign <line>").
    awk -v starts="$1/kernel-faults-starts.log" '
        BEGIN {
            while ((getline s < starts) > 0) {
                if (s ~ /^benign [0-9]+$/) { split(s, f, " "); drop[f[2] + 0] = 1 }
            }
            close(starts)
        }
        NR in drop' "$eas_klog" >"$1/kernel-faults-benign.log" 2>/dev/null
    kernel_log_fault_annotate EAS-KERNEL-SCAN "$1/kernel-faults-benign.log" benign EAS_FAULT_EXCLUDE "$EAS_FAULT_EXCLUDE"
    eas_kbenign="$KLFA_COUNT"
    awk '$1 == "attributed" { print $2 }' "$1/kernel-faults-starts.log" >"$1/kernel-faults-starts-counted.log" 2>/dev/null
    awk '$1 == "other" { print $2 }' "$1/kernel-faults-starts.log" >"$1/kernel-faults-starts-other.log" 2>/dev/null
    kernel_log_fault_annotate EAS-KERNEL-SCAN "$1/kernel-faults.log" counted EAS_FAULT_REGEX "$EAS_FAULT_REGEX" "$1/kernel-faults-starts-counted.log"
    eas_kcounted="$KLFA_COUNT"
    eas_kcounted_h="$KLFA_HEADERS"
    EAS_KLOG_FIRST="$KLFA_FIRST"
    kernel_log_fault_annotate EAS-KERNEL-SCAN "$1/kernel-faults-other.log" other "not attributed to the checked code, not judged" "" "$1/kernel-faults-starts-other.log"
    eas_kother="$KLFA_COUNT"
    eas_kother_h="$KLFA_HEADERS"
    rm -f "$1/kernel-faults-starts-counted.log" "$1/kernel-faults-starts-other.log"
    log_info "Kernel log scan summary: collected=$((eas_kcounted + eas_kother)) fault blocks and $eas_kbenign dropped fault header lines, benign=$eas_kbenign (dropped fault header lines) counted=$eas_kcounted (fault blocks, $eas_kcounted_h header lines) other=$eas_kother (fault blocks, $eas_kother_h header lines)"
    if [ "$eas_krc" -eq 0 ]; then
        log_file_with_label_escaped EAS-KERNEL-FAULT "$1/kernel-faults.log" 80
        return 1
    fi
    if [ -s "$1/kernel-faults-other.log" ]; then
        log_warn "Kernel fault block(s) outside the checked code during the test, not judged: $(head -n 1 "$1/kernel-faults-other.log" | cut -c1-200 | sed 's/<LAVA_/< LAVA_/g') (see $1/kernel-faults-other.log)"
    fi
    return 0
}

# eas_join <file>
# Print the lines of <file> joined with ", ", or nothing when it is absent.
eas_join() {
    [ -r "$1" ] || return 0
    awk 'NF { printf "%s%s", (n++ ? ", " : ""), $0 } END { if (n) { printf "\n" } }' "$1"
}

# eas_em_present
# Return 0 when an energy model is registered; prints the evidence used.
eas_em_present() {
    if [ -d "$EAS_EM_DEBUGFS" ]; then
        eas_emn=0
        for eas_emf in "$EAS_EM_DEBUGFS"/*; do
            [ -e "$eas_emf" ] && eas_emn=$((eas_emn + 1))
        done
        if [ "$eas_emn" -gt 0 ]; then
            log_info "Energy model: $EAS_EM_DEBUGFS has $eas_emn entries"
            return 0
        fi
    fi
    eas_emlog="${EAS_OUT_DIR:-$PWD}/kernel-boot.log"
    if kernel_log_since 0 "$eas_emlog" 2>/dev/null &&
       grep -q 'EM: created perf domain' "$eas_emlog"; then
        log_info "Energy model: 'EM: created perf domain' found in the kernel log ($eas_emlog)"
        return 0
    fi
    return 1
}

# eas_sched_debug_rt <sched-debug-file>
# Print "cpuN:rt=<n>,dl=<n>" for every CPU whose rt_rq or dl_rq in the
# scheduler debug file has a runnable task, nothing when none has.
eas_sched_debug_rt() {
    awk '
        /^(rt|dl)_rq\[[0-9]+\]:/ {
            cls = substr($0, 1, 2)
            cpu = $0
            sub(/^[a-z]+_rq\[/, "", cpu)
            sub(/\].*/, "", cpu)
            next
        }
        /^[^ ]/ { cls = "" }
        cls != "" && /^[[:space:]]*\.(rt|dl)_nr_running[[:space:]]*:/ {
            v = $NF + 0
            if (v > 0) {
                r[cpu] = r[cpu] (r[cpu] == "" ? "" : ",") cls "=" v
                if (cpu + 0 > top) { top = cpu + 0 }
            }
        }
        END {
            for (c = 0; c <= top; c++) {
                if ((c "") in r) { printf "%scpu%s:%s", (n++ ? " " : ""), c, r[c ""] }
            }
            if (n) { printf "\n" }
        }' "$1" 2>/dev/null
}

# eas_em_domains <outdir>
# Find the perf domain(s) find_energy_efficient_cpu() makes cheapest for a
# light task and set EAS_EXPECT_CPUS (their online CPUs, comma separated),
# EAS_EXPECT_NOTE and EAS_LEAK_NOTE. em_cpu_energy() estimates a domain's
# energy as the cost of one performance state times the domain's busy time,
# the sum of max(util_avg, util_est) of its CPUs (eenv_pd_busy_time()), and
# find_energy_efficient_cpu() moves the task to the domain where it adds the
# least energy: cost(with) * (busy + task) - cost(base) * busy. The state is
# the one em_pd_get_efficient_state() picks for the domain's max_util
# (eenv_pd_max_util() in fair.c): the boosted cpu_util() of its busiest CPU,
# max(util_avg, runnable_avg, util_est), with the task added to the CPU with
# the most spare capacity for the "with" estimate, and the 25% DVFS headroom
# of sugov_effective_cpu_perf(), at most the capacity the cpufreq limits
# allow. Those values come from the root cfs_rq of every CPU in the
# scheduler debug file (EAS_SCHED_DEBUG, sched_debug_root_cfs_rq), and the
# costs from every CPU perf domain under EAS_EM_DEBUGFS (a directory with a
# cpus file), skipping inefficient states when the domain flags have
# EM_PERF_DOMAIN_SKIP_INEFFICIENCIES (0x2). The task's own utilization is
# not known exactly, so every task utilization from 1 to EAS_TASK_UTIL is
# evaluated, and every domain whose added energy is within EAS_EM_TIE of the
# lowest at one of them is expected, with the range that made it expected
# logged. This is an estimate from one snapshot, not the kernel's
# computation: it leaves out the rt, dl and irq terms of effective_cpu_util()
# and the hardware pressure on the capacity, compares the domains without
# the prev_cpu handling, and utilization moves between the snapshot and the
# run. Runnable RT and deadline tasks are logged and named in the note, and
# every FAIL keeps the tables it was judged on.
# A CPU whose h_nr_runnable exceeds h_nr_queued has inflated runnable
# accounting (the h_nr_runnable leak, fixed by 029fd68a2633): its
# runnable_avg is not counted for the expectation, which stays the one of a
# correct kernel, and EAS_LEAK_NOTE names the CPUs and, when the inflated
# value changes the cheapest domain, the CPUs this kernel prefers, so a miss
# is attributed instead of hidden. Without a readable scheduler debug file
# the utilization is taken as idle (0). The tables are kept in
# <outdir>/energy-model.txt and <outdir>/sched-cfs.txt and printed.
# Returns 0 when the expected CPUs are known, 1 when a CPU perf domain cost
# is unreadable, and 2 when the expected CPUs include a maximum-capacity
# CPU, so placement by capacity cannot be observed.
eas_em_domains() {
    EAS_EXPECT_CPUS=""
    EAS_EXPECT_NOTE=""
    EAS_LEAK_NOTE=""
    eas_eunread=""
    eas_et="$1/energy-model.txt"
    eas_ecfs="$1/sched-cfs.txt"
    : >"$eas_et" 2>/dev/null || {
        EAS_EXPECT_NOTE="cannot write $eas_et"
        return 1
    }
    eas_esd="${EAS_SCHED_DEBUG:-${EAS_EM_DEBUGFS%/*}/sched/debug}"
    if sched_debug_root_cfs_rq "$eas_esd" >"$eas_ecfs" 2>/dev/null; then
        eas_eutil_src="root cfs_rq utilization from $eas_esd"
        log_file_with_label EAS-SCHED-CFS "$eas_ecfs" 64
    else
        : >"$eas_ecfs"
        eas_eutil_src="$eas_esd not readable, CPUs taken as idle"
        log_warn "Scheduler debug file $eas_esd not readable, the expected domain assumes idle CPUs and the runnable accounting is not checked"
    fi
    eas_eleak=$(awk '
        {
            for (i = 1; i <= NF; i++) {
                split($i, kv, "=")
                f[kv[1]] = kv[2]
            }
            if (f["h_nr_runnable"] ~ /^[0-9]+$/ && f["h_nr_queued"] ~ /^[0-9]+$/ &&
                f["h_nr_runnable"] + 0 > f["h_nr_queued"] + 0) {
                printf "%scpu%s(h_nr_runnable %s h_nr_queued %s runnable_avg %s util_avg %s)", \
                    (n++ ? " " : ""), f["cpu"], f["h_nr_runnable"], f["h_nr_queued"], f["runnable_avg"], f["util_avg"]
            }
        }' "$eas_ecfs")
    for eas_ed in "$EAS_EM_DEBUGFS"/*; do
        [ -r "$eas_ed/cpus" ] || continue
        eas_ecpus=$(sysfs_attr_read "$eas_ed/cpus")
        eas_eflags=$(sysfs_attr_read "$eas_ed/flags")
        case "$eas_eflags" in
            0x[0-9a-fA-F]*|[0-9]*) ;;
            *) eas_eflags=0 ;;
        esac
        eas_eskip=$(( (eas_eflags & 2) != 0 ))
        eas_eonline=""
        eas_ecap=""
        for eas_ec in $(expand_cpu_list "$eas_ecpus"); do
            case ",$EAS_CAPS," in
                *",$eas_ec:"*)
                    eas_ecc=$(printf '%s' ",$EAS_CAPS," | sed "s/.*,$eas_ec:\([0-9]*\),.*/\1/")
                    eas_eonline="${eas_eonline:+$eas_eonline,}$eas_ec"
                    eas_ecap="$eas_ecc"
                    ;;
            esac
        done
        [ -n "$eas_eonline" ] || continue
        # cpufreq limits of the domain (its first online CPU).
        eas_efc="$EAS_CPU_ROOT/cpu${eas_eonline%%,*}/cpufreq"
        eas_emaxf=$(sysfs_attr_read "$eas_efc/cpuinfo_max_freq")
        eas_ecapf=$(sysfs_attr_read "$eas_efc/scaling_max_freq")
        # Prints: util with and without inflated runnable, the capacity the
        # cpufreq limit allows, the busy time, and the spare CPU's util with
        # and without inflated runnable and without runnable_avg (the
        # boost-0 cpu_util() util_fits_cpu() is judged on).
        eas_eutil=$(awk -v cpus=",$eas_eonline," -v cap="$eas_ecap" -v maxf="$eas_emaxf" -v capf="$eas_ecapf" '
            function num(v) { return (v ~ /^[0-9]+$/) ? v + 0 : 0 }
            {
                for (i = 1; i <= NF; i++) {
                    split($i, kv, "=")
                    f[kv[1]] = kv[2]
                }
                if (index(cpus, "," f["cpu"] ",") == 0) { next }
                u = num(f["util_avg"])
                e = num(f["util_est"])
                if (e > u) { u = e }
                k = u
                if (num(f["runnable_avg"]) > k) { k = num(f["runnable_avg"]) }
                leak = (f["h_nr_runnable"] ~ /^[0-9]+$/ && f["h_nr_queued"] ~ /^[0-9]+$/ &&
                        f["h_nr_runnable"] + 0 > f["h_nr_queued"] + 0)
                h = leak ? u : k
                if (k > ku) { ku = k }
                if (h > hu) { hu = h }
                busy += u
                # the CPU with the most spare capacity takes the task
                if (seen == 0 || u < su) { su = u; sk = k; sh = h; seen = 1 }
            }
            END {
                allowed = cap
                if (maxf ~ /^[0-9]+$/ && capf ~ /^[0-9]+$/ && maxf > 0 && capf < maxf) {
                    allowed = int(cap * capf / maxf)
                }
                printf "%d %d %d %d %d %d %d\n", ku, hu, allowed, busy, sk, sh, su
            }' "$eas_ecfs")
        read -r eas_eku eas_ehu eas_eallowed eas_ebusy eas_esk eas_esh eas_esu <<EAS_UTIL
$eas_eutil
EAS_UTIL
        # Prints: low-state kHz and cost, skipped inefficient states, the
        # kHz and cost of the state for the kernel's max_util and for the
        # correct-kernel max_util with the task at EAS_TASK_UTIL, top-state
        # cost, number of states, the correct-kernel max_util, kHz and cost
        # without the task, and the usable states as performance:cost.
        eas_estate=$(
            for eas_eps in "$eas_ed"/ps:*; do
                [ -d "$eas_eps" ] || continue
                eas_epp=$(sysfs_attr_read "$eas_eps/performance")
                eas_epf=$(sysfs_attr_read "$eas_eps/frequency")
                eas_epc=$(sysfs_attr_read "$eas_eps/cost")
                eas_epi=$(sysfs_attr_read "$eas_eps/inefficient")
                printf '%s %s %s %s\n' "${eas_epp:--}" "${eas_epf:--}" "${eas_epc:--}" "${eas_epi:-0}"
            done | sort -n | awk -v skip="$eas_eskip" -v task="$EAS_TASK_UTIL" \
                -v ku="$eas_eku" -v hu="$eas_ehu" -v allowed="$eas_eallowed" \
                -v sk="$eas_esk" -v sh="$eas_esh" '
                function need(u, t,   v) {
                    v = u + t
                    v = v + int(v / 4)
                    return (v < allowed) ? v : allowed
                }
                function with(u, s) { return (s + task > u) ? s + task : u }
                BEGIN { kn = need(with(ku, sk), 0); hn = need(with(hu, sh), 0); hbn = need(hu, 0) }
                $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {
                    n++
                    ineff = ($4 ~ /^[0-9]+$/) ? $4 % 2 : 0
                    usable = !(skip && ineff)
                    if (!usable && !low) { skipped++ }
                    if (usable && !low) { low = 1; lf = $2; lc = $3 }
                    if (usable && !kf && $1 + 0 >= kn) { kf = $2; kc = $3 }
                    if (usable && !hf && $1 + 0 >= hn) { hf = $2; hc = $3 }
                    if (usable && !hbf && $1 + 0 >= hbn) { hbf = $2; hbc = $3 }
                    if (usable) { st = st "" (st == "" ? "" : ",") $1 ":" $3 }
                    tf = $2
                    tc = $3
                    next
                }
                NF { bad = 1 }
                END {
                    if (bad || !low) { exit 1 }
                    if (!kf) { kf = tf; kc = tc }
                    if (!hf) { hf = tf; hc = tc }
                    if (!hbf) { hbf = tf; hbc = tc }
                    printf "%s %s %d %s %s %s %s %s %d %d %d %d %s %s %s\n", lf, lc, skipped, kf, kc, hf, hc, tc, n, kn, hn, hbn, hbf, hbc, st
                }')
        if [ -z "$eas_estate" ]; then
            printf 'pd=%s cpus=%s online=%s capacity=%s cost=unreadable\n' "${eas_ed##*/}" "$eas_ecpus" "$eas_eonline" "$eas_ecap" >>"$eas_et"
            eas_eunread="$eas_eunread ${eas_ed##*/}"
            continue
        fi
        read -r eas_elf eas_elc eas_eskipped eas_ekf eas_ekc eas_ehf eas_ehc eas_etc eas_en eas_ekn eas_ehn eas_ehbn eas_ehbf eas_ehbc eas_est <<EAS_STATE
$eas_estate
EAS_STATE
        printf 'pd=%s cpus=%s online=%s capacity=%s allowed_capacity=%s cpuinfo_max_khz=%s scaling_max_khz=%s flags=%s max_util=%s state_khz=%s cost=%s healthy_max_util=%s healthy_state_khz=%s healthy_cost=%s low_khz=%s low_cost=%s top_cost=%s skipped_inefficient=%s nr_states=%s healthy_base_max_util=%s healthy_base_state_khz=%s healthy_base_cost=%s util=%s healthy_util=%s busy=%s spare_util=%s healthy_spare_util=%s states=%s fit_spare_util=%s\n' \
            "${eas_ed##*/}" "$eas_ecpus" "$eas_eonline" "$eas_ecap" "$eas_eallowed" "${eas_emaxf:-na}" "${eas_ecapf:-na}" "$eas_eflags" \
            "$eas_ekn" "$eas_ekf" "$eas_ekc" "$eas_ehn" "$eas_ehf" "$eas_ehc" "$eas_elf" "$eas_elc" "$eas_etc" "$eas_eskipped" "$eas_en" \
            "$eas_ehbn" "$eas_ehbf" "$eas_ehbc" "$eas_eku" "$eas_ehu" "$eas_ebusy" "$eas_esk" "$eas_esh" "$eas_est" "$eas_esu" >>"$eas_et"
    done
    log_file_with_label EAS-ENERGY-MODEL "$eas_et" 20
    if [ -n "$eas_eunread" ]; then
        EAS_EXPECT_NOTE="no readable performance state cost for perf domain(s)$eas_eunread under $EAS_EM_DEBUGFS"
        return 1
    fi
    # Sweep the task utilization t from 1 to EAS_TASK_UTIL: at each t every
    # domain's energy delta is cost(with) * (busy + t) - cost(base) * busy,
    # with the state for max(util, spare + t) and for util, (x 1.25, at most
    # the allowed capacity, first usable state that covers it), and the
    # domains within EAS_EM_TIE of the lowest delta are marked. Prints the
    # union for the correct-kernel and for this kernel's utilization, the
    # cost range of every domain over the sweep, the t range that made
    # each expected domain expected, and, for the correct-kernel
    # utilization, the bands of t up to the largest one a domain below the
    # maximum capacity fits (util_fits_cpu(), 80% margin over the boost-0
    # utilization of its CPU with the most spare capacity, without the rt,
    # irq and thermal pressure of capacity_of()) in which only such domains
    # are marked.
    eas_esel=$(awk -v tie="$EAS_EM_TIE" -v task="$EAS_TASK_UTIL" -v top="$EAS_CAP_MAX" '
        function cost_at(i, u,   v, j) {
            v = u
            v = v + int(v / 4)
            if (v > cap[i]) { v = cap[i] }
            for (j = 1; j <= ns[i]; j++) {
                if (sp[i, j] >= v) { return sc[i, j] }
            }
            return sc[i, ns[i]]
        }
        function with_util(key, i, t) {
            return (s[key, i] + t > u[key, i]) ? s[key, i] + t : u[key, i]
        }
        function delta(key, i, t) {
            return cost_at(i, with_util(key, i, t)) * (busy[i] + t) - cost_at(i, u[key, i]) * busy[i]
        }
        function sweep(key,   t, i, m, x, out) {
            for (t = 1; t <= task; t++) {
                m = ""
                for (i = 1; i <= n; i++) {
                    c = cost_at(i, with_util(key, i, t))
                    x[i] = delta(key, i, t)
                    if (m == "" || x[i] < m) { m = x[i] }
                    if (lo[key, i] == "" || c < lo[key, i]) { lo[key, i] = c }
                    if (hi[key, i] == "" || c > hi[key, i]) { hi[key, i] = c }
                }
                for (i = 1; i <= n; i++) {
                    if (x[i] <= m * tie) {
                        if (tlo[key, i] == "") { tlo[key, i] = t }
                        thi[key, i] = t
                    }
                }
            }
            out = ""
            for (i = 1; i <= n; i++) {
                if (tlo[key, i] != "") { out = out "" (out == "" ? "" : ",") online[i] }
            }
            return out
        }
        function costs(key,   i, out) {
            out = ""
            for (i = 1; i <= n; i++) {
                out = out "" (out == "" ? "" : " ") pd[i] "=" lo[key, i] (hi[key, i] != lo[key, i] ? "-" hi[key, i] : "")
            }
            return out
        }
        function ranges(key,   i, out) {
            out = ""
            for (i = 1; i <= n; i++) {
                if (tlo[key, i] == "") { continue }
                out = out "" (out == "" ? "" : " ") pd[i] "=" tlo[key, i] (thi[key, i] != tlo[key, i] ? "-" thi[key, i] : "")
            }
            return out
        }
        function bands(key,   t, i, m, x, fit, only, lim, l, a, b, r, out) {
            lim = 0
            for (i = 1; i <= n; i++) {
                if (fcap[i] >= top) { continue }
                l = int((fcap[i] * 1024 - 1) / 1280) - fs[i]
                if (l > lim) { lim = l }
            }
            tmax = lim
            for (t = 1; t <= lim; t++) {
                m = ""
                for (i = 1; i <= n; i++) {
                    fit[i] = (fs[i] + t) * 1280 < fcap[i] * 1024
                    if (!fit[i]) { continue }
                    x[i] = delta(key, i, t)
                    if (m == "" || x[i] < m) { m = x[i] }
                }
                if (m == "") { continue }
                only = 1
                for (i = 1; i <= n; i++) {
                    if (fit[i] && x[i] <= m * tie && fcap[i] >= top) { only = 0 }
                }
                for (i = 1; i <= n; i++) {
                    if (only && fit[i] && x[i] <= m * tie) {
                        if (b[i] == t - 1 && b[i] != "") { b[i] = t; continue }
                        if (b[i] != "") { r[i] = r[i] (r[i] == "" ? "" : ",") a[i] (b[i] != a[i] ? "-" b[i] : "") }
                        a[i] = t
                        b[i] = t
                    }
                }
            }
            out = ""
            for (i = 1; i <= n; i++) {
                if (b[i] != "") { r[i] = r[i] (r[i] == "" ? "" : ",") a[i] (b[i] != a[i] ? "-" b[i] : "") }
                if (r[i] != "") { out = out "" (out == "" ? "" : " ") pd[i] "=" r[i] }
            }
            return (out == "") ? "none" : out
        }
        {
            split("", f)
            for (i = 1; i <= NF; i++) {
                split($i, kv, "=")
                f[kv[1]] = kv[2]
            }
            if (f["cost"] !~ /^[0-9]+$/ || f["states"] == "") { next }
            n++
            pd[n] = f["pd"]
            online[n] = f["online"]
            cap[n] = f["allowed_capacity"] + 0
            fcap[n] = f["capacity"] + 0
            fs[n] = f["fit_spare_util"] + 0
            u["k", n] = f["util"] + 0
            u["h", n] = f["healthy_util"] + 0
            s["k", n] = f["spare_util"] + 0
            s["h", n] = f["healthy_spare_util"] + 0
            busy[n] = f["busy"] + 0
            ns[n] = split(f["states"], sl, ",")
            for (j = 1; j <= ns[n]; j++) {
                split(sl[j], pc, ":")
                sp[n, j] = pc[1] + 0
                sc[n, j] = pc[2] + 0
            }
        }
        END {
            if (!n) { exit 1 }
            hset = sweep("h")
            kset = sweep("k")
            hband = bands("h")
            printf "%s|%s|%s|%s|%s|%s|%d\n", hset, kset, costs("h"), costs("k"), ranges("h"), hband, tmax
        }' "$eas_et") || {
        EAS_EXPECT_NOTE="no readable CPU perf domain cost under $EAS_EM_DEBUGFS"
        return 1
    }
    IFS='|' read -r EAS_EXPECT_CPUS eas_ekern eas_ehcost eas_ekcost eas_eranges eas_ebands eas_etmax <<EAS_SEL
$eas_esel
EAS_SEL
    EAS_EXPECT_NOTE="cheapest perf domain for a light task, CPUs $EAS_EXPECT_CPUS (costs $eas_ehcost for a task utilization of 1 to $EAS_TASK_UTIL, expected for task utilization $eas_eranges, $eas_eutil_src)"
    if [ -s "$eas_ecfs" ]; then
        eas_ert=$(eas_sched_debug_rt "$eas_esd")
        if [ -n "$eas_ert" ]; then
            log_warn "Runnable RT or deadline tasks at the snapshot, not in the energy estimate model: $eas_ert"
            EAS_EXPECT_NOTE="$EAS_EXPECT_NOTE, runnable RT/deadline tasks $eas_ert not modelled"
        else
            log_info "No runnable RT or deadline task at the snapshot"
        fi
    fi
    if [ -n "$eas_eleak" ]; then
        EAS_LEAK_NOTE="inflated runnable accounting (h_nr_runnable leak, fixed by 029fd68a2633) on $eas_eleak"
        if [ "$eas_ekern" != "$EAS_EXPECT_CPUS" ]; then
            EAS_LEAK_NOTE="$EAS_LEAK_NOTE, which makes CPUs $eas_ekern the cheapest on this kernel (costs $eas_ekcost), so a miss on the expected CPUs is attributed to it"
        fi
        log_warn "$EAS_LEAK_NOTE"
        EAS_EXPECT_NOTE="$EAS_EXPECT_NOTE, $EAS_LEAK_NOTE"
    fi
    log_info "Expected domain: $EAS_EXPECT_NOTE"
    for eas_ec in $(printf '%s' "$EAS_EXPECT_CPUS" | tr ',' ' '); do
        case ",$EAS_CAPS," in
            *",$eas_ec:$EAS_CAP_MAX,"*)
                EAS_EXPECT_NOTE="$EAS_EXPECT_NOTE, includes cpu$eas_ec of the maximum capacity $EAS_CAP_MAX"
                if [ "${eas_etmax:-0}" -lt 1 ]; then
                    EAS_EXPECT_NOTE="$EAS_EXPECT_NOTE, and no perf domain below the maximum capacity can take a task"
                elif [ "$eas_ebands" = none ]; then
                    EAS_EXPECT_NOTE="$EAS_EXPECT_NOTE, and no task utilization from 1 to $eas_etmax (the most a domain below the maximum capacity fits) makes only domains below it the cheapest"
                else
                    EAS_EXPECT_NOTE="$EAS_EXPECT_NOTE, and only domains below the maximum capacity are the cheapest for task utilization $eas_ebands, but the light task is only known to add 1 to $EAS_TASK_UTIL and a duty-cycled task is not held in such a band (its utilization scales with the capacity and frequency of the CPU it runs on)"
                fi
                return 2
                ;;
        esac
    done
    return 0
}

# eas_em_domains_observable <outdir>
# eas_em_domains, taken again up to EAS_EM_SAMPLES snapshots in all,
# EAS_EM_RESAMPLE_S seconds apart, while it returns 2 (the expected CPUs
# include a maximum-capacity CPU), so the expectation does not rest on
# utilization the suite's own startup left on a CPU. A first snapshot whose
# expected CPUs are all below the maximum capacity is used as it is. After
# one that was not, the expected CPUs are used only when the next snapshot
# expects the same CPUs, so a load that pauses for one snapshot does not
# set the expectation. The earlier tables are kept as energy-model.<n>.txt
# and sched-cfs.<n>.txt, and every snapshot is printed. EAS_EXPECT_NOTE
# names the snapshot used, or why none was. Returns 0 for a usable
# expectation, 1 when a snapshot is unreadable, 2 otherwise.
eas_em_domains_observable() {
    eas_eo_n=1
    eas_eo_prev=""
    eas_eo_seen=""
    while :; do
        eas_em_domains "$1"
        eas_eo_rc=$?
        if [ "$eas_eo_rc" -eq 1 ]; then
            [ "$eas_eo_n" -eq 1 ] || EAS_EXPECT_NOTE="$EAS_EXPECT_NOTE, in energy snapshot $eas_eo_n"
            return 1
        fi
        if [ "$eas_eo_rc" -eq 0 ]; then
            if [ "$eas_eo_n" -eq 1 ]; then
                return 0
            fi
            if [ "$eas_eo_prev" = "$EAS_EXPECT_CPUS" ]; then
                EAS_EXPECT_NOTE="$EAS_EXPECT_NOTE, from energy snapshot $eas_eo_n, confirmed by snapshot $((eas_eo_n - 1)) ${EAS_EM_RESAMPLE_S}s before it (an earlier one included a maximum-capacity CPU)"
                log_info "Expected domain after $eas_eo_n energy snapshots: $EAS_EXPECT_NOTE"
                return 0
            fi
            eas_eo_prev="$EAS_EXPECT_CPUS"
            eas_eo_seen=1
            eas_eo_why="expected CPUs $EAS_EXPECT_CPUS, not yet confirmed by the next snapshot"
        else
            eas_eo_prev=""
            eas_eo_why="expected CPUs $EAS_EXPECT_CPUS include a maximum-capacity CPU"
        fi
        [ "$eas_eo_n" -lt "$EAS_EM_SAMPLES" ] || break
        mv -f "$1/energy-model.txt" "$1/energy-model.$eas_eo_n.txt" 2>/dev/null
        mv -f "$1/sched-cfs.txt" "$1/sched-cfs.$eas_eo_n.txt" 2>/dev/null
        log_info "Energy snapshot $eas_eo_n of up to $EAS_EM_SAMPLES: $eas_eo_why, taken again in ${EAS_EM_RESAMPLE_S}s"
        sleep "$EAS_EM_RESAMPLE_S"
        eas_eo_n=$((eas_eo_n + 1))
    done
    if [ "$eas_eo_rc" -eq 0 ]; then
        EAS_EXPECT_NOTE="$EAS_EXPECT_NOTE, unconfirmed: the last of $eas_eo_n energy snapshots ${EAS_EM_RESAMPLE_S}s apart expects CPUs below the maximum capacity and no later snapshot confirms them"
    elif [ -n "$eas_eo_seen" ]; then
        EAS_EXPECT_NOTE="$EAS_EXPECT_NOTE, in the last of $eas_eo_n energy snapshots ${EAS_EM_RESAMPLE_S}s apart, and no snapshot expecting CPUs below the maximum capacity was confirmed by the next"
    elif [ "$eas_eo_n" -gt 1 ]; then
        EAS_EXPECT_NOTE="$EAS_EXPECT_NOTE, in each of $eas_eo_n energy snapshots ${EAS_EM_RESAMPLE_S}s apart"
    fi
    [ "$eas_eo_n" -eq 1 ] || log_info "Expected domain after $eas_eo_n energy snapshots: $EAS_EXPECT_NOTE"
    return 2
}

# eas_build_caps
# Fill EAS_CAPS ("cpu:capacity,...") for online CPUs, EAS_CAP_MIN, EAS_CAP_MAX
# and EAS_BIG_CPUS. Return 1 when no capacity is readable.
eas_build_caps() {
    EAS_CAPS=""
    EAS_CAP_MIN=""
    EAS_CAP_MAX=""
    EAS_BIG_CPUS=""
    for eas_d in "$EAS_CPU_ROOT"/cpu[0-9]*; do
        [ -d "$eas_d" ] || continue
        eas_n=${eas_d##*/cpu}
        if [ "$(sysfs_attr_read "$eas_d/online")" = 0 ]; then
            continue
        fi
        [ -r "$eas_d/cpu_capacity" ] || continue
        eas_c=$(sysfs_attr_read "$eas_d/cpu_capacity")
        is_unsigned_number "$eas_c" || continue
        EAS_CAPS="${EAS_CAPS:+$EAS_CAPS,}$eas_n:$eas_c"
        if [ -z "$EAS_CAP_MIN" ] || [ "$eas_c" -lt "$EAS_CAP_MIN" ]; then
            EAS_CAP_MIN="$eas_c"
        fi
        if [ -z "$EAS_CAP_MAX" ] || [ "$eas_c" -gt "$EAS_CAP_MAX" ]; then
            EAS_CAP_MAX="$eas_c"
        fi
    done
    [ -n "$EAS_CAPS" ] || return 1
    for eas_d in $(printf '%s' "$EAS_CAPS" | tr ',' ' '); do
        [ "${eas_d#*:}" = "$EAS_CAP_MAX" ] || continue
        EAS_BIG_CPUS="${EAS_BIG_CPUS:+$EAS_BIG_CPUS,}${eas_d%%:*}"
    done
    return 0
}

# eas_cap_below_max
# Print the highest online CPU capacity below EAS_CAP_MAX (eas_build_caps),
# or nothing when every CPU has the maximum capacity.
eas_cap_below_max() {
    printf '%s\n' "$EAS_CAPS" | tr ',' '\n' | awk -F: -v top="$EAS_CAP_MAX" '
        $2 ~ /^[0-9]+$/ && $2 + 0 < top + 0 && $2 + 0 > best + 0 { best = $2 }
        END { if (best != "") { print best } }'
}

# eas_caps_diff <old caps> <new caps>
# Print "cpuN:<old>-><new>" for every CPU present in both "cpu:capacity"
# maps whose capacity differs. A CPU taken offline or brought online by
# someone else is not a capacity change and is not compared. Returns 0 when
# a capacity changed, 1 otherwise.
eas_caps_diff() {
    awk -v a="$1" -v b="$2" 'BEGIN {
        n = split(a, x, ",")
        for (i = 1; i <= n; i++) {
            split(x[i], kv, ":")
            o[kv[1]] = kv[2]
        }
        m = split(b, y, ",")
        out = ""
        for (i = 1; i <= m; i++) {
            split(y[i], kv, ":")
            if ((kv[1] in o) && o[kv[1]] != kv[2]) {
                out = out "" (out == "" ? "" : " ") "cpu" kv[1] ":" o[kv[1]] "->" kv[2]
            }
        }
        if (out == "") { exit 1 }
        print out
    }'
}

# eas_preflight <outdir>
# Check provider presence. Sets EAS_SKIP_REASON and returns 1 when a
# provider is absent; returns 0 when the suite can run. Tunable write errors
# are kept in <outdir>.
eas_preflight() {
    EAS_OUT_DIR="${1:-$PWD}"
    EAS_SKIP_REASON=""
    if [ ! -e "$EAS_SYSCTL" ]; then
        EAS_SKIP_REASON="$EAS_SYSCTL is absent (kernel lacks CONFIG_ENERGY_MODEL/EAS)"
        return 1
    fi
    # sched_energy_aware_handler() returns an empty read (and rejects writes
    # with EOPNOTSUPP) while sched_is_eas_possible() is false, so a value of
    # 0 or 1 means EAS can be enabled.
    if [ -z "$(eas_value)" ]; then
        EAS_SKIP_REASON="$EAS_SYSCTL reads empty: the kernel reports EAS not possible (needs asymmetric capacity, no SMT, frequency invariance and the schedutil governor)"
        return 1
    fi
    eas_debugfs_prepare || log_info "Energy model tables unavailable at $EAS_EM_DEBUGFS"
    if ! eas_em_present; then
        EAS_SKIP_REASON="No energy model: no entries in $EAS_EM_DEBUGFS and no 'EM: created perf domain' in the kernel log"
        return 1
    fi
    if ! eas_build_caps; then
        EAS_SKIP_REASON="No cpu_capacity attribute under $EAS_CPU_ROOT"
        return 1
    fi
    log_info "CPU capacities: $EAS_CAPS (min=$EAS_CAP_MIN max=$EAS_CAP_MAX)"
    if [ "$EAS_CAP_MIN" = "$EAS_CAP_MAX" ]; then
        EAS_SKIP_REASON="CPU capacities are symmetric ($EAS_CAP_MAX), EAS placement is not observable"
        return 1
    fi
    return 0
}

# eas_workload <mode> <outfile> [client options...]
# Run the placement client and print its output to the console. The client
# reports expect_ratio for EAS_EXPECT_CPUS (the minimum-capacity CPUs when it
# is empty). Returns the client status. Status 4 means the allowed CPU set
# (taskset or cpuset) has no maximum-capacity or no expected CPU, so
# placement by capacity cannot be observed; EAS_SKIP_REASON then names the
# set and the caller decides the verdict, keeping any failure it already
# judged.
eas_workload() {
    eas_wmode="$1"
    eas_wout="$2"
    shift 2
    if [ -z "$EAS_SETTLE_STATE" ]; then
        for eas_warg in "$@"; do
            if [ "$eas_warg" = --idle-wait ]; then
                eas_settle "$eas_wout.settle"
                break
            fi
        done
    fi
    log_command python3 "${EAS_CLIENT:-$TOOLS/eas_workload.py}" --mode "$eas_wmode" --caps "$EAS_CAPS" --expect "$EAS_EXPECT_CPUS" "$@"
    python3 "${EAS_CLIENT:-$TOOLS/eas_workload.py}" --mode "$eas_wmode" --caps "$EAS_CAPS" --expect "$EAS_EXPECT_CPUS" "$@" >"$eas_wout" 2>&1
    eas_wrc=$?
    log_info "workload mode=$eas_wmode rc=$eas_wrc output=$eas_wout"
    eas_client_output "EAS-$eas_wmode" "$eas_wout" "$eas_wrc" 60
    if [ "$eas_wrc" -eq 4 ]; then
        EAS_SKIP_REASON="EAS placement by capacity is not observable: $(kv_file_value "$eas_wout" skip "client exit 4 without a skip= reason")"
        log_warn "$EAS_SKIP_REASON"
    fi
    return "$eas_wrc"
}

# eas_client_output <label> <file> <client-rc> <max-lines>
# Print a placement client output on the console (log_file_with_label, up to
# <max-lines> lines). When the client failed (status other than 0, 3 and 4)
# or its output has an error= line or a Python traceback, the last 40 lines
# are printed too, so the cause is on the console even when the output is
# longer than <max-lines>.
eas_client_output() {
    log_file_with_label "$1" "$2" "$4"
    case "$3" in
        0|3|4)
            grep -q -e '^error=' -e '^Traceback' "$2" 2>/dev/null || return 0
            ;;
    esac
    log_file_tail_with_label "$1-tail" "$2" 40
}

# eas_settle <outfile>
# Wait once per suite, up to EAS_SETTLE_WAIT seconds, for a 0.5 s window
# with every CPU at most EAS_BUSY_MAX busy, before the first idle-gated run
# (eas_workload calls it). Sets EAS_SETTLE_STATE to idle, busy or not-run, prints
# the waited time and, when busy, the threads on the busy CPUs. A busy result
# does not end the suite: the following run still waits EAS_IDLE_WAIT
# seconds and eas_busy_note names the missed settle wait.
eas_settle() {
    log_command python3 "${EAS_CLIENT:-$TOOLS/eas_workload.py}" --mode idle --caps "$EAS_CAPS" --expect "$EAS_EXPECT_CPUS" \
        --busy-max "$EAS_BUSY_MAX" --idle-wait "$EAS_SETTLE_WAIT"
    python3 "${EAS_CLIENT:-$TOOLS/eas_workload.py}" --mode idle --caps "$EAS_CAPS" --expect "$EAS_EXPECT_CPUS" \
        --busy-max "$EAS_BUSY_MAX" --idle-wait "$EAS_SETTLE_WAIT" >"$1" 2>&1
    eas_st_rc=$?
    eas_client_output "EAS-settle" "$1" "$eas_st_rc" 20
    if [ "$eas_st_rc" -eq 0 ] && [ "$(kv_file_value "$1" precheck)" = idle ]; then
        EAS_SETTLE_STATE=idle
        log_info "System settled after $(kv_file_value "$1" precheck_wait_s "?")s (limit ${EAS_SETTLE_WAIT}s, busiest $(kv_file_value "$1" precheck_worst "?"))"
    elif [ "$eas_st_rc" -eq 3 ]; then
        EAS_SETTLE_STATE=busy
        log_warn "System did not settle in ${EAS_SETTLE_WAIT}s: busiest $(kv_file_value "$1" precheck_worst "?") > $EAS_BUSY_MAX, foreign threads: $(kv_file_value "$1" precheck_tasks none)"
    else
        # Usage errors and an allowed CPU set without placement (rc 4) are
        # reported by the run that follows, with the same arguments.
        EAS_SETTLE_STATE=not-run
        log_info "Settle wait not completed (client rc=$eas_st_rc), the next run reports the cause"
    fi
    return 0
}

# eas_workload_idle <mode> <outfile> [client options...]
# eas_workload for a placement check that needs a root domain that is not
# overutilized: the client waits up to EAS_IDLE_WAIT seconds for every CPU
# to be at most EAS_BUSY_MAX busy (rc 3, precheck=busy and the top threads
# on the busy CPUs, foreign ones first, in precheck_tasks when that never
# happens), records busy intervals while it
# runs (busy_intervals, busy_tasks) and gives the clean_* values of the
# samples outside them. Mode idle runs only that wait, for a caller that
# then starts its own clients.
eas_workload_idle() {
    eas_wi_mode="$1"
    eas_wi_out="$2"
    shift 2
    eas_workload "$eas_wi_mode" "$eas_wi_out" --busy-max "$EAS_BUSY_MAX" --idle-wait "$EAS_IDLE_WAIT" --min-clean "$EAS_MIN_CLEAN" "$@"
    eas_wi_rc=$?
    if [ "$eas_wi_rc" -eq 3 ]; then
        log_warn "workload mode=$eas_wi_mode not started: no idle window in ${EAS_IDLE_WAIT}s, busiest $(kv_file_value "$eas_wi_out" precheck_worst) > $EAS_BUSY_MAX, foreign threads: $(kv_file_value "$eas_wi_out" precheck_tasks none) ($(kv_file_value "$eas_wi_out" precheck_scans "scans=0"))"
    fi
    return "$eas_wi_rc"
}

# eas_busy_note <file>
# Print why a workload output does not prove an idle system, or nothing.
eas_busy_note() {
    if [ "$(kv_file_value "$1" precheck)" = busy ]; then
        eas_bn_settle=""
        [ "$EAS_SETTLE_STATE" != busy ] || eas_bn_settle=", system did not settle in ${EAS_SETTLE_WAIT}s"
        printf 'no idle window before start%s, busiest %s > %s (foreign threads: %s)\n' "$eas_bn_settle" "$(kv_file_value "$1" precheck_worst)" "$(kv_file_value "$1" busy_max)" "$(kv_file_value "$1" precheck_tasks none)"
        return 0
    fi
    eas_bn=$(kv_file_value "$1" busy_intervals)
    if is_unsigned_number "$eas_bn" && [ "$eas_bn" -gt 0 ]; then
        printf '%s of %s intervals above %s: %s (foreign threads: %s)\n' "$eas_bn" "$(kv_file_value "$1" busy_checked "?")" "$(kv_file_value "$1" busy_max)" "$(kv_file_value "$1" busy_detail)" "$(kv_file_value "$1" busy_tasks none)"
    fi
    return 0
}

# eas_foreign_note <file> <heavy-workers> [misses]
# For a heavy run (foreign_* keys of the client), print the foreign load on
# the maximum-capacity CPUs when it left fewer than <heavy-workers> of them
# free (foreign share at most foreign_max). With F of them free, at most
# <heavy-workers> - F heavy tasks lack one, so the load explains at most
# that many misses. Returns 0 when it explains [misses] (default 1), 2 when
# it does not explain them all (the note says so), and 1 without output
# when enough CPUs were free or the keys are absent (no evidence).
eas_foreign_note() {
    eas_fn_free=$(kv_file_value "$1" foreign_free)
    is_unsigned_number "$eas_fn_free" || return 1
    [ "$eas_fn_free" -lt "$2" ] || return 1
    eas_fn_short=$(($2 - eas_fn_free))
    printf 'foreign threads ran on the maximum-capacity CPUs %s for more than %s (%s) of the %ss after the ramp (share per CPU %s), %s of them free for %s heavy task(s): %s' "$(kv_file_value "$1" foreign_cpus)" "$(kv_file_value "$1" foreign_max)" "$(kv_file_value "$1" foreign_max_source "?")" "$(kv_file_value "$1" foreign_window_s)" "$(kv_file_value "$1" foreign_share)" "$eas_fn_free" "$2" "$(kv_file_value "$1" foreign_tasks none)"
    if [ "${3:-1}" -gt "$eas_fn_short" ]; then
        printf ', which leaves only %s heavy task(s) without a free CPU, not %s\n' "$eas_fn_short" "$3"
        return 2
    fi
    printf '\n'
    return 0
}

# eas_foreign_free_unused <file> <heavy-workers> <min-share>
# For a heavy run (foreign_* and worker<N>_per_cpu keys of the client),
# print the free maximum-capacity CPUs (foreign share at most foreign_max)
# on which no heavy worker had at least <min-share> of its samples, and
# return 0. Such a CPU was left unused while foreign load took the others,
# so that load does not explain a miss. Returns 1 without output when every
# free CPU hosted a worker. A worker without per_cpu counts hosts none, and
# keys awk cannot read count as unused CPUs, so the miss stays judged.
eas_foreign_free_unused() {
    eas_ffu=$(awk -F= -v n="$2" -v g="$3" '
        $1 == "foreign_max" { m = $2 + 0 }
        $1 == "foreign_share" { fs = $2 }
        $1 ~ /^worker[0-9]+_per_cpu$/ {
            w = $1; sub(/^worker/, "", w); sub(/_per_cpu$/, "", w)
            k = split($2, c, ",")
            for (j = 1; j <= k; j++) {
                if (split(c[j], d, ":") == 2) { cnt[w, d[1]] = d[2] + 0; tot[w] += d[2] }
            }
        }
        END {
            k = split(fs, a, ","); out = ""
            for (i = 1; i <= k; i++) {
                if (split(a[i], b, ":") != 2 || b[2] + 0 > m) continue
                used = 0
                for (w = 0; w < n; w++) {
                    if (tot[w] > 0 && cnt[w, b[1]] / tot[w] >= g + 0) used = 1
                }
                if (!used) { out = out sep b[1]; sep = "," }
            }
            if (out == "") out = "none"
            print out
        }' "$1" 2>/dev/null)
    [ "$eas_ffu" = none ] && return 1
    printf '%s\n' "${eas_ffu:-unknown}"
    return 0
}

# eas_foreign_summary <file>
# Print the foreign-load keys of a heavy run on one line: the foreign share
# per maximum-capacity CPU, the free ones, the threshold and its source,
# and the cost of the thread scans.
eas_foreign_summary() {
    if [ -z "$(kv_file_value "$1" foreign_share)" ]; then
        printf 'foreign load not measured (%s) %s\n' "$(kv_file_value "$1" foreign_monitor "no foreign keys")" "$(kv_file_value "$1" foreign_scans "scans=0")"
        return 0
    fi
    printf 'foreign_share=%s free=%s foreign_max=%s(%s) %s\n' "$(kv_file_value "$1" foreign_share)" "$(kv_file_value "$1" foreign_free)" "$(kv_file_value "$1" foreign_max)" "$(kv_file_value "$1" foreign_max_source "?")" "$(kv_file_value "$1" foreign_scans "scans=0")"
    return 0
}

# eas_judge <file> <key> <goal>
# Compare a ratio from a placement workload output with a goal. Sets
# EAS_JUDGE_VALUE (the value judged) and EAS_JUDGE_NOTE (value, goal and busy
# evidence). An overutilized root domain skips find_energy_efficient_cpu()
# only while it is overutilized, so after busy intervals only the samples
# outside them (clean_<key>, clean_samples) are judged.
# Returns 0 when the value is >= goal; 1 when it is below; 3 when it was not
# measured because no idle window appeared, or when fewer than EAS_MIN_CLEAN
# samples fell outside the busy intervals; 2 when the output has an error, no
# value, or busy intervals without the clean_* keys.
eas_judge() {
    EAS_JUDGE_VALUE=$(kv_file_value "$1" "$2")
    EAS_JUDGE_NOTE="$2=${EAS_JUDGE_VALUE:-none} goal=$3"
    if [ "$(kv_file_value "$1" precheck)" = busy ]; then
        EAS_JUDGE_NOTE="$EAS_JUDGE_NOTE, $(eas_busy_note "$1")"
        return 3
    fi
    eas_jerr=$(kv_file_value "$1" error)
    if [ -n "$eas_jerr" ]; then
        EAS_JUDGE_NOTE="$EAS_JUDGE_NOTE, error: $eas_jerr"
        return 2
    fi
    is_unsigned_decimal "$EAS_JUDGE_VALUE" || return 2
    eas_jbusy=$(kv_file_value "$1" busy_intervals)
    if ! is_unsigned_number "$eas_jbusy"; then
        EAS_JUDGE_NOTE="$EAS_JUDGE_NOTE, busy monitor unavailable"
    elif [ "$eas_jbusy" -gt 0 ]; then
        EAS_JUDGE_NOTE="$EAS_JUDGE_NOTE, $(eas_busy_note "$1")"
        eas_jcv=$(kv_file_value "$1" "clean_$2")
        eas_jcn=$(kv_file_value "$1" clean_samples)
        if ! is_unsigned_number "$eas_jcn"; then
            EAS_JUDGE_NOTE="$EAS_JUDGE_NOTE, no clean_samples key, the busy intervals cannot be separated"
            return 2
        fi
        if [ "$eas_jcn" -lt "$EAS_MIN_CLEAN" ] || ! is_unsigned_decimal "$eas_jcv"; then
            EAS_JUDGE_NOTE="$EAS_JUDGE_NOTE, only $eas_jcn samples outside the busy intervals, $EAS_MIN_CLEAN needed"
            return 3
        fi
        EAS_JUDGE_VALUE="$eas_jcv"
        EAS_JUDGE_NOTE="$EAS_JUDGE_NOTE, judged clean_$2=$eas_jcv over $eas_jcn samples outside the busy intervals"
    fi
    decimal_at_least "$EAS_JUDGE_VALUE" "$3" && return 0
    return 1
}

# eas_judge_append <label> <file> <key> <goal>
# Run eas_judge and append "<label>(<note>)" to EAS_FAILED on a miss or an
# error, or to EAS_NOT_JUDGED when the result is not a verdict. Callers reset
# both variables before a group of checks. Returns eas_judge's status.
eas_judge_append() {
    eas_judge "$2" "$3" "$4"
    eas_ja_rc=$?
    case "$eas_ja_rc" in
        0) log_info "$1: $EAS_JUDGE_NOTE" ;;
        3) EAS_NOT_JUDGED="$EAS_NOT_JUDGED $1($EAS_JUDGE_NOTE)" ;;
        *) EAS_FAILED="$EAS_FAILED $1($EAS_JUDGE_NOTE)" ;;
    esac
    return "$eas_ja_rc"
}

# eas_check_workers <file> <count> <metric> <min> <label>
# Judge every worker of a multi-worker run against <min>, logging each one.
# After busy intervals each worker is judged on its samples outside them
# (worker<N>_clean_samples, worker<N>_clean_<metric>), as in eas_judge. Sets
# EAS_CW_BAD to the failing workers and any busy evidence. A heavy run whose
# misses are all explained by foreign threads on the maximum-capacity CPUs
# (no more misses than workers left without a free one, eas_foreign_note,
# and a worker on every free one for at least <goal> of its samples,
# eas_foreign_free_unused) is not judged either. Returns 0 when all meet it, 1 when one misses or
# reports no data, also with foreign load that explains fewer misses (the
# note is kept), 3 when the run did not start, the only shortfall is
# workers with fewer than EAS_MIN_CLEAN clean samples, or every miss is
# explained by that foreign load.
eas_check_workers() {
    EAS_CW_BAD=""
    if [ "$(kv_file_value "$1" precheck)" = busy ]; then
        EAS_CW_BAD=$(eas_busy_note "$1")
        return 3
    fi
    eas_cw_clean=0
    eas_cw_bn=$(kv_file_value "$1" busy_intervals)
    if is_unsigned_number "$eas_cw_bn" && [ "$eas_cw_bn" -gt 0 ]; then
        eas_cw_clean=1
    fi
    eas_cw_i=0
    eas_cw_hard=0
    eas_cw_miss=0
    while [ "$eas_cw_i" -lt "$2" ]; do
        eas_cw_p="worker${eas_cw_i}_"
        eas_cw_s=$(kv_file_value "$1" "${eas_cw_p}samples")
        eas_cw_r=$(kv_file_value "$1" "${eas_cw_p}$3")
        eas_cw_cs=$(kv_file_value "$1" "${eas_cw_p}clean_samples")
        eas_cw_cr=$(kv_file_value "$1" "${eas_cw_p}clean_$3")
        log_info "$5 worker$eas_cw_i samples=${eas_cw_s:-?} $3=${eas_cw_r:-?} clean_samples=${eas_cw_cs:-na} clean_$3=${eas_cw_cr:-na}"
        if ! is_unsigned_number "$eas_cw_s" || [ "$eas_cw_s" -eq 0 ] || ! is_unsigned_decimal "$eas_cw_r"; then
            EAS_CW_BAD="$EAS_CW_BAD worker$eas_cw_i(no data)"
            eas_cw_hard=1
        elif [ "$eas_cw_clean" -eq 0 ]; then
            if ! decimal_at_least "$eas_cw_r" "$4"; then
                EAS_CW_BAD="$EAS_CW_BAD worker$eas_cw_i($eas_cw_r<$4)"
                eas_cw_miss=$((eas_cw_miss + 1))
            fi
        elif ! is_unsigned_number "$eas_cw_cs" || ! is_unsigned_decimal "$eas_cw_cr"; then
            EAS_CW_BAD="$EAS_CW_BAD worker$eas_cw_i(busy intervals without clean_* keys)"
            eas_cw_hard=1
        elif [ "$eas_cw_cs" -lt "$EAS_MIN_CLEAN" ]; then
            EAS_CW_BAD="$EAS_CW_BAD worker$eas_cw_i(only $eas_cw_cs samples outside the busy intervals, $EAS_MIN_CLEAN needed)"
        elif ! decimal_at_least "$eas_cw_cr" "$4"; then
            EAS_CW_BAD="$EAS_CW_BAD worker$eas_cw_i(clean $eas_cw_cr<$4 over $eas_cw_cs samples outside the busy intervals)"
            eas_cw_miss=$((eas_cw_miss + 1))
        fi
        eas_cw_i=$((eas_cw_i + 1))
    done
    [ -n "$EAS_CW_BAD" ] || return 0
    if [ "$eas_cw_clean" -eq 1 ]; then
        EAS_CW_BAD="$EAS_CW_BAD, $(eas_busy_note "$1")"
    fi
    [ "$eas_cw_hard" -eq 1 ] && return 1
    if [ "$eas_cw_miss" -gt 0 ]; then
        eas_cw_fn=$(eas_foreign_note "$1" "$2" "$eas_cw_miss")
        eas_cw_frc=$?
        [ "$eas_cw_frc" -eq 1 ] && return 1
        EAS_CW_BAD="$EAS_CW_BAD, $eas_cw_fn"
        [ "$eas_cw_frc" -eq 0 ] || return 1
        if eas_cw_unused=$(eas_foreign_free_unused "$1" "$2" "$4"); then
            EAS_CW_BAD="$EAS_CW_BAD, but no heavy task ran on the free maximum-capacity CPU(s) $eas_cw_unused for $4 of its samples, so that load does not explain the misses"
            return 1
        fi
    fi
    return 3
}

# eas_measure_state <0|1> <outdir> <duration> <ramp>
# Set the tunable, run a light task (idle-checked, see eas_workload_idle, its
# first EAS_LIGHT_SETTLE seconds not counted) and then a heavy task started
# from an idle window, and publish M_LIGHT (little
# ratio), M_LIGHT_EXP (expected domain ratio), M_LIGHT_EXP_JUDGE (the
# expected domain ratio to judge: clean_expect_ratio after busy intervals,
# empty with fewer than EAS_MIN_CLEAN samples outside them), M_HEAVY (big
# ratio after the ramp, empty when no idle window appeared, M_HEAVY_BUSY then
# says why, also when foreign threads took the maximum-capacity CPU during
# the heavy run, eas_foreign_note), M_CROSS (cross-cluster migrations of
# both tasks), M_NOT_RUN
# (the task(s) not run and why) and M_LIGHT_FILE.
# Return 2 on a tunable mismatch, 1 on a bad run, 3 when a task was not run
# because no idle window appeared or its heavy run was not kept, 4 when the allowed CPU set cannot show
# placement (EAS_SKIP_REASON, see eas_workload).
eas_measure_state() {
    eas_ms_state="$1"
    eas_ms_dir="$2"
    M_LIGHT=""
    M_LIGHT_EXP=""
    M_LIGHT_EXP_JUDGE=""
    M_HEAVY=""
    M_HEAVY_BUSY=""
    M_CROSS=""
    M_NOT_RUN=""
    M_LIGHT_FILE="$eas_ms_dir/light-eas$eas_ms_state.txt"
    eas_ms_hfile="$eas_ms_dir/heavy-eas$eas_ms_state.txt"
    eas_set "$eas_ms_state" || return 2
    eas_workload_idle light "$M_LIGHT_FILE" --duration "$3" --ramp "$EAS_LIGHT_SETTLE"
    eas_ms_lrc=$?
    [ "$eas_ms_lrc" -ne 4 ] || return 4
    [ "$eas_ms_lrc" -eq 0 ] || [ "$eas_ms_lrc" -eq 3 ] || return 1
    eas_workload heavy "$eas_ms_hfile" --duration "$3" --ramp "$4" \
        --busy-max "$EAS_BUSY_MAX" --idle-wait "$EAS_IDLE_WAIT"
    eas_ms_hrc=$?
    [ "$eas_ms_hrc" -ne 4 ] || return 4
    if [ "$eas_ms_hrc" -eq 3 ]; then
        M_HEAVY_BUSY=$(eas_busy_note "$eas_ms_hfile")
        log_warn "EAS=$eas_ms_state heavy task not measured: $M_HEAVY_BUSY"
        M_NOT_RUN="heavy task: $M_HEAVY_BUSY"
    else
        [ "$eas_ms_hrc" -eq 0 ] || return 1
        M_HEAVY=$(kv_file_value "$eas_ms_hfile" big_ratio)
        eas_ms_h=$(kv_file_value "$eas_ms_hfile" cross_migrations)
        eas_ms_hs=$(kv_file_value "$eas_ms_hfile" samples)
        if ! is_unsigned_number "$eas_ms_hs" || [ "$eas_ms_hs" -eq 0 ] ||
           ! is_unsigned_number "$eas_ms_h" || ! is_unsigned_decimal "$M_HEAVY"; then
            log_error "EAS=$eas_ms_state invalid heavy measurement: samples='$eas_ms_hs' big_ratio='$M_HEAVY'"
            return 1
        fi
        if M_HEAVY_BUSY=$(eas_foreign_note "$eas_ms_hfile" 1); then
            log_warn "EAS=$eas_ms_state heavy task not measured, big_ratio=$M_HEAVY not kept: $M_HEAVY_BUSY ($(kv_file_value "$eas_ms_hfile" foreign_scans "scans=0"))"
            M_NOT_RUN="heavy task: $M_HEAVY_BUSY"
            M_HEAVY=""
        fi
    fi
    if [ "$eas_ms_lrc" -eq 3 ]; then
        M_NOT_RUN="light task: $(eas_busy_note "$M_LIGHT_FILE")${M_NOT_RUN:+, $M_NOT_RUN}"
        log_info "EAS=$eas_ms_state light task not measured, heavy_big_ratio=${M_HEAVY:-none}"
        return 3
    fi
    M_LIGHT=$(kv_file_value "$M_LIGHT_FILE" little_ratio)
    M_LIGHT_EXP=$(kv_file_value "$M_LIGHT_FILE" expect_ratio)
    eas_ms_l=$(kv_file_value "$M_LIGHT_FILE" cross_migrations)
    eas_ms_ls=$(kv_file_value "$M_LIGHT_FILE" samples)
    if ! is_unsigned_number "$eas_ms_ls" || [ "$eas_ms_ls" -eq 0 ] ||
       ! is_unsigned_number "$eas_ms_l" || ! is_unsigned_decimal "$M_LIGHT" ||
       ! is_unsigned_decimal "$M_LIGHT_EXP"; then
        log_error "EAS=$eas_ms_state invalid light measurement: samples='$eas_ms_ls' little_ratio='$M_LIGHT' expect_ratio='$M_LIGHT_EXP'"
        return 1
    fi
    eas_judge "$M_LIGHT_FILE" expect_ratio 0
    case $? in
        0|1) M_LIGHT_EXP_JUDGE="$EAS_JUDGE_VALUE" ;;
        3) ;;
        *)
            log_error "EAS=$eas_ms_state light measurement cannot be judged: $EAS_JUDGE_NOTE"
            return 1
            ;;
    esac
    if [ -z "$M_HEAVY" ]; then
        log_info "EAS=$eas_ms_state light_expect_ratio=$M_LIGHT_EXP light_little_ratio=$M_LIGHT, heavy task not measured"
        return 3
    fi
    M_CROSS=$((eas_ms_l + eas_ms_h))
    log_info "EAS=$eas_ms_state light_expect_ratio=$M_LIGHT_EXP judged=${M_LIGHT_EXP_JUDGE:-none} light_little_ratio=$M_LIGHT heavy_big_ratio=$M_HEAVY cross_migrations=$M_CROSS heavy $(eas_foreign_summary "$eas_ms_hfile")"
    return 0
}
