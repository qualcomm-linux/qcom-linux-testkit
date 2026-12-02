#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Shared helpers for the Arm PMU (Performance Monitoring Unit) validation
# suites. Source after functestlib.sh:
#   . "$TOOLS/lib_pmu.sh"
#
# The helpers only depend on perf, a POSIX shell and base utilities. They
# discover PMU instances from sysfs at runtime and never install packages.

# shellcheck disable=SC2034 # PMU_SKIP_REASON and PMU_COUNT are consumed by the sourcing suites.
PMU_SYSFS_ROOT="${PMU_SYSFS_ROOT:-/sys/bus/event_source/devices}"
PMU_PERF_TIMEOUT="${PMU_PERF_TIMEOUT:-60}"
PMU_CPU_ITERS="${PMU_CPU_ITERS:-300000}"
PMU_MEM_BS="${PMU_MEM_BS:-33554432}"
PMU_MEM_COUNT="${PMU_MEM_COUNT:-16}"
# shellcheck disable=SC2034 # Consumed by the sourcing suites.
PMU_SKIP_REASON=""
# shellcheck disable=SC2034 # Consumed by the sourcing suites.
PMU_COUNT=""

# pmu_list_devices
# Print the name of each armv8_pmuv3 PMU instance, one per line.
# Output: PMU names such as armv8_pmuv3 or armv8_pmuv3_0. Empty when none.
pmu_list_devices() {
    for pmu_ld_dev in "$PMU_SYSFS_ROOT"/armv8_pmuv3*; do
        [ -d "$pmu_ld_dev" ] || continue
        basename "$pmu_ld_dev"
    done
}

# pmu_device_cpus <pmu-name>
# Print the CPU list served by a PMU instance (sysfs cpus or cpumask file).
# Output: a Linux CPU list such as 0-3. Empty when the PMU does not report one.
pmu_device_cpus() {
    pmu_dc_cpus="$(read_first_line "$PMU_SYSFS_ROOT/$1/cpus")"
    if [ -z "$pmu_dc_cpus" ]; then
        pmu_dc_cpus="$(read_first_line "$PMU_SYSFS_ROOT/$1/cpumask")"
    fi
    printf '%s\n' "$pmu_dc_cpus"
}

# pmu_device_for_cpu <cpu>
# Print the PMU instance that serves a CPU. A single PMU with no CPU list is
# assumed to serve every CPU.
# Output: PMU name or nothing.
pmu_device_for_cpu() {
    pmu_dfc_cpu="$1"
    pmu_dfc_all="$(pmu_list_devices)"
    pmu_dfc_count=$(printf '%s\n' "$pmu_dfc_all" | awk 'NF { n++ } END { print n+0 }')
    for pmu_dfc_dev in $pmu_dfc_all; do
        pmu_dfc_list="$(pmu_device_cpus "$pmu_dfc_dev")"
        if [ -z "$pmu_dfc_list" ]; then
            if [ "$pmu_dfc_count" -eq 1 ]; then
                printf '%s\n' "$pmu_dfc_dev"
                return 0
            fi
            continue
        fi
        if cpu_in_list "$pmu_dfc_cpu" "$pmu_dfc_list"; then
            printf '%s\n' "$pmu_dfc_dev"
            return 0
        fi
    done
    return 1
}

# pmu_check_prereqs
# Verify that the PMU validation is applicable on this image and device.
# Sets PMU_SKIP_REASON when not applicable.
# Returns: 0 applicable, 2 not applicable (SKIP).
pmu_check_prereqs() {
    # shellcheck disable=SC2034 # Consumed by the sourcing suites.
    PMU_SKIP_REASON=""
    if ! command -v perf >/dev/null 2>&1; then
        PMU_SKIP_REASON="perf tool is not present in the image"
        return 2
    fi
    if [ -z "$(pmu_list_devices)" ]; then
        PMU_SKIP_REASON="No armv8_pmuv3 PMU found under $PMU_SYSFS_ROOT"
        return 2
    fi
    pmu_cp_paranoid="$(read_first_line /proc/sys/kernel/perf_event_paranoid)"
    case "$pmu_cp_paranoid" in
        ''|*[!0-9-]*)
            ;;
        *)
            if [ "$(id -u)" -ne 0 ] && [ "$pmu_cp_paranoid" -gt 1 ]; then
                PMU_SKIP_REASON="perf_event_paranoid=$pmu_cp_paranoid blocks unprivileged PMU access"
                return 2
            fi
            ;;
    esac
    return 0
}

