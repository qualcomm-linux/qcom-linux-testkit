#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# lib_sched.sh - CPU scheduler helpers: CPU capacity classes, scheduler
# fault attribution, sched tracepoint instances, migration and per-CPU
# activity parsing, RT/deadline thread listing, /proc/schedstat
# load-balance counters, workload sample and KPI summaries.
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

# A fault block is attributed to the scheduler when its header, a stack frame
# ("<symbol>+0x") or its Workqueue line names a kernel/sched/ source or one of
# these placement, load balancing, PELT, uclamp and schedutil functions.
SCHED_FAULT_ATTR_RE='kernel/sched/[a-z_]+\.[ch]|(^|[^[:alnum:]_])(sched_balance_[a-z_]+|load_balance|active_load_balance_cpu_stop|update_misfit_status|find_energy_efficient_cpu|select_task_rq_(fair|rt)|set_task_cpu|migrate_task_rq_fair|move_queued_task|__migrate_task|migration_cpu_stop|affine_move_task|update_load_avg|__update_load_avg_[a-z_]+|util_est_[a-z_]+|attach_entity_load_avg|detach_entity_load_avg|enqueue_task_fair|dequeue_task_fair|task_tick_fair|nohz_[a-z_]+|update_blocked_averages|sugov_[a-z_]+|cpufreq_driver_fast_switch|uclamp_[a-z_]+|__sched_setscheduler|sched_setattr|__do_sys_sched_setattr|compute_energy|em_cpu_energy|cpu_util|effective_cpu_util|build_perf_domains|partition_sched_domains[a-z_]*)\+'
# A fault whose header line matches this is dropped before attribution: a
# WARNING raised from __might_sleep()/__might_resched() names the check, not
# the scheduler. Only the header is tested (kernel_log_filter_faults).
SCHED_FAULT_EXCLUDE_RE='(^|[^[:alnum:]_])__might_(sleep|resched)\+'

# sched_scan_kernel_faults <kernel-log> <output-file> [other-blocks-file] [outcomes-file]
# Save to <output-file> the fault blocks kernel_log_filter_faults attributes
# to the CPU scheduler (SCHED_FAULT_ATTR_RE), leaving out faults whose header
# matches SCHED_FAULT_EXCLUDE_RE. Symbols are matched as whole stack frames
# ("<symbol>+0x"), so generic sleep frames such as schedule() or __schedule()
# do not attribute another subsystem's fault. The blocks the same parse did
# not attribute go to [other-blocks-file], and every fault header with its
# outcome to [outcomes-file] ("excluded", "counted" or "other", a tab, the
# header). Returns 0 when <output-file> is not empty, 1 when no attributed
# fault was found.
# shellcheck disable=SC2317
sched_scan_kernel_faults() {
    [ -z "${3:-}" ] || : >"$3"
    [ -z "${4:-}" ] || : >"$4"
    kernel_log_filter_faults "$1" "$SCHED_FAULT_ATTR_RE" "$SCHED_FAULT_EXCLUDE_RE" \
        "${3:-}" "" "" "${4:-}" >"$2" 2>/dev/null || true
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
# sched_scan_kernel_faults and print the scan: the source, the window and its
# quality (KERNEL_LOG_SINCE_STATUS), the lines read and the patterns; every
# fault the parser collected, by its header line, under the rule that decided
# it (excluded header, not attributed, counted), with the counted blocks in
# full; and a "lines read, collected, excluded, not attributed, counted"
# summary, also when the log is clean. An attributed fault is recorded as a
# FAIL naming <what> and the first counted header.
# Returns 0 when the log was clean, 1 after a FAIL, 2 when the kernel log is
# unavailable (warned, nothing recorded).
# shellcheck disable=SC2317
sched_kernel_fault_check() {
    if [ -z "$1" ] || ! kernel_log_since "$1" "$2/kernel-during-test.log" 2>/dev/null; then
        log_warn "Kernel fault scan ($3): the kernel log since mark '${1:-none}' is unavailable (kernel_log_since: dmesg), so scheduler faults during the test were not checked"
        return 2
    fi
    skfc_read=$(wc -l <"$2/kernel-during-test.log" | tr -d ' ')
    case "${KERNEL_LOG_SINCE_STATUS:-}" in
        exact) skfc_win="exact: the lines after the mark" ;;
        lost) skfc_win="lost: the mark left the ring buffer, so every retained line, all newer than the mark, is read" ;;
        approximate) skfc_win="approximate: the ring buffer wrapped and a numeric mark was used, so the window may miss lines from the start of the test or include lines from before it" ;;
        *) skfc_win="${KERNEL_LOG_SINCE_STATUS:-unknown}" ;;
    esac
    log_info "Kernel fault scan ($3): source dmesg since mark '$1' (kernel_log_since), window $skfc_win; $skfc_read lines read, saved as $2/kernel-during-test.log"
    [ "${KERNEL_LOG_SINCE_STATUS:-}" != approximate ] ||
        log_warn "Kernel fault scan ($3): the window is approximate, so a clean result does not prove that no scheduler fault was logged during the test"
    log_info "Kernel fault scan ($3): collected = every fault block kernel_log_filter_faults starts (BUG, WARNING, Oops, panic, kernel abort, SError, Unhandled fault, invalid opcode, soft and hard lockup, RCU stall, hung task, UBSAN, refcount_t, SMMU context fault)"
    log_info "Kernel fault scan ($3): excluded = collected headers matching '$SCHED_FAULT_EXCLUDE_RE'; counted = blocks whose header, a stack frame or the Workqueue line matches '$SCHED_FAULT_ATTR_RE'; not attributed = the other blocks"
    skfc_rc=0
    if sched_scan_kernel_faults "$2/kernel-during-test.log" "$2/kernel-faults.log" \
        "$2/kernel-other-faults.log" "$2/kernel-fault-outcomes.log"; then
        skfc_rc=1
    fi
    # Split the parser's outcome lines ("<outcome><TAB><header>") by outcome.
    for skfc_f in excluded unattributed counted; do
        : >"$2/kernel-faults-$skfc_f.log"
    done
    awk -F '\t' -v dir="$2" '
        $1 == "excluded" { f = dir "/kernel-faults-excluded.log" }
        $1 == "other" { f = dir "/kernel-faults-unattributed.log" }
        $1 == "counted" { f = dir "/kernel-faults-counted.log" }
        $1 == "excluded" || $1 == "other" || $1 == "counted" {
            print substr($0, length($1) + 2) >>f
        }' "$2/kernel-fault-outcomes.log" 2>/dev/null || :
    skfc_excl=$(wc -l <"$2/kernel-faults-excluded.log" | tr -d ' ')
    skfc_other=$(wc -l <"$2/kernel-faults-unattributed.log" | tr -d ' ')
    skfc_counted=$(wc -l <"$2/kernel-faults-counted.log" | tr -d ' ')
    if [ "$skfc_excl" -gt 0 ]; then
        log_info "Kernel fault scan ($3): $skfc_excl excluded (rule: the header matches the exclusion pattern, a __might_sleep/__might_resched check), first 40:"
        log_file_with_label_escaped KFAULT-EXCLUDED "$2/kernel-faults-excluded.log" 40
    fi
    if [ "$skfc_other" -gt 0 ]; then
        log_info "Kernel fault scan ($3): $skfc_other not attributed (rule: no kernel/sched/ source or scheduler symbol in the header, stack frames or Workqueue line; blocks in $2/kernel-other-faults.log), first 40:"
        log_file_with_label_escaped KFAULT-NOT-ATTRIBUTED "$2/kernel-faults-unattributed.log" 40
    fi
    if [ "$skfc_rc" = 1 ]; then
        log_info "Kernel fault scan ($3): $skfc_counted counted (rule: header, stack frame or Workqueue line attributed to the scheduler):"
        log_file_with_label_escaped KFAULT-COUNTED "$2/kernel-faults-counted.log" 40
        log_info "Kernel fault scan ($3): counted fault blocks in full:"
        log_file_with_label_escaped SCHED-KERNEL-FAULT "$2/kernel-faults.log"
    fi
    log_info "Kernel fault scan ($3) summary: lines read $skfc_read, collected $((skfc_excl + skfc_other + skfc_counted)), excluded $skfc_excl, not attributed $skfc_other, counted $skfc_counted"
    if [ "$skfc_rc" = 1 ]; then
        skfc_first=$(head -n 1 "$2/kernel-faults-counted.log")
        [ -n "$skfc_first" ] || skfc_first=$(head -n 1 "$2/kernel-faults.log")
        test_result_record FAIL "the kernel logged a fault in the $3 path during the test: $skfc_first"
    fi
    return "$skfc_rc"
}

