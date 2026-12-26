#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# lib_sched.sh - CPU scheduler helpers: CPU capacity classes, scheduler
# fault attribution, sched tracepoint instances, migration and last-level
# cache move parsing, /proc/schedstat load-balance counters, workload
# sample and KPI summaries.
# Generic pieces live in functestlib.sh (cpu_allowed_online_list,
# sysfs_saved_write, decimal_compare, system_resource_field).
# Source after functestlib.sh. The CPU sysfs root is CPUFREQ_SYS_CPU_ROOT
# when set (for host fixtures), as in the functestlib.sh cpufreq helpers.

# sched_capacity_map <cpu>...
# Print "cpu:capacity" pairs joined by commas from each CPU's cpu_capacity
# (arch_scale_cpu_capacity(), the original capacity without thermal or
# cpufreq pressure). Returns 1, printing nothing, when a CPU has no readable
# numeric cpu_capacity.
# shellcheck disable=SC2317
sched_capacity_map() {
    scm_out=""
    for scm_cpu in "$@"; do
        scm_cap=$(read_first_line "${CPUFREQ_SYS_CPU_ROOT:-/sys/devices/system/cpu}/cpu$scm_cpu/cpu_capacity")
        is_unsigned_number "$scm_cap" || return 1
        scm_out="${scm_out:+$scm_out,}$scm_cpu:$scm_cap"
    done
    [ -n "$scm_out" ] || return 1
    printf '%s\n' "$scm_out"
}

# sched_capacity_summary <capacity-map>
# Print "min=<cap> max=<cap> classes=<n> min_cpus=<list> max_cpus=<list>"
# for a sched_capacity_map string, the CPU lists joined by commas. Returns 1
# for an empty map.
# shellcheck disable=SC2317
sched_capacity_summary() {
    printf '%s\n' "$1" | tr ',' '\n' | awk -F: '
        $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {
            cpu[++n] = $1
            cap[n] = $2 + 0
            if (!(cap[n] in seen)) {
                seen[cap[n]] = 1
                classes++
            }
            if (n == 1 || cap[n] < lo) lo = cap[n]
            if (n == 1 || cap[n] > hi) hi = cap[n]
        }
        END {
            if (n == 0) exit 1
            for (i = 1; i <= n; i++) {
                if (cap[i] == lo) {
                    if (mins != "") mins = mins ","
                    mins = mins cpu[i]
                }
                if (cap[i] == hi) {
                    if (maxs != "") maxs = maxs ","
                    maxs = maxs cpu[i]
                }
            }
            printf "min=%d max=%d classes=%d min_cpus=%s max_cpus=%s\n", lo, hi, classes, mins, maxs
        }'
}

# sched_cpu_dt_capacity <cpu>
# Print "node=<path> dmips=<value|present|absent>" for the devicetree node of
# a CPU: the resolved cpu<N>/of_node link under the CPU sysfs root, shown
# below /proc/device-tree when it is in the runtime tree. That is the node
# topology_parse_cpu_capacity() (drivers/base/arch_topology.c) reads
# capacity-dmips-mhz from. "present" means the property exists but its value
# could not be decoded. Prints "node=none dmips=unknown" and returns 1 when
# the CPU has no of_node link (no DT CPU node, or ACPI).
# shellcheck disable=SC2317
sched_cpu_dt_capacity() {
    scdc_link="${CPUFREQ_SYS_CPU_ROOT:-/sys/devices/system/cpu}/cpu$1/of_node"
    if [ ! -d "$scdc_link" ]; then
        printf 'node=none dmips=unknown\n'
        return 1
    fi
    scdc_node=$(readlink -f "$scdc_link" 2>/dev/null) || scdc_node=""
    [ -n "$scdc_node" ] || scdc_node=$scdc_link
    if [ -e "$scdc_node/capacity-dmips-mhz" ]; then
        scdc_val=$(dt_property_number "$scdc_node" capacity-dmips-mhz 2>/dev/null) || scdc_val=""
        is_unsigned_number "$scdc_val" || scdc_val=present
    else
        scdc_val=absent
    fi
    case "$scdc_node" in
        */devicetree/base/*) scdc_node="/proc/device-tree/${scdc_node#*/devicetree/base/}" ;;
    esac
    printf 'node=%s dmips=%s\n' "$scdc_node" "$scdc_val"
}

