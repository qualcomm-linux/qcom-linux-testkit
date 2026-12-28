#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Helpers for the vm.compaction_proactiveness suites.
#
# Kernel behaviour (mm/compaction.c, qcom-next):
#  - vm.compaction_proactiveness is a 0..100 sysctl, written through
#    proc_dointvec_minmax with extra1=0, extra2=100, so anything outside
#    the range is rejected with EINVAL and the value is left unchanged.
#  - kcompactd() sets its sleep timeout to MAX_SCHEDULE_TIMEOUT while the value
#    is 0, so the periodic proactive pass is off.
#  - compact_daemon_wake counts kcompactd_do_work(), which runs only for an
#    allocator or kswapd request (wakeup_kcompactd), never for the proactive
#    timer. compact_migrate_scanned counts every compact_zone() pass including
#    the proactive one.
# VMC_SYSCTL_DIR and VMC_VMSTAT can point at fixtures for host tests.

# shellcheck disable=SC2034 # VMC_REASON is consumed by the callers.
VMC_SYSCTL_DIR="${VMC_SYSCTL_DIR:-/proc/sys/vm}"
VMC_VMSTAT="${VMC_VMSTAT:-/proc/vmstat}"
VMC_PROC_DIR="${VMC_PROC_DIR:-/proc}"

# vmc_read_value
# Print the current compaction_proactiveness value. Returns 1 when unreadable.
vmc_read_value() {
    [ -r "$VMC_SYSCTL_DIR/compaction_proactiveness" ] || return 1
    vmc_rv=$(cat "$VMC_SYSCTL_DIR/compaction_proactiveness" 2>/dev/null) || return 1
    printf '%s\n' "$vmc_rv"
}

# vmc_write_value <value>
# Write the sysctl, return the shell status of the write (non-zero on EINVAL).
vmc_write_value() {
    printf '%s\n' "$1" >"$VMC_SYSCTL_DIR/compaction_proactiveness" 2>/dev/null
}

# vmc_vmstat <counter>
# Print one /proc/vmstat counter, empty and return 1 when it is absent.
vmc_vmstat() {
    vmc_vs=$(awk -v n="$1" '$1 == n { print $2; found = 1; exit } END { exit !found }' "$VMC_VMSTAT" 2>/dev/null) || return 1
    printf '%s\n' "$vmc_vs"
}

# vmc_kcompactd_pids
# Print "pid:name" for each kcompactd kernel thread (one per memory node).
vmc_kcompactd_pids() {
    for vmc_d in "$VMC_PROC_DIR"/[0-9]*; do
        [ -r "$vmc_d/comm" ] || continue
        vmc_c=$(cat "$vmc_d/comm" 2>/dev/null) || continue
        case "$vmc_c" in
            kcompactd[0-9]*) printf '%s:%s\n' "${vmc_d##*/}" "$vmc_c" ;;
        esac
    done
}

# vmc_snapshot <label>
# Print a one-line counter snapshot for the console.
vmc_snapshot() {
    printf '%s: value=%s compact_daemon_wake=%s compact_migrate_scanned=%s compact_daemon_migrate_scanned=%s loadavg=%s\n' \
        "$1" "$(vmc_read_value)" "$(vmc_vmstat compact_daemon_wake)" \
        "$(vmc_vmstat compact_migrate_scanned)" \
        "$(vmc_vmstat compact_daemon_migrate_scanned)" \
        "$(cut -d' ' -f1-3 "$VMC_PROC_DIR/loadavg" 2>/dev/null)"
}

# vmc_dmesg_mark
# Print a kernel log mark for vmc_dmesg_faults. kernel_log_mark writes a unique
# token to /dev/kmsg, so the window stays exact after the ring buffer wraps;
# without it the line count is used. Prints 0 when dmesg is unavailable.
vmc_dmesg_mark() {
    kernel_log_mark 2>/dev/null || printf '0\n'
}