# sched_load_client_run <deadline-s> <stdout-file> <stderr-file> <arg>...
# Run Runner/utils/sched_load_client.py <arg>... with python3 under
# run_with_bounded_timeout <deadline-s>, its stdout and stderr in the given
# files. Before it starts, print the command line (log_command_line), the
# deadline, the files and the working directory; after it, the exit status
# and the duration. On a deadline expiry print the process state captured
# before the kill (bounded_timeout_capture_process_state); on a death by
# signal print its stack (coredump_log_backtrace, with the PID from the
# client's CLIENT line). In both cases a last line naming the cause is
# appended to <stderr-file>, so a caller quoting its last line reports the
# deadline or the signal. Call it directly, not in a command substitution.
# Returns the client's exit status, 124 on expiry.
# shellcheck disable=SC2317
sched_load_client_run() {
    slcr_deadline="$1"
    slcr_out="$2"
    slcr_err="$3"
    shift 3
    slcr_py=$(command -v python3 2>/dev/null) || slcr_py=python3
    set -- "$slcr_py" "$TOOLS/sched_load_client.py" "$@"
    log_command_line sched_load_client "$@"
    log_info "sched_load_client: deadline ${slcr_deadline} s, stdout $slcr_out, stderr $slcr_err, cwd $PWD"
    slcr_state="${slcr_err%.err}.timeout-state.txt"
    slcr_t0=$(get_monotonic_ms)
    # shellcheck disable=SC2034 # read by run_with_bounded_timeout
    BOUNDED_TIMEOUT_DIAGNOSTIC_FILE="$slcr_state"
    run_with_bounded_timeout "$slcr_deadline" "$@" >"$slcr_out" 2>"$slcr_err"
    slcr_rc=$?
    slcr_expired="${BOUNDED_TIMEOUT_EXPIRED:-0}"
    # shellcheck disable=SC2034 # read by run_with_bounded_timeout
    BOUNDED_TIMEOUT_DIAGNOSTIC_FILE=""
    log_info "sched_load_client: exit $slcr_rc after $(($(get_monotonic_ms) - slcr_t0)) ms"
    if [ "$slcr_expired" = 1 ]; then
        # the last stderr line is what the runners quote in their FAIL
        printf 'sched_load_client: ran past its %s s deadline and was stopped (exit 124)\n' \
            "$slcr_deadline" >>"$slcr_err"
        log_warn "sched_load_client ran past its ${slcr_deadline} s deadline and was stopped; its state before the kill (State line, stat, wchan, syscall and kernel stack; full capture in $slcr_state):"
        awk '/^--- / { keep = ($0 ~ /\/(stat|wchan|syscall|stack) ---$/) }
             keep || /^State:/' "$slcr_state" >"$slcr_state.brief" 2>/dev/null || true
        log_file_with_label_escaped CLIENT-STATE "$slcr_state.brief" 60
    elif [ "$slcr_rc" -gt 128 ] && [ "$slcr_rc" -lt 192 ]; then
        slcr_pid=$(sed -n 's/^CLIENT pid=\([0-9]*\).*/\1/p' "$slcr_out" | head -n 1)
        printf 'sched_load_client: died from signal %s (exit %s)\n' \
            "$((slcr_rc - 128))" "$slcr_rc" >>"$slcr_err"
        log_warn "sched_load_client died from signal $((slcr_rc - 128)) (pid ${slcr_pid:-unknown})"
        if [ -n "$slcr_pid" ]; then
            coredump_log_backtrace "$slcr_pid" sched_load_client "${slcr_out%/*}" ||
                log_warn "no stack trace of sched_load_client pid $slcr_pid (see the coredump lines above)"
        else
            log_warn "the client printed no CLIENT pid line, so no stack trace was looked up"
        fi
    fi
    return "$slcr_rc"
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

# sched_rt_dl_tasks <cpu-list> [max-lines]
# List the SCHED_FIFO, SCHED_RR and SCHED_DEADLINE threads whose last CPU
# (/proc/<pid>/task/<tid>/stat field 39) is in <cpu-list> (CPU numbers
# separated by spaces or commas), from ${SCHED_PROC_ROOT:-/proc}. Such a
# thread can raise a CPU's schedutil request on its own: an RT task's
# uclamp.min defaults to sched_util_clamp_min_rt_default (1024), and a
# deadline task adds its bandwidth. Prints "rt_dl_threads=<n>" and then at
# most [max-lines] (default 20) "tid= class=FIFO|RR|DL rtprio= cpu= ticks=
# comm=" lines, the threads with the most CPU time (utime + stime, field 14
# + 15, clock ticks since they started) first. Returns 1 when no stat file
# is readable.
# shellcheck disable=SC2317
sched_rt_dl_tasks() {
    srdt_root=${SCHED_PROC_ROOT:-/proc}
    set -- "$1" "${2:-20}" "$srdt_root"/[0-9]*/task/[0-9]*/stat
    [ -r "$3" ] || return 1
    srdt_cpus=$1
    srdt_max=$2
    shift 2
    # cat skips a thread that exited after the glob; the comm in parentheses
    # can hold spaces and parentheses, so the fields after the last ")" are
    # split on their own (field 3 is the first of them).
    cat "$@" 2>/dev/null | awk -v cpus="$srdt_cpus" -v max="$srdt_max" '
        BEGIN {
            n = split(cpus, list, /[ ,]+/)
            for (i = 1; i <= n; i++) if (list[i] != "") want[list[i]] = 1
            cls[1] = "FIFO"; cls[2] = "RR"; cls[6] = "DL"
        }
        {
            open_p = index($0, "(")
            if (!match($0, /\)[^)]*$/) || open_p == 0) next
            comm = substr($0, open_p + 1, RSTART - open_p - 1)
            split(substr($0, 1, open_p - 1), head, " ")
            nf = split(substr($0, RSTART + 2), f, " ")
            if (nf < 39) next
            pol = f[39] + 0
            if (!(pol in cls) || !(f[37] in want)) next
            rows++
            line[rows] = sprintf("tid=%s class=%s rtprio=%s cpu=%s ticks=%d comm=%s", head[1], cls[pol], f[38], f[37], f[12] + f[13], comm)
            ticks[rows] = f[12] + f[13]
        }
        END {
            printf "rt_dl_threads=%d\n", rows
            for (k = 1; k <= rows && k <= max; k++) {
                best = 0
                for (i = 1; i <= rows; i++)
                    if (!(i in done) && (best == 0 || ticks[i] > ticks[best])) best = i
                done[best] = 1
                print line[best]
            }
        }'
}