# sched_cpu_core_type <cpu>
# Print "<implementer>:<part>" (for example 0x41:0xd05) for a CPU: the MIDR
# implementer and part number from cpu_midr_el1, else the "CPU implementer"
# and "CPU part" lines of its /proc/cpuinfo block (SCHED_CPUINFO overrides
# the file). This is the core type independent of the DT capacity. Returns 1
# when neither source names the CPU.
# shellcheck disable=SC2317
sched_cpu_core_type() {
    if scct_midr=$(cpu_midr_el1 "$1" 2>/dev/null); then
        printf '0x%02x:0x%03x\n' $(((scct_midr >> 24) & 0xff)) $(((scct_midr >> 4) & 0xfff))
        return 0
    fi
    awk -F: -v cpu="$1" '
        /^processor/ { gsub(/[ \t]/, "", $2); c = $2; impl = "" }
        /^CPU implementer/ { gsub(/[ \t]/, "", $2); impl = $2 }
        /^CPU part/ && c == cpu && impl != "" { gsub(/[ \t]/, "", $2); printf "%s:%s\n", impl, $2; found = 1; exit }
        END { exit !found }' "${SCHED_CPUINFO:-/proc/cpuinfo}" 2>/dev/null
}

# sched_policy_capacity_table <cpu>...
# Print one line per CPUFreq policy of the given CPUs (cpufreq_policy_of_cpu),
# in the order the CPUs are given, CPUs without a policy sharing a "none"
# line:
#   policy=<name|none> cpus=<a,b,...> capacity=<c[/c2...]>
#   max_khz=<cpuinfo_max_freq|-> dmips=<v[/v2...]> dmips_cpus=<n>/<m>
#   unlinked=<k> parts=<p[/p2...]> dt_node=<node of the first CPU>
# capacity is cpuN/cpu_capacity ("-" when unreadable), dmips the distinct
# sched_cpu_dt_capacity values of the policy's CPUs, dmips_cpus how many of
# its m CPUs have the property, unlinked how many have no cpuN/of_node and
# parts their distinct sched_cpu_core_type values ("-" when unknown).
# Returns 1 when no CPU is given.
# shellcheck disable=SC2317
sched_policy_capacity_table() {
    [ "$#" -gt 0 ] || return 1
    spct_root="${CPUFREQ_SYS_CPU_ROOT:-/sys/devices/system/cpu}"
    for spct_cpu in "$@"; do
        spct_max=-
        if spct_pol=$(cpufreq_policy_of_cpu "$spct_cpu"); then
            spct_max=$(read_first_line "$spct_pol/cpuinfo_max_freq")
            spct_pol=${spct_pol##*/}
        else
            spct_pol=none
        fi
        is_unsigned_number "$spct_max" || spct_max=-
        spct_cap=$(read_first_line "$spct_root/cpu$spct_cpu/cpu_capacity")
        is_unsigned_number "$spct_cap" || spct_cap=-
        spct_dt=$(sched_cpu_dt_capacity "$spct_cpu")
        spct_part=$(sched_cpu_core_type "$spct_cpu") || spct_part=-
        printf '%s %s %s %s %s %s %s\n' "$spct_pol" "$spct_cpu" "$spct_cap" "$spct_max" \
            "$(system_resource_field "$spct_dt" dmips)" "$(system_resource_field "$spct_dt" node)" "$spct_part"
    done | awk '
        function add(list, v,   n, i, a) {
            n = split(list, a, "/")
            for (i = 1; i <= n; i++) if (a[i] == v) return list
            return list == "" ? v : list "/" v
        }
        {
            p = $1
            if (!(p in cpus)) { order[++np] = p; cpus[p] = $2; max[p] = $4; node[p] = $6 }
            else cpus[p] = cpus[p] "," $2
            cap[p] = add(cap[p], $3)
            dm[p] = add(dm[p], $5)
            pt[p] = add(pt[p], $7)
            m[p]++
            if ($5 == "unknown") nolink[p]++
            else if ($5 != "absent") have[p]++
        }
        END {
            for (i = 1; i <= np; i++) {
                p = order[i]
                printf "policy=%s cpus=%s capacity=%s max_khz=%s dmips=%s dmips_cpus=%d/%d unlinked=%d parts=%s dt_node=%s\n",
                    p, cpus[p], cap[p], max[p], dm[p], have[p] + 0, m[p], nolink[p] + 0, pt[p], node[p]
            }
        }'
}

# sched_capacity_symmetry_reason <policy-table>
# For a sched_policy_capacity_table whose CPUs all report one capacity, print
# why the scheduler sees no capacity asymmetry. The CPUs differ in hardware
# when the policies differ in cpuinfo_max_freq or the CPUs in core type
# (MIDR part, sched_cpu_core_type): data independent of the DT capacity.
# Returns:
#   0  symmetric SoC: one max frequency and one core type;
#   1  the table lists more than one capacity (prints nothing);
#   2  the CPUs differ but the linked CPU nodes carry no capacity-dmips-mhz,
#      or only some do (topology_parse_cpu_capacity() then falls back to
#      1024 for every CPU): a DT defect; the reason ends with the missing
#      prerequisite;
#   3  the CPUs differ for another reason: no CPU has a DT node to check, or
#      every node carries capacity-dmips-mhz yet the capacities are equal.
# shellcheck disable=SC2317
sched_capacity_symmetry_reason() {
    printf '%s\n' "$1" | tr ' ' '\n' | awk '
        function val(s) { sub(/^[^=]*=/, "", s); return s }
        /^policy=/ { np++ }
        /^capacity=/ {
            n = split(val($0), a, "/")
            for (i = 1; i <= n; i++) if (!(a[i] in caps)) { caps[a[i]] = 1; ncap++; cap = a[i] }
        }
        /^max_khz=/ { v = val($0); if (v ~ /^[0-9]+$/ && !(v in fr)) { fr[v] = 1; f[++nf] = v + 0 } }
        /^dmips_cpus=/ { split(val($0), d, "/"); have += d[1]; total += d[2] }
        /^unlinked=/ { nolink += val($0) }
        /^parts=/ {
            n = split(val($0), a, "/")
            for (i = 1; i <= n; i++) if (a[i] != "-" && !(a[i] in pts)) { pts[a[i]] = 1; pl[++npt] = a[i] }
        }
        END {
            if (ncap != 1) exit 1
            for (i = 1; i <= nf; i++)
                for (j = i + 1; j <= nf; j++)
                    if (f[j] < f[i]) { t = f[i]; f[i] = f[j]; f[j] = t }
            freqs = ""; sep = ""
            for (i = 1; i <= nf; i++) { freqs = freqs sep f[i]; sep = " vs " }
            parts = ""; sep = ""
            for (i = 1; i <= npt; i++) { parts = parts sep pl[i]; sep = " vs " }
            diff = ""
            if (nf >= 2) diff = "clusters differ in max frequency " freqs " kHz"
            if (npt >= 2) {
                sep = ""
                if (diff != "") sep = " and "
                diff = diff sep "cores differ in MIDR part " parts
            }
            if (diff != "") {
                fix = "; without it arch_topology keeps capacity 1024 on every CPU, so misfit/upmigration stays inactive; add capacity-dmips-mhz to the CPU nodes"
                if (have == 0 && nolink == total) {
                    printf "no CPU devicetree node is linked (cpuN/of_node), so capacity-dmips-mhz cannot be checked; %s%s\n", diff, fix
                    exit 3
                }
                if (have == 0 && nolink > 0)
                    printf "capacity not described in DT (no capacity-dmips-mhz on the %d linked CPU nodes; %d CPUs have no cpuN/of_node); %s%s\n", total - nolink, nolink, diff, fix
                else if (have == 0)
                    printf "capacity not described in DT (no capacity-dmips-mhz); %s%s\n", diff, fix
                else if (have < total)
                    printf "capacity-dmips-mhz on only %d of %d CPU nodes, so arch_topology falls back to capacity 1024 for every CPU; %s; misfit/upmigration stays inactive; add capacity-dmips-mhz to every CPU node\n", have, total, diff
                else {
                    printf "capacity-dmips-mhz on all %d CPU nodes, yet every CPU reports capacity %s although %s (topology_normalize_cpu_scale() scales capacity-dmips-mhz by capacity_freq_ref); misfit/upmigration stays inactive\n", total, cap, diff
                    exit 3
                }
                exit 2
            }
            if (nf == 1)
                printf "symmetric SoC: every CPU has capacity %s and max frequency %s kHz (%d CPUFreq policies)\n", cap, f[1], np
            else
                printf "symmetric SoC: every CPU has capacity %s (no CPUFreq max frequency to compare)\n", cap
        }'
}

# sched_scan_kernel_faults <kernel-log> <output-file> [other-faults-file]
# Save to <output-file> the BUG/WARNING/Oops/panic blocks
# (kernel_log_filter_faults) whose header or stack names a kernel/sched/
# source or a function of the CPU scheduler's placement, load balancing,
# PELT, uclamp or schedutil paths. Symbols are matched as whole stack frames
# ("<symbol>+0x"), so generic sleep frames such as schedule() or __schedule()
# do not attribute another subsystem's fault. RCU stalls, lockups and hung
# tasks are not BUG/WARNING blocks: like every unattributed fault header they
# only go to [other-faults-file]. Returns 0 when <output-file> is not empty,
# 1 when no attributed fault was found.
# shellcheck disable=SC2317
sched_scan_kernel_faults() {
    ssk_re='kernel/sched/[a-z_]+\.[ch]|(^|[^[:alnum:]_])(sched_balance_[a-z_]+|load_balance|active_load_balance_cpu_stop|update_misfit_status|find_energy_efficient_cpu|select_task_rq_(fair|rt)|set_task_cpu|migrate_task_rq_fair|move_queued_task|__migrate_task|migration_cpu_stop|affine_move_task|update_load_avg|__update_load_avg_[a-z_]+|util_est_[a-z_]+|attach_entity_load_avg|detach_entity_load_avg|enqueue_task_fair|dequeue_task_fair|task_tick_fair|nohz_[a-z_]+|update_blocked_averages|sugov_[a-z_]+|cpufreq_driver_fast_switch|uclamp_[a-z_]+|__sched_setscheduler|sched_setattr|__do_sys_sched_setattr|compute_energy|em_cpu_energy|cpu_util|effective_cpu_util|build_perf_domains|partition_sched_domains[a-z_]*)\+'
    kernel_log_filter_faults "$1" "$ssk_re" '(^|[^[:alnum:]_])__might_(sleep|resched)\+' >"$2" 2>/dev/null || true
    if [ -n "${3:-}" ]; then
        grep -E 'BUG:|WARNING:|Oops|Internal error:|Unable to handle kernel|Kernel panic|kernel BUG at|soft lockup|hard LOCKUP|rcu: INFO: .*stall|blocked for more than' "$1" 2>/dev/null >"$3.all" || true
        if [ -s "$2" ]; then
            # an empty pattern file matches every line in some greps
            grep -vxF -f "$2" "$3.all" >"$3" 2>/dev/null || true
        else
            cat "$3.all" >"$3"
        fi
        rm -f "$3.all"
    fi
    [ -s "$2" ]
}

# Reasons recorded by sched_note_unavailable, "; "-separated.
SCHED_UNAVAILABLE=""

# sched_note_unavailable <reason>
# Record that a reading a check needs was not available: log <reason> once
# as a warning and append it to SCHED_UNAVAILABLE, which the runner passes to
# test_result_finish_skip_unless_failed at the end. Call it in the current
# shell, not in a command substitution, so the record survives.
# shellcheck disable=SC2317
sched_note_unavailable() {
    case "$SCHED_UNAVAILABLE" in
        *"$1"*) ;;
        *)
            log_warn "$1"
            SCHED_UNAVAILABLE="${SCHED_UNAVAILABLE:+$SCHED_UNAVAILABLE; }$1"
            ;;
    esac
}