# pmu_parse_count <perf-stat-csv-file>
# Print the first counter value found in "perf stat -x," output.
# Output: a decimal count, "<not supported>", "<not counted>" or nothing.
pmu_parse_count() {
    awk -F, '
        /^#/ { next }
        $1 ~ /^[0-9]+$/ { print $1; exit }
        $1 == "<not supported>" || $1 == "<not counted>" { print $1; exit }
    ' "$1" 2>/dev/null
}

# pmu_make_read_file <path> [megabytes]
# Create a fixture file for the read workload. Callers own removal.
# Returns: 0 on success, 1 when the file cannot be created.
pmu_make_read_file() {
    pmu_mr_mb="${2:-16}"
    dd if=/dev/urandom of="$1" bs=1048576 count="$pmu_mr_mb" >/dev/null 2>&1 || return 1
    [ -s "$1" ]
}

# pmu_measure <event> <out-file> <cpu|mem|read> [cpu]
# Run perf stat for one event around a bounded workload and set PMU_COUNT.
# Workload cpu is an integer loop, mem streams large buffers through dd and
# read checksums PMU_READ_FILE (see pmu_make_read_file). When a CPU index is
# given and taskset exists, the workload is pinned to it.
# Returns: 0 counted, 1 perf failed, 2 event unsupported, 3 event not counted.
pmu_measure() {
    pmu_m_event="$1"
    pmu_m_out="$2"
    pmu_m_kind="$3"
    pmu_m_cpu="${4:-}"
    case "$pmu_m_kind" in
        mem)
            # shellcheck disable=SC2016 # Script is intentionally expanded by the child shell.
            set -- sh -c 'dd if=/dev/zero of=/dev/null bs="$1" count="$2" >/dev/null 2>&1' sh "$PMU_MEM_BS" "$PMU_MEM_COUNT"
            ;;
        read)
            # shellcheck disable=SC2016 # Script is intentionally expanded by the child shell.
            set -- sh -c 'n=0; while [ "$n" -lt 3 ]; do cksum "$1" >/dev/null 2>&1; n=$((n+1)); done' sh "$PMU_READ_FILE"
            ;;
        *)
            # shellcheck disable=SC2016 # Script is intentionally expanded by the child shell.
            set -- sh -c 'i=0; while [ "$i" -lt "$1" ]; do i=$((i+1)); done' sh "$PMU_CPU_ITERS"
            ;;
    esac
    if [ -n "$pmu_m_cpu" ] && command -v taskset >/dev/null 2>&1; then
        set -- taskset -c "$pmu_m_cpu" "$@"
    fi
    PMU_COUNT=""
    run_with_timeout "$PMU_PERF_TIMEOUT" perf stat -x, -e "$pmu_m_event" -- "$@" >"$pmu_m_out" 2>&1
    pmu_m_rc=$?
    PMU_COUNT="$(pmu_parse_count "$pmu_m_out")"
    case "$PMU_COUNT" in
        "<not supported>")
            return 2
            ;;
        "<not counted>")
            return 3
            ;;
        "")
            if grep -qiE 'not supported|unknown|invalid|no such file|event syntax error|not found' "$pmu_m_out" 2>/dev/null; then
                return 2
            fi
            return 1
            ;;
    esac
    [ "$pmu_m_rc" -eq 0 ] || return 1
    return 0
}

# pmu_replay_output <file>
# Replay a bounded excerpt of saved perf output through the common logger so
# direct runs and LAVA consoles show the real failure reason. The YAML only
# publishes the .res file, so evidence kept in files is otherwise invisible.
pmu_replay_output() {
    log_file_with_label PERF "$1" 20
}

# pmu_first_cpu_of_device <pmu-name>
# Print the lowest online CPU served by a PMU instance.
pmu_first_cpu_of_device() {
    pmu_fc_list="$(pmu_device_cpus "$1")"
    for pmu_fc_cpu in $(get_online_cpus); do
        if [ -z "$pmu_fc_list" ] || cpu_in_list "$pmu_fc_cpu" "$pmu_fc_list"; then
            printf '%s\n' "$pmu_fc_cpu"
            return 0
        fi
    done
    return 1
}