# sched_trace_awk_lib
# Print the awk functions the trace summaries share, for a program built as
# awk "$(sched_trace_awk_lib)"'<program>'. For a tracefs text line:
#   trace_head()   sets t (ns), cpu (the [NNN] column), by (the comm-pid
#                  column), ev (the event name with its colon) and evi (its
#                  field); returns 0 for a line without them;
#   val(key)       the key=value argument of the event, "" when absent;
#   caller()       the caller a return probe prints ("(<caller>+off/size <-
#                  <function>)"), "" for an entry probe;
#   sugov_side(c)  whether caller c is schedutil (a sugov_* function or
#                  get_next_freq);
#   num(v)         whether v is a decimal number;
#   util_event()   for a cpu_util return probe event (effective_cpu_util,
#                  cpu= [cfs=] min= max= ret=, as tracefs_kprobe_add creates
#                  it) from a schedutil caller with numeric fields, sets
#                  u_cpu, u_cfs (-1 without the field), u_min, u_max and
#                  u_ret and returns 1. Energy-aware placement and
#                  sched_cpu_util() call the same function, some with NULL
#                  pointers whose numeric fetches are not valid.
# shellcheck disable=SC2317
sched_trace_awk_lib() {
    cat <<'AWK_EOF'
        function trace_head(    i, s) {
            s = ""; cpu = ""; by = ""; ev = ""; evi = 0
            for (i = 1; i <= NF && i <= 12; i++) {
                if (cpu == "" && $i ~ /^\[[0-9]+\]$/) { cpu = substr($i, 2, length($i) - 2) + 0 }
                else if (cpu == "") { by = (by == "" ? $i : by " " $i) }
                else if ($i ~ /^[0-9]+\.[0-9]+:$/) { s = $i; sub(/:$/, "", s); ev = $(i + 1); evi = i + 1; break }
            }
            if (s == "" || cpu == "") return 0
            t = s * 1e9
            return 1
        }
        function val(key,    j) {
            for (j = evi + 1; j <= NF; j++) if (index($j, key "=") == 1) return substr($j, length(key) + 2)
            return ""
        }
        function caller(    c) {
            if ($(evi + 2) != "<-") return ""
            c = $(evi + 1)
            sub(/^\(/, "", c)
            sub(/\+.*/, "", c)
            return c
        }
        function sugov_side(c) {
            return (c ~ /^sugov_/ || c == "get_next_freq")
        }
        function num(v) {
            return (v ~ /^[0-9]+$/)
        }
        function util_event() {
            if (ev != "cpu_util:" || !sugov_side(caller())) return 0
            u_cpu = val("cpu"); u_cfs = val("cfs"); u_min = val("min"); u_max = val("max"); u_ret = val("ret")
            if (u_cpu == "" || !num(u_min) || !num(u_max) || !num(u_ret)) return 0
            u_cpu += 0; u_min += 0; u_max += 0; u_ret += 0
            u_cfs = (num(u_cfs) ? u_cfs + 0 : -1)
            return 1
        }
AWK_EOF
}

# sched_trace_cpu_activity <trace-file> <cpu-list> <from-ns|-> <to-ns|-> [max-lines]
# Summarize a tracefs text trace with a "mono" trace_clock between <from-ns>
# and <to-ns> (CLOCK_MONOTONIC; "-" for the first or last event) for the CPUs
# in <cpu-list> (numbers separated by spaces or commas). sched_switch events
# are taken from the listed CPUs' [NNN] column; cpu_frequency and
# cpu_frequency_limits events by their cpu_id, whichever CPU emitted them (a
# slow-switch policy changes frequency from its sugov kthread, which may run
# on any CPU). "by=" is the task that was running when the event was emitted
# (the comm-pid column). Optional kprobe events, as tracefs_kprobe_add
# creates them, are summarized when present:
#   sugov_request  (cpufreq_driver_resolve_freq, pol= target= [freq=]): the
#                  raw frequency schedutil computed and, from a return probe,
#                  the table frequency it resolved to, from schedutil
#                  callers (an entry probe names none). A CPU can evaluate
#                  another CPU's policy (a remote update, with
#                  dvfs_possible_from_any_cpu), so requests are grouped by
#                  the policy pointer, not by the emitting CPU. A group
#                  belongs to the listed CPUs when a sugov:<cpu> kthread of
#                  a listed CPU targeted the same pointer, or, without such a
#                  target, when most of its requests follow, on the same
#                  CPU and within 1 ms, a schedutil cpu_util event of a
#                  listed CPU: schedutil reads the inputs of every CPU of
#                  the policy (sugov_get_util()) just before it computes
#                  the request, so that event is from the same evaluation.
#                  Policies with the same frequency table are told apart
#                  this way. Groups another sugov kthread targeted are left
#                  out. get_next_freq() returns early, without this call,
#                  while the raw frequency equals the cached one, so only
#                  changes of schedutil's raw frequency are seen;
#   cpufreq_target (__cpufreq_driver_target, pol= target= relation=) and
#   cpufreq_fast   (cpufreq_driver_fast_switch, pol= target=): requests that
#                  reached the cpufreq core, from sugov:<cpu> kthreads of the
#                  listed CPUs, fast switches on the listed CPUs, or any
#                  other task (relation=fast for a fast switch);
#   cpu_util       (effective_cpu_util return, see sched_trace_awk_lib): per
#                  listed CPU the run queue's aggregated minimum (uclamp.min
#                  with IRQ and deadline bandwidth) and maximum (uclamp.max)
#                  performance schedutil read, through its pointers.
# Prints:
#   "window_ms= cpus= switches= freq_events= no_switch_cpus=<list|-> limit_events= request_events= target_events= util_events="
#     (request_events counts the listed CPUs' requests; util_events only the
#     schedutil callers on the listed CPUs)
#     (a CPU without a switch in the window ran one task throughout, or
#     stayed idle, and gets no task line);
#   "task pid= comm= class=CFS nice=|RT rtprio=|DL|idle cpus= runtime_ms= share_pct="
#     for at most [max-lines] (default 15) tasks, the longest runtime first;
#     share_pct is of the window on one CPU, and class comes from the
#     sched_switch prio (below 0 deadline, below 100 RT, rtprio = 99 - prio);
#   "freq t_ms= khz= cpu_ids= on_cpu= by=" per frequency change (the events
#     of one change, one per policy CPU, merged), the first [max-lines];
#   "limits t_ms= min= max= cpu_id= on_cpu= by=", the first [max-lines];
#   "request pol= owner=sugov:<cpu>|eval n= raw_min= raw_max= raw_last= freq_min= freq_max= on_cpus="
#     per policy pointer group of the listed CPUs (freq_* - without a
#     return probe; owner eval: attributed by the evaluation, see above);
#   "target t_ms= khz= relation= on_cpu= by=", the first [max-lines];
#   "util cpu= n= ret_max= min_max= max_min= max_max=" per listed CPU (the
#     highest result and minimum, the lowest and highest maximum).
# t_ms is after the window start. Returns 1 for an unreadable file.
# shellcheck disable=SC2317
sched_trace_cpu_activity() {
    [ -r "$1" ] || return 1
    awk -v cpus="$2" -v from="$3" -v to="$4" -v max="${5:-15}" "$(sched_trace_awk_lib)"'
        function cls(p, pid) {
            if (pid == 0) return "idle"
            if (p < 0) return "DL"
            if (p < 100) return "RT rtprio=" (99 - p)
            return "CFS nice=" (p - 120)
        }
        function credit(c, upto,    k) {
            if (!(c in since)) return
            k = who[c]
            run[k] += upto - since[c]
            if (index("," where[k] ",", "," c ",") == 0) where[k] = (where[k] == "" ? c : where[k] "," c)
        }
        BEGIN {
            n = split(cpus, list, /[ ,]+/)
            for (i = 1; i <= n; i++) if (list[i] != "") { want[list[i] + 0] = 1; shown = (shown == "" ? list[i] : shown "," list[i]) }
        }
        {
            if (!trace_head()) next
            # the last schedutil input read per CPU, also just before the
            # window, for the request that follows it
            if (ev == "cpu_util:" && util_event()) { lastu[cpu] = u_cpu; lastt[cpu] = t }
            if (from != "-" && t < from + 0) next
            if (to != "-" && t > to + 0) next
            if (first == "") first = t
            last = t
            if (ev == "sched_switch:") {
                if (!(cpu in want)) next
                pc = val("prev_comm"); pp = val("prev_pid"); pr = val("prev_prio")
                nc = val("next_comm"); np = val("next_pid"); nr = val("next_prio")
                if (pp == "" || np == "") next
                switches++
                if (!(cpu in since)) {
                    # who ran before the first switch: the prev task, from the window start
                    k = pp SUBSEP pc
                    who[cpu] = k; since[cpu] = (from != "-" ? from + 0 : t)
                    name[k] = pc; prio[k] = pr + 0; tpid[k] = pp + 0
                }
                credit(cpu, t)
                k = np SUBSEP nc
                name[k] = nc; prio[k] = nr + 0; tpid[k] = np + 0
                who[cpu] = k; since[cpu] = t
            } else if (ev == "cpu_frequency:") {
                st = val("state"); id = val("cpu_id")
                if (id == "" || !((id + 0) in want)) next
                nfreq++
                # one change emits an event per policy CPU back to back
                if (nchg > 0 && cs[nchg] == st && cc[nchg] == cpu && t - ct[nchg] < 1000000) {
                    ci[nchg] = ci[nchg] "," id
                } else {
                    nchg++; ct[nchg] = t; cs[nchg] = st; ci[nchg] = id; cc[nchg] = cpu; cb[nchg] = by
                }
            } else if (ev == "cpu_frequency_limits:") {
                id = val("cpu_id")
                if (id == "" || !((id + 0) in want)) next
                nlim++
                lt[nlim] = t; lmin[nlim] = val("min"); lmax[nlim] = val("max"); li[nlim] = id; lc[nlim] = cpu; lb[nlim] = by
            } else if (ev == "sugov_request:") {
                cl = caller()
                if (cl != "" && !sugov_side(cl)) next
                g = val("pol")
                if (g == "") g = "-"
                f = val("target") + 0
                rf = val("freq")
                if (!(g in gn)) { gorder[++ng] = g; gfmin[g] = ""; gfmax[g] = ""; gcpus[g] = "" }
                gn[g]++
                # from the same evaluation: the last schedutil input read on
                # this CPU was of a listed CPU, within 1 ms, and no request
                # followed it yet
                if ((cpu in lastu) && (lastu[cpu] in want) && t >= lastt[cpu] && t - lastt[cpu] <= 1000000) gm[g]++
                delete lastu[cpu]
                if (gn[g] == 1 || f < graw_lo[g]) graw_lo[g] = f
                if (gn[g] == 1 || f > graw_hi[g]) graw_hi[g] = f
                graw_last[g] = f
                if (num(rf)) {
                    rf += 0
                    if (gfmin[g] == "" || rf < gfmin[g]) gfmin[g] = rf
                    if (gfmax[g] == "" || rf > gfmax[g]) gfmax[g] = rf
                }
                if (index("," gcpus[g] ",", "," cpu ",") == 0) gcpus[g] = (gcpus[g] == "" ? cpu : gcpus[g] "," cpu)
            } else if (ev == "cpufreq_target:" || ev == "cpufreq_fast:") {
                g = val("pol")
                if (by ~ /^sugov:[0-9]+-/) {
                    sc = by; sub(/^sugov:/, "", sc); sub(/-.*/, "", sc)
                    if (g != "") gowner[g] = sc
                    if (!((sc + 0) in want)) next
                } else if (ev == "cpufreq_fast:" && !(cpu in want)) next
                ntgt++
                tr[ntgt] = (ev == "cpufreq_fast:" ? "fast" : val("relation"))
                tt[ntgt] = t; tf[ntgt] = val("target"); tc[ntgt] = cpu; tb[ntgt] = by
            } else if (util_event()) {
                if (!(u_cpu in want)) next
                nutil++
                pn[u_cpu]++
                if (pn[u_cpu] == 1 || u_ret > pret[u_cpu]) pret[u_cpu] = u_ret
                if (pn[u_cpu] == 1 || u_min > pmin[u_cpu]) pmin[u_cpu] = u_min
                if (pn[u_cpu] == 1 || u_max < pmaxlo[u_cpu]) pmaxlo[u_cpu] = u_max
                if (pn[u_cpu] == 1 || u_max > pmaxhi[u_cpu]) pmaxhi[u_cpu] = u_max
            }
        }
        END {
            lo = (from != "-" ? from + 0 : first)
            hi = (to != "-" ? to + 0 : last)
            for (c in since) credit(c, hi)
            win = hi - lo
            quiet = ""
            for (i = 1; i <= n; i++) if (list[i] != "" && !((list[i] + 0) in since)) quiet = (quiet == "" ? list[i] : quiet "," list[i])
            # request groups of the listed CPUs: targeted by a listed sugov
            # kthread, else (no owner) mostly from their evaluations
            for (k = 1; k <= ng; k++) {
                g = gorder[k]
                if (g in gowner) {
                    if ((gowner[g] + 0) in want) { gtag[g] = "sugov:" gowner[g]; nreq += gn[g] }
                } else if (gm[g] * 2 > gn[g]) {
                    gtag[g] = "eval"; nreq += gn[g]
                }
            }
            printf "window_ms=%.1f cpus=%s switches=%d freq_events=%d no_switch_cpus=%s limit_events=%d request_events=%d target_events=%d util_events=%d\n", win / 1e6, shown, switches, nfreq, (quiet == "" ? "-" : quiet), nlim, nreq, ntgt, nutil
            for (k = 1; k <= max; k++) {
                best = ""
                for (key in run) if (!(key in done) && (best == "" || run[key] > run[best])) best = key
                if (best == "") break
                done[best] = 1
                printf "task pid=%d comm=%s class=%s cpus=%s runtime_ms=%.1f share_pct=%.1f\n", tpid[best], name[best], cls(prio[best], tpid[best]), where[best], run[best] / 1e6, (win > 0 ? 100 * run[best] / win : 0)
            }
            for (k = 1; k <= nchg && k <= max; k++)
                printf "freq t_ms=%.1f khz=%s cpu_ids=%s on_cpu=%d by=%s\n", (ct[k] - lo) / 1e6, cs[k], ci[k], cc[k], cb[k]
            for (k = 1; k <= nlim && k <= max; k++)
                printf "limits t_ms=%.1f min=%s max=%s cpu_id=%s on_cpu=%d by=%s\n", (lt[k] - lo) / 1e6, lmin[k], lmax[k], li[k], lc[k], lb[k]
            for (k = 1; k <= ng; k++) {
                g = gorder[k]
                if (!(g in gtag)) continue
                printf "request pol=%s owner=%s n=%d raw_min=%d raw_max=%d raw_last=%d freq_min=%s freq_max=%s on_cpus=%s\n", g, gtag[g], gn[g], graw_lo[g], graw_hi[g], graw_last[g], (gfmin[g] == "" ? "-" : gfmin[g]), (gfmax[g] == "" ? "-" : gfmax[g]), gcpus[g]
            }
            for (k = 1; k <= ntgt && k <= max; k++)
                printf "target t_ms=%.1f khz=%s relation=%s on_cpu=%d by=%s\n", (tt[k] - lo) / 1e6, tf[k], tr[k], tc[k], tb[k]
            for (i = 1; i <= n; i++) {
                c = list[i] + 0
                if (list[i] != "" && (c in pn))
                    printf "util cpu=%d n=%d ret_max=%d min_max=%d max_min=%d max_max=%d\n", c, pn[c], pret[c], pmin[c], pmaxlo[c], pmaxhi[c]
            }
        }' "$1"
}

# sched_trace_raw_request <trace-file> <cpu-list> <from-ns> <to-ns> <top|last>
# Print a raw frequency (kHz) schedutil requested for the policy of
# <cpu-list> between <from-ns> and <to-ns>, from the sugov_request probe
# through the request lines of sched_trace_cpu_activity: "top" the highest
# raw request (raw_max), "last" the highest of the last raw requests per
# request group (raw_last), the request still in force at <to-ns>. Prints
# nothing when schedutil made no request there: get_next_freq() skips the
# call while the raw frequency is unchanged.
# shellcheck disable=SC2317
sched_trace_raw_request() {
    case "$5" in
        top) strr_f=raw_max ;;
        last) strr_f=raw_last ;;
        *) return 1 ;;
    esac
    sched_trace_cpu_activity "$1" "$2" "$3" "$4" 0 |
        sed -n "s/^request .* $strr_f=\([0-9]*\) .*/\1/p" | sort -n | tail -n 1
}