# sched_kernel_fault_check <log-mark> <evidence-dir> <what>
# Scan the kernel log since <log-mark> (kernel_log_mark) with
# sched_scan_kernel_faults. An attributed fault is printed and recorded as a
# FAIL naming <what>; other fault lines are reported with a warning only.
# Returns 0 when the log was clean, 1 after a FAIL, 2 when the kernel log is
# unavailable (warned, nothing recorded).
# shellcheck disable=SC2317
sched_kernel_fault_check() {
    if [ -z "$1" ] || ! kernel_log_since "$1" "$2/kernel-during-test.log" 2>/dev/null; then
        log_warn "Kernel log is unavailable, scheduler faults during the test were not checked"
        return 2
    fi
    skfc_rc=0
    if sched_scan_kernel_faults "$2/kernel-during-test.log" "$2/kernel-faults.log" "$2/kernel-other-faults.log"; then
        log_file_with_label_escaped SCHED-KERNEL-FAULT "$2/kernel-faults.log"
        test_result_record FAIL "the kernel logged a fault in the $3 path during the test: $(head -n 1 "$2/kernel-faults.log")"
        skfc_rc=1
    fi
    if [ -s "$2/kernel-other-faults.log" ]; then
        log_warn "the kernel logged $(wc -l <"$2/kernel-other-faults.log" | tr -d ' ') fault lines not attributed to the $3 path, not counted: $(head -n 1 "$2/kernel-other-faults.log")"
    fi
    return "$skfc_rc"
}