# vmc_dmesg_faults <mark>
# Print kernel fault blocks logged after <mark> that name compaction anywhere
# in the block (compact_zone, kcompactd, compaction.c and so on). A block
# starts at a BUG/WARNING/Oops/Call Trace/general protection line and spans up
# to 40 following lines or the next header. Return 0 when any is found.
vmc_dmesg_faults() {
    vmc_tmp=$(mktemp 2>/dev/null) || return 1
    if ! kernel_log_since "$1" "$vmc_tmp" 2>/dev/null; then
        rm -f "$vmc_tmp"
        return 1
    fi
    awk '
        function flush(   i, text) {
            if (n > 0) {
                text = ""
                for (i = 0; i < n; i++) text = text buf[i] "\n"
                if (text ~ /compact_zone|kcompactd|compaction\.c|isolate_migratepages|compact_node|proactive_compact/) {
                    if (shown++ < 3) printf "%s", text
                }
            }
            n = 0
        }
        /BUG:|WARNING:|Oops|Call [Tt]race|general protection/ { flush(); inblk = 1 }
        inblk { buf[n++] = $0; if (n >= 40) { flush(); inblk = 0 } }
        END { flush() }
    ' "$vmc_tmp" | head -n 60 | grep .
    vmc_rc=$?
    rm -f "$vmc_tmp"
    return "$vmc_rc"
}

# vmc_kcompactd_switches
# Print "pid switches" for every kcompactd thread: the scheduler timeslice
# count (third schedstat field, CONFIG_SCHED_INFO) or nr_switches from
# /proc/<pid>/sched. Returns 1 when no thread exposes a counter.
vmc_kcompactd_switches() {
    vmc_got=1
    for vmc_e in $(vmc_kcompactd_pids); do
        vmc_p=${vmc_e%%:*}
        vmc_sw=""
        if [ -r "$VMC_PROC_DIR/$vmc_p/schedstat" ]; then
            vmc_sw=$(awk '{ print $3; exit }' "$VMC_PROC_DIR/$vmc_p/schedstat" 2>/dev/null)
        fi
        if [ -z "$vmc_sw" ] && [ -r "$VMC_PROC_DIR/$vmc_p/sched" ]; then
            vmc_sw=$(awk -F: '$1 ~ /^ *nr_switches/ { gsub(/ /, "", $2); print $2; exit }' "$VMC_PROC_DIR/$vmc_p/sched" 2>/dev/null)
        fi
        case "$vmc_sw" in
            ''|*[!0-9]*) continue ;;
        esac
        printf '%s %s\n' "$vmc_p" "$vmc_sw"
        vmc_got=0
    done
    return "$vmc_got"
}

# vmc_cpu_times
# Print "idle total" jiffies from the aggregate cpu line of /proc/stat
# (idle plus iowait, user..steal). Returns 1 when unreadable.
vmc_cpu_times() {
    awk '$1 == "cpu" { t = 0; for (i = 2; i <= 9; i++) t += $i; print $5 + $6, t; f = 1; exit } END { exit !f }' \
        "$VMC_PROC_DIR/stat" 2>/dev/null
}

# vmc_common_checks
# Common prerequisites. Sets VMC_REASON and returns 2 for SKIP (sysctl absent,
# CONFIG_COMPACTION off), 1 for FAIL (unreadable or not 0..100).
vmc_common_checks() {
    if [ ! -e "$VMC_SYSCTL_DIR/compaction_proactiveness" ]; then
        VMC_REASON="$VMC_SYSCTL_DIR/compaction_proactiveness is absent, the kernel is built without CONFIG_COMPACTION"
        return 2
    fi
    vmc_cur=$(vmc_read_value) || {
        VMC_REASON="$VMC_SYSCTL_DIR/compaction_proactiveness exists but cannot be read"
        return 1
    }
    case "$vmc_cur" in
        ''|*[!0-9]*)
            VMC_REASON="compaction_proactiveness reads '$vmc_cur', not an integer"
            return 1
            ;;
    esac
    if [ "$vmc_cur" -gt 100 ]; then
        VMC_REASON="compaction_proactiveness reads $vmc_cur, outside the kernel range 0..100"
        return 1
    fi
    return 0
}

# vmc_fd_count
# Print the number of open file descriptors of the running shell ($$).
vmc_fd_count() {
    vmc_n=0
    for vmc_f in "$VMC_PROC_DIR/$$"/fd/*; do
        [ -e "$vmc_f" ] && vmc_n=$((vmc_n + 1))
    done
    printf '%s\n' "$vmc_n"
}