# sched_trace_task_share <activity-file> [pid ...]
# Sum the share of the task lines of a sched_trace_cpu_activity output
# ("task pid= comm= ... share_pct="), leaving out the idle task (pid 0) and
# every listed pid. Prints "<share-pct> <tasks>": the summed share with one
# decimal and up to six of those tasks as comm/pid:share%, separated by
# commas ("-" for none). Returns 1 for an unreadable file.
# shellcheck disable=SC2317
sched_trace_task_share() {
    [ -r "$1" ] || return 1
    stts_file=$1
    shift
    awk -v skip="$*" '
        BEGIN {
            n = split(skip, sl, /[ ,]+/)
            for (i = 1; i <= n; i++) if (sl[i] != "") ex[sl[i]] = 1
            ex["0"] = 1
        }
        $1 != "task" { next }
        {
            for (k in f) delete f[k]
            for (i = 2; i <= NF; i++) { split($i, kv, "="); f[kv[1]] = kv[2] }
            if (f["pid"] in ex) next
            sum += f["share_pct"]
            if (m++ < 6) {
                sep = (names == "" ? "" : ",")
                names = names sep f["comm"] "/" f["pid"] ":" f["share_pct"] "%"
            }
        }
        END { printf "%.1f %s\n", sum, (names == "" ? "-" : names) }' "$stts_file"
}