# sched_trace_open <instance-name> <buffer-kb> <comm> <system/event>...
# Create a private tracefs instance (tracefs_instance_create) that records the
# given events, only for tasks named <comm> unless <comm> is empty, with its
# trace_clock set to "mono" (CLOCK_MONOTONIC, as the workload client stamps
# its samples) when the instance offers it and a <buffer-kb> per-CPU buffer.
# tracing_on is left 0 so the workload switches it on for the measured part.
# Prints the instance directory. Returns 1, with the reason on stderr, when
# tracefs, the instance or an event is unavailable; a created instance is
# removed again then.
# shellcheck disable=SC2317
sched_trace_open() {
    sto_name=$1
    sto_kb=$2
    sto_comm=$3
    shift 3
    if ! sto_dir=$(tracefs_instance_create "$sto_name"); then
        printf 'no tracefs instance %s (tracefs unmounted or no instances directory)\n' "$sto_name" >&2
        return 1
    fi
    printf '0\n' >"$sto_dir/tracing_on" 2>/dev/null || true
    if grep -qw mono "$sto_dir/trace_clock" 2>/dev/null; then
        printf 'mono\n' >"$sto_dir/trace_clock" 2>/dev/null || true
    fi
    printf '%s\n' "$sto_kb" >"$sto_dir/buffer_size_kb" 2>/dev/null || true
    for sto_ev in "$@"; do
        [ -n "$sto_comm" ] || break
        if [ ! -w "$sto_dir/events/$sto_ev/filter" ] ||
           ! printf 'comm == "%s"\n' "$sto_comm" >"$sto_dir/events/$sto_ev/filter" 2>/dev/null; then
            printf 'event %s has no writable filter in %s\n' "$sto_ev" "$sto_dir" >&2
            tracefs_instance_remove "$sto_dir" >/dev/null 2>&1 || true
            return 1
        fi
    done
    if sto_bad=$(tracefs_instance_enable_events "$sto_dir" "$@"); then
        :
    else
        printf 'event %s cannot be enabled in %s\n' "$sto_bad" "$sto_dir" >&2
        tracefs_instance_remove "$sto_dir" >/dev/null 2>&1 || true
        return 1
    fi
    printf '%s\n' "$sto_dir"
}