# sched_trace_util_inputs <trace-file> <cpu-list> <from-ns|-> <to-ns|-> <level>
# Per CPU of <cpu-list>, the inputs schedutil read between <from-ns> and
# <to-ns> (CLOCK_MONOTONIC, "-" for the first or last event) from the
# cpu_util return probe (effective_cpu_util, cpu= cfs= min= max= ret=, see
# sched_trace_awk_lib), from schedutil callers only. cfs= is the CFS
# utilization schedutil passed in (max of util_avg, runnable_avg and
# util_est), ret= the CPU utilization with RT, DL and IRQ added, min= and
# max= the run queue's aggregated minimum (uclamp.min, IRQ and deadline
# bandwidth) and maximum (uclamp.max) performance. perf is the level that
# CPU asks of its policy, as sugov_effective_cpu_perf() computes it:
# max(min, min(ret + ret / 4, max)), without an iowait boost; a shared
# policy runs at the highest perf of its CPUs. bound is max(min, max), the
# highest perf that CPU can ask whatever its utilization: schedutil adds
# the iowait boost to the utilization before sugov_effective_cpu_perf()
# caps it, so the boost stays within the bound too. Prints per CPU with
# events:
#   "input cpu= n= ret_last= cfs_last= min_last= max_last= perf_last=
#    ret_max= cfs_max= perf_max= min_max= max_min= above= max_le= min_ge=
#    min_eq= bound_max="
# (*_max the highest, max_min the lowest max; cfs -1 without the field)
# above counts the events with perf above <level>, max_le those with max at
# most <level>, min_ge and min_eq those with min at least or equal to it.
# Returns 1 for an unreadable file, 2 when no listed CPU has an event.
# shellcheck disable=SC2317
sched_trace_util_inputs() {
    [ -r "$1" ] || return 1
    awk -v cpus="$2" -v from="$3" -v to="$4" -v level="$5" "$(sched_trace_awk_lib)"'
        BEGIN {
            n = split(cpus, list, /[ ,]+/)
            for (i = 1; i <= n; i++) if (list[i] != "") want[list[i] + 0] = 1
            level += 0
        }
        {
            if (!trace_head() || !util_event()) next
            if (from != "-" && t < from + 0) next
            if (to != "-" && t > to + 0) next
            if (!(u_cpu in want)) next
            uc = u_cpu; r = u_ret; mi = u_min; ma = u_max; cf = u_cfs
            p = r + int(r / 4)
            if (p > ma) p = ma
            if (mi > p) p = mi
            cnt[uc]++
            lr[uc] = r; lc[uc] = cf; lmi[uc] = mi; lma[uc] = ma; lp[uc] = p
            if (cnt[uc] == 1 || r > mr[uc]) mr[uc] = r
            if (cnt[uc] == 1 || cf > mc[uc]) mc[uc] = cf
            if (cnt[uc] == 1 || p > mp[uc]) mp[uc] = p
            if (cnt[uc] == 1 || mi > mmi[uc]) mmi[uc] = mi
            if (cnt[uc] == 1 || ma < lmx[uc]) lmx[uc] = ma
            b = (mi > ma ? mi : ma)
            if (cnt[uc] == 1 || b > mb[uc]) mb[uc] = b
            if (p > level) ab[uc]++
            if (ma <= level) mle[uc]++
            if (mi >= level) mge[uc]++
            if (mi == level) meq[uc]++
        }
        END {
            for (i = 1; i <= n; i++) {
                if (list[i] == "") continue
                c = list[i] + 0
                if (!(c in cnt)) continue
                seen = 1
                printf "input cpu=%d n=%d ret_last=%d cfs_last=%d min_last=%d max_last=%d perf_last=%d ret_max=%d cfs_max=%d perf_max=%d min_max=%d max_min=%d above=%d max_le=%d min_ge=%d min_eq=%d bound_max=%d\n", c, cnt[c], lr[c], lc[c], lmi[c], lma[c], lp[c], mr[c], mc[c], mp[c], mmi[c], lmx[c], ab[c] + 0, mle[c] + 0, mge[c] + 0, meq[c] + 0, mb[c]
            }
            exit (seen ? 0 : 2)
        }' "$1"
}