# sched_trace_prepare <instance-name> <comm> <system/event>...
# sched_trace_open with a 4 MiB per-CPU buffer and the events filtered to
# tasks named <comm>.
# shellcheck disable=SC2317
sched_trace_prepare() {
    stp_name=$1
    stp_comm=$2
    shift 2
    sched_trace_open "$stp_name" 4096 "$stp_comm" "$@"
}

# sched_trace_migrations <trace-file>
# Print one "<timestamp-seconds> <pid> <orig_cpu> <dest_cpu>" line per
# sched_migrate_task event in a tracefs trace file whose orig_cpu differs
# from dest_cpu. set_task_cpu() emits the event before it checks whether the
# CPU changes, and counts se.nr_migrations only when it does, so these lines
# are the migrations that nr_migrations counts. Returns 1 for an unreadable
# file.
# shellcheck disable=SC2317
sched_trace_migrations() {
    [ -r "$1" ] || return 1
    awk '
        / sched_migrate_task: / {
            ts = ""; pid = ""; o = ""; d = ""
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^[0-9]+\.[0-9]+:$/ && ts == "") { ts = $i; sub(/:$/, "", ts) }
                else if ($i ~ /^pid=/) pid = substr($i, 5)
                else if ($i ~ /^orig_cpu=/) o = substr($i, 10)
                else if ($i ~ /^dest_cpu=/) d = substr($i, 10)
            }
            if (ts != "" && o != "" && d != "" && o != d) print ts, pid, o, d
        }' "$1"
}

# sched_trace_first_move <migrations-file> <capacity-map> <from-ns> <to-ns> <gt|lt> <capacity>
# Print, in ms after <from-ns>, the time of the first sched_trace_migrations
# line stamped in [<from-ns>, <to-ns>) (CLOCK_MONOTONIC nanoseconds, a "mono"
# trace_clock) whose destination CPU has a capacity greater than (gt) or
# lower than (lt) <capacity>, using a sched_capacity_map string. Prints
# nothing when there is none. Returns 1 for an unreadable file.
# shellcheck disable=SC2317
sched_trace_first_move() {
    [ -r "$1" ] || return 1
    awk -v caps="$2" -v from="$3" -v to="$4" -v op="$5" -v ref="$6" '
        BEGIN {
            n = split(caps, a, ",")
            for (i = 1; i <= n; i++) { split(a[i], kv, ":"); cap[kv[1]] = kv[2] + 0 }
        }
        {
            t = $1 * 1e9
            if (t < from + 0 || t >= to + 0 || !($4 in cap)) next
            if ((op == "gt" && cap[$4] > ref + 0) || (op == "lt" && cap[$4] < ref + 0)) {
                printf "%.1f\n", (t - from) / 1e6
                exit
            }
        }' "$1"
}

# sched_llc_map <cpu>...
# Print "cpu:llc" pairs joined by commas, <llc> being the first CPU of the
# shared_cpu_list of the CPU's highest-level data or unified cache in
# cpu<N>/cache/index* (the cacheinfo the arm64 topology builds the
# scheduler's last-level cache domain, sd_llc, from). CPUs with the same
# <llc> share the last-level cache. Returns 1, printing nothing, when a CPU
# lists no such cache.
# shellcheck disable=SC2317
sched_llc_map() {
    slm_out=""
    for slm_cpu in "$@"; do
        slm_best=""
        slm_level=0
        for slm_idx in "${CPUFREQ_SYS_CPU_ROOT:-/sys/devices/system/cpu}/cpu$slm_cpu"/cache/index[0-9]*; do
            [ -r "$slm_idx/shared_cpu_list" ] || continue
            case "$(read_first_line "$slm_idx/type")" in Data|Unified) ;; *) continue ;; esac
            slm_l=$(read_first_line "$slm_idx/level")
            is_unsigned_number "$slm_l" || continue
            [ "$slm_l" -gt "$slm_level" ] || continue
            slm_level=$slm_l
            slm_best=$(read_first_line "$slm_idx/shared_cpu_list")
        done
        slm_first=${slm_best%%[,-]*}
        is_unsigned_number "$slm_first" || return 1
        slm_out="${slm_out:+$slm_out,}$slm_cpu:$slm_first"
    done
    [ -n "$slm_out" ] || return 1
    printf '%s\n' "$slm_out"
}

# sched_llc_groups <llc-map>
# Print the CPUs of each last-level cache of a sched_llc_map string, one
# group per word, the CPUs of a group joined by commas ("0,1,2 3,4,5").
# shellcheck disable=SC2317
sched_llc_groups() {
    printf '%s\n' "$1" | tr ',' '\n' | awk -F: '
        $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {
            if ($2 in g) g[$2] = g[$2] "," $1
            else { g[$2] = $1; order[++n] = $2 }
        }
        END { for (i = 1; i <= n; i++) printf "%s%s", (i > 1 ? " " : ""), g[order[i]]; if (n) print "" }'
}

# sched_trace_llc_moves <migrations-file> <llc-map> <from-ns> <to-ns>
# Count the sched_trace_migrations lines stamped in [<from-ns>, <to-ns>)
# (CLOCK_MONOTONIC nanoseconds, "-" for no bound) that leave the last-level
# cache of their source CPU and those within it, using a sched_llc_map
# string. Prints "cross_llc=<n> intra_llc=<n> unknown=<n>" (unknown: a CPU not
# in the map). Returns 1 for an unreadable file.
# shellcheck disable=SC2317
sched_trace_llc_moves() {
    [ -r "$1" ] || return 1
    awk -v map="$2" -v from="$3" -v to="$4" '
        BEGIN {
            n = split(map, a, ",")
            for (i = 1; i <= n; i++) { split(a[i], kv, ":"); llc[kv[1]] = kv[2] }
            cross = 0; intra = 0; unknown = 0
        }
        {
            t = $1 * 1e9
            if ((from != "-" && t < from + 0) || (to != "-" && t >= to + 0)) next
            if (!($3 in llc) || !($4 in llc)) unknown++
            else if (llc[$3] == llc[$4]) intra++
            else cross++
        }
        END { printf "cross_llc=%d intra_llc=%d unknown=%d\n", cross, intra, unknown }' "$1"
}