# sched_debug_cpu_summary <sched-debug-file> <cpu-list>
# Summarize a copy of /sys/kernel/debug/sched/debug (kernel/sched/debug.c)
# for the CPUs in <cpu-list> (numbers separated by spaces or commas). The
# root cfs_rq ("cfs_rq[N]:/", or "cfs_rq[N]:" without group scheduling)
# holds the CFS signals schedutil reads; sched/debug prints no RT, DL or IRQ
# utilization, only the RT and DL task counts. Prints per CPU found:
#   "rq cpu= nr_running= cfs_util_avg= cfs_runnable_avg= cfs_util_est=
#    cfs_queued= cfs_runnable= rt_running= dl_running= throttled=<group,...|->
#    runnable=<comm/pid[:group],...|->"
# cfs_queued counts the queued CFS tasks of the hierarchy (h_nr_queued, or
# h_nr_running before 6.14) and cfs_runnable those not delayed for dequeue
# (h_nr_runnable, - when absent); a field the kernel does not print is -.
# throttled= lists the task groups whose cfs_rq on that CPU is throttled by
# CFS bandwidth control. runnable= lists the tasks in state R on that CPU,
# the running one first with a leading ">", with their task group when
# sched/debug prints it (a throttled task stays in state R off the cfs_rq).
# A root cfs_rq missing from the file (fully decayed and off the leaf list)
# reads 0. Returns 1 for an unreadable file, 2 when no listed CPU is in it.
# shellcheck disable=SC2317
sched_debug_cpu_summary() {
    [ -r "$1" ] || return 1
    awk -v cpus="$2" '
        function fld(    v) {
            v = $0
            sub(/^[^:]*:[ \t]*/, "", v)
            return v
        }
        BEGIN {
            n = split(cpus, list, /[ ,]+/)
            for (i = 1; i <= n; i++) if (list[i] != "") want[list[i] + 0] = 1
        }
        /^cpu#[0-9]+/ {
            cur = $1
            sub(/^cpu#/, "", cur)
            sub(/[^0-9].*$/, "", cur)
            cur += 0
            sect = "cpu"
            if (cur in want) found[cur] = 1
            next
        }
        /^(cfs_rq|rt_rq|dl_rq)\[[0-9]+\]:/ {
            sect = $0
            sub(/\[.*$/, "", sect)
            grp = $0
            sub(/^[^:]*:/, "", grp)
            gsub(/[ \t]/, "", grp)
            # the root cfs_rq: no group path, or "/"
            root = (grp == "" || grp == "/")
            next
        }
        /^runnable tasks:/ { sect = "tasks"; next }
        cur == "" || !(cur in want) { next }
        sect == "cpu" && $1 == ".nr_running" { nrr[cur] = fld() }
        sect == "cfs_rq" && root {
            if ($1 == ".util_avg") ua[cur] = fld()
            else if ($1 == ".runnable_avg") ra[cur] = fld()
            else if ($1 == ".util_est" || $1 == ".util_est_enqueued") ue[cur] = fld()
            else if ($1 == ".h_nr_queued" || ($1 == ".h_nr_running" && !(cur in hq))) hq[cur] = fld()
            else if ($1 == ".h_nr_runnable") hr[cur] = fld()
        }
        sect == "cfs_rq" && $1 == ".throttled" && fld() + 0 > 0 && !root {
            thr[cur] = (thr[cur] == "" ? grp : thr[cur] "," grp)
        }
        sect == "rt_rq" && $1 == ".rt_nr_running" { rt[cur] = fld() }
        sect == "dl_rq" && $1 == ".dl_nr_running" { dl[cur] = fld() }
        # print_task(): ">R" for the running task, " R" for a runnable one,
        # then the comm right aligned in 15 columns and the pid
        sect == "tasks" && /^(>R| R) / {
            comm = substr($0, 4, 15)
            sub(/^ +/, "", comm)
            gsub(/ /, "_", comm)
            nr = split(substr($0, 19), rest, " ")
            item = (substr($0, 1, 1) == ">" ? ">" : "") comm "/" rest[1]
            if (nr > 1 && rest[nr] ~ /^\//) item = item ":" rest[nr]
            if (run[cur] == "") run[cur] = item
            else if (substr($0, 1, 1) == ">") run[cur] = item "," run[cur]
            else run[cur] = run[cur] "," item
        }
        END {
            for (i = 1; i <= n; i++) {
                if (list[i] == "") continue
                c = list[i] + 0
                if (!(c in found)) continue
                seen = 1
                printf "rq cpu=%d nr_running=%s cfs_util_avg=%s cfs_runnable_avg=%s cfs_util_est=%s cfs_queued=%s cfs_runnable=%s rt_running=%s dl_running=%s throttled=%s runnable=%s\n", c, (c in nrr ? nrr[c] : "-"), (c in ua ? ua[c] : 0), (c in ra ? ra[c] : 0), (c in ue ? ue[c] : 0), (c in hq ? hq[c] : 0), (c in hr ? hr[c] : "-"), (c in rt ? rt[c] : "-"), (c in dl ? dl[c] : "-"), (c in thr ? thr[c] : "-"), (c in run ? run[c] : "-")
            }
            exit (seen ? 0 : 2)
        }' "$1"
}

# sched_debug_cpu_tasks <sched-debug-file> <cpu>
# Print every task sched/debug lists for <cpu> (print_rq(): each task whose
# task_cpu() is that CPU, in any state, the running one marked ">"), one
# "task state=<[>]S|R|D|...> comm= pid= group=<path|->" line each (spaces
# in the comm as "_"). Returns 1 for an unreadable file, 2 when the CPU
# lists no task.
# shellcheck disable=SC2317
sched_debug_cpu_tasks() {
    [ -r "$1" ] || return 1
    awk -v want="$2" '
        /^cpu#[0-9]+/ {
            cur = $1
            sub(/^cpu#/, "", cur)
            sub(/[^0-9].*$/, "", cur)
            sect = "cpu"
            next
        }
        /^(cfs_rq|rt_rq|dl_rq)\[[0-9]+\]:/ { sect = "rq"; next }
        /^runnable tasks:/ { sect = "tasks"; next }
        sect == "tasks" && cur != "" && cur + 0 == want + 0 && /^(>R| [A-Za-z]) / {
            comm = substr($0, 4, 15)
            sub(/^ +/, "", comm)
            gsub(/ /, "_", comm)
            nr = split(substr($0, 19), rest, " ")
            # the column header (" S task PID ...") has no pid
            if (rest[1] !~ /^[0-9]+$/) next
            grp = "-"
            if (nr > 1 && rest[nr] ~ /^\//) grp = rest[nr]
            st = (substr($0, 1, 1) == ">" ? ">" : "") substr($0, 2, 1)
            printf "task state=%s comm=%s pid=%s group=%s\n", st, comm, rest[1], grp
            found = 1
        }
        END { exit (found ? 0 : 2) }' "$1"
}

# sched_debug_runnable_leak <rq-summary> [capacity]
# Name a runnable accounting leak in one sched_debug_cpu_summary line ("rq
# cpu= ..."): the root cfs_rq counting more runnable tasks than queued ones
# (h_nr_runnable above h_nr_queued, which the kernel keeps at most equal:
# a task delayed for dequeue is queued but not runnable), or, with
# [capacity] and without h_nr_runnable, a root runnable_avg of at least nine
# tenths of the CPU capacity with nr_running 0 and no task in state R. The
# PELT runnable_avg follows h_nr_runnable, so a leaked count makes an idle
# CPU report full utilization to schedutil. Prints the finding, nothing
# otherwise. Returns 0 when it printed one, 1 otherwise.
# shellcheck disable=SC2317
sched_debug_runnable_leak() {
    printf '%s\n' "$1" | awk -v cap="${2:-}" '
        {
            for (i = 1; i <= NF; i++) { split($i, kv, "="); f[kv[1]] = kv[2] }
            q = f["cfs_queued"]; r = f["cfs_runnable"]
            if (q ~ /^[0-9]+$/ && r ~ /^[0-9]+$/) {
                if (r + 0 > q + 0) {
                    printf "root cfs_rq h_nr_runnable %d > h_nr_queued %d: runnable accounting leak (kernel)\n", r, q
                    found = 1
                }
                exit
            }
            ra = f["cfs_runnable_avg"]
            if (cap ~ /^[0-9]+$/ && cap + 0 > 0 && ra ~ /^[0-9]+$/ && f["nr_running"] == "0" && f["runnable"] == "-" && ra * 10 >= cap * 9) {
                printf "root cfs_rq runnable_avg %d near capacity %d with nr_running 0 and no task in state R: runnable accounting leak (kernel)\n", ra, cap
                found = 1
            }
            exit
        }
        END { exit (found ? 0 : 1) }'
}

# sched_debug_runnable_excess <rq-summary-file> <cpu>
# Print h_nr_runnable - h_nr_queued of the root cfs_rq of <cpu> from a
# sched_debug_cpu_summary file (its cfs_runnable and cfs_queued fields,
# as sched_debug_runnable_leak reads them), nothing when the file has no
# line for <cpu> or the line has no numeric h_nr_runnable (a root cfs_rq
# off the leaf list, or a kernel without the field).
# shellcheck disable=SC2317
sched_debug_runnable_excess() {
    awk -v cpu="$2" '
        $1 == "rq" && $2 == "cpu=" cpu {
            for (i = 1; i <= NF; i++) { split($i, kv, "="); f[kv[1]] = kv[2] }
            if (f["cfs_queued"] ~ /^[0-9]+$/ && f["cfs_runnable"] ~ /^[0-9]+$/)
                print f["cfs_runnable"] - f["cfs_queued"]
            exit
        }' "$1" 2>/dev/null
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

# sched_samples_compact <client-output> <phase> <every-ms> [until-ms]
# Print the sched_load_client.py "SAMPLE phase=<phase>" lines of a file as
# "t_ms cpu util est" rows, keeping the first and last sample, every sample
# whose CPU differs from the previous one and one sample per <every-ms>, so a
# phase of hundreds of samples stays readable on the console. With
# [until-ms], samples after it are left out (the last kept sample is the
# last one up to it). Returns 1 when the phase has no sample.
# shellcheck disable=SC2317
sched_samples_compact() {
    awk -v ph="$2" -v every="${3:-100}" -v until="${4:-}" '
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
            if (p != ph || (until != "" && t + 0 > until + 0)) next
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

# sched_samples_first_cross <client-output> <phase> <util|est> <ge|le> <value> [from-ms]
# Print "t_ms=<ms> value=<v> cpu=<cpu>" for the first sched_load_client.py
# "SAMPLE phase=<phase>" line, at or after [from-ms] (default 0), whose util
# (se.avg.util_avg) or est (se.avg.util_est) is at least (ge) or at most (le)
# <value>. Prints nothing when no sample crosses. Returns 1 when the phase
# has no sample with that reading (-1 marks an unavailable reading).
# shellcheck disable=SC2317
sched_samples_first_cross() {
    awk -v ph="$2" -v key="$3" -v op="$4" -v ref="$5" -v from="${6:-0}" '
        $1 == "SAMPLE" {
            p = ""; t = ""; c = ""; v = ""
            for (i = 2; i <= NF; i++) {
                split($i, kv, "=")
                if (kv[1] == "phase") p = kv[2]
                else if (kv[1] == "t_ms") t = kv[2]
                else if (kv[1] == "cpu") c = kv[2]
                else if (kv[1] == key) v = kv[2]
            }
            if (p != ph || v !~ /^[0-9]+(\.[0-9]+)?$/ || t + 0 < from + 0) next
            seen = 1
            if ((op == "ge" && v + 0 >= ref + 0) || (op == "le" && v + 0 <= ref + 0)) {
                printf "t_ms=%s value=%s cpu=%s\n", t, v, c
                exit
            }
        }
        END { exit !seen }' "$1"
}

# sched_samples_lost_ms <client-output> <phase> <until-ms> <step-ms> [from-ms]
# For a phase in which the task takes a sample every <step-ms> while it runs
# (the busy phase of sched_load_client.py), print "lost_ms=<ms> gaps=<n>
# longest_ms=<ms>" for the intervals that end from [from-ms] (default 0) to
# <until-ms>, the last one running from the last sample to <until-ms>.
# gaps counts the intervals longer than twice <step-ms>, lost_ms sums what
# each exceeds <step-ms> by (time the task did not run: other tasks,
# interrupts), longest_ms is the longest such interval. Returns 1 when the
# phase has fewer than two samples up to <until-ms>.
# shellcheck disable=SC2317
sched_samples_lost_ms() {
    awk -v ph="$2" -v until="$3" -v step="$4" -v from="${5:-0}" '
        function gap(d) {
            if (d > 2 * step) {
                gaps++
                lost += d - step
                if (d > longest) longest = d
            }
        }
        $1 == "SAMPLE" {
            p = ""; t = ""
            for (i = 2; i <= NF; i++) {
                split($i, kv, "=")
                if (kv[1] == "phase") p = kv[2]
                else if (kv[1] == "t_ms") t = kv[2]
            }
            if (p != ph || t !~ /^[0-9]+(\.[0-9]+)?$/ || t + 0 > until + 0) next
            n++
            if (n > 1 && t + 0 >= from + 0) gap(t - prev)
            prev = t
        }
        END {
            if (n < 2) exit 1
            gap(until - prev)
            printf "lost_ms=%.1f gaps=%d longest_ms=%.1f\n", lost, gaps + 0, longest
        }' "$1"
}

# sched_samples_est_below_util <client-output> <phase> <from-ms> <margin> [until-ms]
# Over the sched_load_client.py "SAMPLE phase=<phase>" lines from <from-ms>
# to [until-ms] (default the end) that carry both util and est, print "checked=<n> below=<n>
# worst_t_ms=<ms> worst_util=<u> worst_est=<e>": below counts the samples
# whose est is lower than util by more than <margin>, worst is the largest
# such shortfall ("-" when there is none). Returns 1 when no sample was
# checked.
# shellcheck disable=SC2317
sched_samples_est_below_util() {
    awk -v ph="$2" -v from="$3" -v margin="$4" -v until="${5:-}" '
        $1 == "SAMPLE" {
            p = ""; t = ""; u = ""; e = ""
            for (i = 2; i <= NF; i++) {
                split($i, kv, "=")
                if (kv[1] == "phase") p = kv[2]
                else if (kv[1] == "t_ms") t = kv[2]
                else if (kv[1] == "util") u = kv[2]
                else if (kv[1] == "est") e = kv[2]
            }
            if (p != ph || t + 0 < from + 0 || (until != "" && t + 0 > until + 0)) next
            if (u !~ /^[0-9]+$/ || e !~ /^[0-9]+$/) next
            n++
            if (u - e > margin + 0) {
                below++
                if (u - e > worst) { worst = u - e; wt = t; wu = u; we = e }
            }
        }
        END {
            if (n == 0) exit 1
            if (below == 0) { wt = "-"; wu = "-"; we = "-" }
            printf "checked=%d below=%d worst_t_ms=%s worst_util=%s worst_est=%s\n", n, below + 0, wt, wu, we
        }' "$1"
}

# sched_samples_est_reset <client-output> <phase> <margin> <max-activation>
# Find where util_est_update() (kernel/sched/fair.c) reset util_est up to
# util_avg in a sched_load_client.py light phase, which samples at the start
# of each activation: the first sample i (1 to <max-activation>) whose est
# is at least the util of sample i-1 minus <margin>. A reset copies the
# util_avg of the dequeue, which is at least the util_avg the activation
# started with. Print "t_ms=<ms> value=<est> util_before=<u> activation=<i>",
# nothing when no sample qualifies. Returns 1 when the phase has no sample
# with both readings.
# shellcheck disable=SC2317
sched_samples_est_reset() {
    awk -v ph="$2" -v margin="$3" -v maxi="$4" '
        $1 == "SAMPLE" {
            p = ""; t = ""; u = ""; e = ""
            for (i = 2; i <= NF; i++) {
                split($i, kv, "=")
                if (kv[1] == "phase") p = kv[2]
                else if (kv[1] == "t_ms") t = kv[2]
                else if (kv[1] == "util") u = kv[2]
                else if (kv[1] == "est") e = kv[2]
            }
            if (p != ph || u !~ /^[0-9]+$/ || e !~ /^[0-9]+$/) next
            seen = 1
            if (n >= 1 && n <= maxi + 0 && e + margin >= prev + 0) {
                printf "t_ms=%s value=%s util_before=%s activation=%d\n", t, e, prev, n
                exit
            }
            prev = u
            n++
        }
        END { exit !seen }' "$1"
}

# sched_samples_util_est_held <client-output> <phase> <from-ms> <until-ms> <margin>
# Over the sched_load_client.py "SAMPLE phase=<phase>" lines from <from-ms>
# to <until-ms> that carry util, est and run (se.avg.runnable_avg), count
# those at which util_est_update() (kernel/sched/fair.c) would hold a
# decreasing EWMA: est is at least <margin> above util, yet runnable_avg is
# more than <margin> above util ("skip updates of EWMA if we cannot grant
# that thread got all CPU time it wanted"). Print "checked=<n> held=<n>
# first_t_ms=<ms> first_util=<u> first_run=<r> first_est=<e>" ("-" when
# none is held). Returns 1 when no sample carries all three readings.
# shellcheck disable=SC2317
sched_samples_util_est_held() {
    awk -v ph="$2" -v from="$3" -v until="$4" -v margin="$5" '
        $1 == "SAMPLE" {
            p = ""; t = ""; u = ""; e = ""; r = ""
            for (i = 2; i <= NF; i++) {
                split($i, kv, "=")
                if (kv[1] == "phase") p = kv[2]
                else if (kv[1] == "t_ms") t = kv[2]
                else if (kv[1] == "util") u = kv[2]
                else if (kv[1] == "est") e = kv[2]
                else if (kv[1] == "run") r = kv[2]
            }
            if (p != ph || t + 0 < from + 0 || t + 0 > until + 0) next
            if (u !~ /^[0-9]+$/ || e !~ /^[0-9]+$/ || r !~ /^[0-9]+$/) next
            n++
            if (e - u >= margin + 0 && u + margin < r + 0) {
                if (!held) { ft = t; fu = u; fr = r; fe = e }
                held++
            }
        }
        END {
            if (n == 0) exit 1
            if (!held) { ft = "-"; fu = "-"; fr = "-"; fe = "-" }
            printf "checked=%d held=%d first_t_ms=%s first_util=%s first_run=%s first_est=%s\n", n, held + 0, ft, fu, fr, fe
        }' "$1"
}

# PELT time response. util_avg of a scheduling entity is a geometric series
# over 1024 us PELT periods with y^32 = 1/2 (LOAD_AVG_PERIOD, decay_load()
# and accumulate_sum() in kernel/sched/pelt.c): while it runs it climbs
# toward 1024, while it does not it decays toward 0, with a half-life of
# 32 periods (32.768 ms) of PELT time. A running rq's PELT clock advances by
# the wall time scaled by arch_scale_cpu_capacity() / 1024 and
# arch_scale_freq_capacity() / 1024 (update_rq_clock_pelt() in
# kernel/sched/pelt.h, applied through update_load_avg()); an idle rq syncs
# it back to the task clock, so idle time decays at wall-clock rate.
# The helpers below step that series in 0.1 ms of PELT time with the factor
# 2^(-0.1 / 32.768) = 0.99788691838, so they need no awk math library
# (busybox awk may be built without one).

# sched_pelt_ramp_ms <from> <to> <rate>
# Print, in ms with one decimal, the wall time util_avg of an always-running
# entity needs to climb from <from> to <to> when its rq's PELT clock runs at
# <rate> (0 < rate <= 1) of wall time: 32.768 * log2((1024 - from) /
# (1024 - to)) / rate. Returns 1 for from >= to, to >= 1024 or a rate
# outside (0, 1].
# shellcheck disable=SC2317
sched_pelt_ramp_ms() {
    awk -v a="$1" -v b="$2" -v r="$3" 'BEGIN {
        if (a !~ /^[0-9]+(\.[0-9]+)?$/ || b !~ /^[0-9]+(\.[0-9]+)?$/ || r !~ /^[0-9]*\.?[0-9]+$/) exit 1
        a += 0; b += 0; r += 0
        if (a >= b || b >= 1024 || r <= 0 || r > 1) exit 1
        gap = 1024 - a
        for (n = 0; gap > 1024 - b && n < 200000; n++) gap *= 0.99788691838
        if (gap > 1024 - b) exit 1
        printf "%.1f\n", n * 0.1 / r
    }'
}

# sched_pelt_decay_ms <from> <to> [floor]
# Print, in ms with one decimal, the time util_avg needs to decay from
# <from> to <to> toward a steady value [floor] (default 0, the average a
# periodic light load keeps), at wall-clock PELT rate: 32.768 *
# log2((from - floor) / (to - floor)). Returns 1 unless floor < to < from.
# shellcheck disable=SC2317
sched_pelt_decay_ms() {
    awk -v a="$1" -v b="$2" -v f="${3:-0}" 'BEGIN {
        if (a !~ /^[0-9]+(\.[0-9]+)?$/ || b !~ /^[0-9]+(\.[0-9]+)?$/ || f !~ /^[0-9]+(\.[0-9]+)?$/) exit 1
        a += 0; b += 0; f += 0
        if (!(f < b && b < a)) exit 1
        gap = a - f
        for (n = 0; gap > b - f && n < 200000; n++) gap *= 0.99788691838
        if (gap > b - f) exit 1
        printf "%.1f\n", n * 0.1
    }'
}

# sched_util_est_decay_ms <from> <to> <floor> <period-ms>
# Print the time, a multiple of <period-ms>, at which util_est of a task
# that wakes every <period-ms> falls from <from> to at most <to>, while its
# util_avg decays from <from> toward <floor> (sched_pelt_decay_ms). Replays
# util_est_update() (kernel/sched/fair.c) at every sleeping dequeue: the
# first one after the busy phase resets the EWMA to util_avg, each later one
# moves it a quarter of the way down (UTIL_EST_WEIGHT_SHIFT 2) unless it is
# within UTIL_EST_MARGIN (1024 / 100) of util_avg. A sample at the start of
# an activation shows the value of the previous dequeue. Returns 1 for
# invalid input or when util_est does not get there in 1000 periods.
# shellcheck disable=SC2317
sched_util_est_decay_ms() {
    awk -v a="$1" -v b="$2" -v f="$3" -v p="$4" 'BEGIN {
        if (a !~ /^[0-9]+(\.[0-9]+)?$/ || b !~ /^[0-9]+(\.[0-9]+)?$/ || f !~ /^[0-9]+(\.[0-9]+)?$/ || p !~ /^[0-9]+(\.[0-9]+)?$/) exit 1
        a += 0; b += 0; f += 0; p += 0
        if (!(f < b && b < a) || p <= 0) exit 1
        step = 1
        for (i = 0; i < int(p * 10 + 0.5); i++) step *= 0.99788691838
        est = a
        gap = a - f
        for (k = 1; k <= 1000; k++) {
            if (est <= b) { printf "%.1f\n", k * p; exit 0 }
            gap *= step
            d = int(f + gap)
            if (est - d >= 10) est = int((est * 4 - (est - d)) / 4)
        }
        exit 1
    }'
}

# sched_feature_state <name> [debugfs-root]
# Print "enabled", "disabled" or "unknown" for a scheduler feature in
# <debugfs-root>/sched/features (default root /sys/kernel/debug), which
# lists NO_<name> for a disabled feature (sched_feat_show(),
# kernel/sched/debug.c). Returns 0 when enabled, 1 when disabled, 2 when the
# file is unreadable (debugfs not mounted, not root) or lacks the name.
# shellcheck disable=SC2317
sched_feature_state() {
    sfs_list=$(cat "${2:-/sys/kernel/debug}/sched/features" 2>/dev/null) || sfs_list=""
    for sfs_f in $sfs_list; do
        if [ "$sfs_f" = "$1" ]; then
            printf 'enabled\n'
            return 0
        fi
        if [ "$sfs_f" = "NO_$1" ]; then
            printf 'disabled\n'
            return 1
        fi
    done
    printf 'unknown\n'
    return 2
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