# sched_schedstat_lb_totals <schedstat-file>
# Sum the load-balance counters of every CPU and sched domain in a
# /proc/schedstat version 17 snapshot (kernel/sched/stats.c show_schedstat:
# per idle type busy, idle and newly idle, 11 counters each, then the active
# balance counters). Prints "lb_count=<n> lb_gained=<n> lb_gained_busy=<n>
# lb_gained_idle=<n> lb_gained_newidle=<n> lb_imbalance_misfit=<n>
# alb_count=<n> alb_pushed=<n> domains=<n>". Returns 2 for another version,
# 1 for an unreadable file or one without domain lines.
# shellcheck disable=SC2317
sched_schedstat_lb_totals() {
    [ -r "$1" ] || return 1
    sslt_ver=$(awk '$1 == "version" { print $2; exit }' "$1")
    [ "$sslt_ver" = 17 ] || return 2
    awk '
        $1 ~ /^domain[0-9]+$/ && NF >= 48 {
            n++
            for (t = 0; t < 3; t++) {
                b = 4 + 11 * t
                lbc += $b
                g[t] += $(b + 7)
                mis += $(b + 6)
            }
            ac += $37
            ap += $39
        }
        END {
            if (n == 0) exit 1
            printf "lb_count=%d lb_gained=%d lb_gained_busy=%d lb_gained_idle=%d lb_gained_newidle=%d lb_imbalance_misfit=%d alb_count=%d alb_pushed=%d domains=%d\n",
                lbc, g[0] + g[1] + g[2], g[0], g[1], g[2], mis, ac, ap, n
        }' "$1"
}

# sched_samples_compact <client-output> <phase> <every-ms>
# Print the sched_load_client.py "SAMPLE phase=<phase>" lines of a file as
# "t_ms cpu util est" rows, keeping the first and last sample, every sample
# whose CPU differs from the previous one and one sample per <every-ms>, so a
# phase of hundreds of samples stays readable on the console. Returns 1 when
# the phase has no sample.
# shellcheck disable=SC2317
sched_samples_compact() {
    awk -v ph="$2" -v every="${3:-100}" '
        $1 == "SAMPLE" {
            p = ""; t = ""; c = ""; u = ""; e = ""
            for (i = 2; i <= NF; i++) {
                split($i, kv, "=")
                if (kv[1] == "phase") p = kv[2]
                else if (kv[1] == "t_ms") t = kv[2]
                else if (kv[1] == "cpu") c = kv[2]
                else if (kv[1] == "util") u = kv[2]
                else if (kv[1] == "est") e = kv[2]
            }
            if (p != ph) next
            n++
            row = sprintf("%8s %4s %5s %5s", t, c, u, e)
            if (n == 1 || c != last_cpu || t + 0 >= next_t) {
                print row
                next_t = t + every
                printed = n
            }
            last_cpu = c
            last_row = row
        }
        END {
            if (n == 0) exit 1
            if (printed != n) print last_row
        }' "$1"
}

# sched_kpi_summary <kpi-file> <key>...
# For each key, log "KPI <key>: count= min= median= max=" over the
# non-negative values of "<key>=<value>" fields in <kpi-file>
# (numeric_min_median_max); -1 and "-" mark a value that was not measured.
# The values are staged in <kpi-file>.values, next to the KPI file in the
# run's evidence directory, and removed afterwards.
# shellcheck disable=SC2317
sched_kpi_summary() {
    sks_file=$1
    shift
    for sks_key in "$@"; do
        tr ' ' '\n' <"$sks_file" | sed -n "s/^$sks_key=//p" >"$sks_file.values"
        sks_stats=$(numeric_min_median_max "$sks_file.values") || continue
        read -r sks_n sks_lo sks_med sks_hi <<EOF
$sks_stats
EOF
        log_info "KPI $sks_key: count=$sks_n min=$sks_lo median=$sks_med max=$sks_hi"
    done
    rm -f "$sks_file.values"
}
