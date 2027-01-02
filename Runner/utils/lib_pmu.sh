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

# shellcheck disable=SC2034 # PMU_SKIP_REASON, PMU_FAIL_REASON, PMU_EVIDENCE and PMU_COUNT are consumed by the sourcing suites.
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
# Print the name of each Arm PMUv3 CPU PMU instance, one per line.
# The arm_pmuv3 driver registers the PMU under the generic name armv8_pmuv3
# (optionally suffixed _0, _1, ...) or under a CPU-specific name taken from the
# matched DT compatible, for example armv8_cortex_a55, armv8_cortex_a78,
# armv9_cortex_a720 or armv8_neoverse_n1. All of them use the armv8_ or armv9_
# prefix. Uncore PMUs (arm_cmn_*, arm_dsu_*, arm_smmuv3_pmcg_*, arm_spe_*,
# software and tracepoint PMUs) use other names and are not listed.
# Output: PMU names such as armv8_pmuv3 or armv8_cortex_a55. Empty when none.
pmu_list_devices() {
    for pmu_ld_dev in "$PMU_SYSFS_ROOT"/armv8_* "$PMU_SYSFS_ROOT"/armv9_*; do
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

# pmu_cpu_pmu_expected
# Look for evidence that the platform describes an Arm CPU PMU, so a PMU that
# is missing from sysfs is not mistaken for hardware that has none. Read-only
# and tolerant of unreadable sources. Evidence, any of:
#   - an enabled devicetree node whose compatible contains armv8-pmuv3 or ends
#     in -pmu for an Arm core (uncore dsu/cmn/smmu/spe/cspmu nodes are ignored)
#     under $PMU_DT_ROOT, /proc/device-tree or /sys/firmware/devicetree/base
#   - CONFIG_ARM_PMU=y or CONFIG_ARM_PMUV3=y in $PMU_CONFIG_GZ (/proc/config.gz)
#   - a kernel log line naming "hw perfevents", "PMU driver" or armv8_pmuv3,
#     read from $PMU_DMESG_FILE when set, otherwise from dmesg when allowed
# Sets PMU_EVIDENCE to a short description of the first evidence found.
# Returns: 0 a CPU PMU is expected, 1 no evidence found.
pmu_cpu_pmu_expected() {
    # shellcheck disable=SC2034 # Consumed by the sourcing suites.
    PMU_EVIDENCE=""
    for pmu_ex_root in ${PMU_DT_ROOT:-/proc/device-tree /sys/firmware/devicetree/base}; do
        [ -d "$pmu_ex_root" ] || continue
        for pmu_ex_node in "$pmu_ex_root"/*/compatible "$pmu_ex_root"/*/*/compatible; do
            [ -r "$pmu_ex_node" ] || continue
            pmu_ex_dir="${pmu_ex_node%/compatible}"
            pmu_ex_status=""
            if [ -r "$pmu_ex_dir/status" ]; then
                pmu_ex_status="$(tr -d '\000' <"$pmu_ex_dir/status" 2>/dev/null | head -n 1)"
            fi
            case "$pmu_ex_status" in
                disabled|fail*)
                    continue
                    ;;
            esac
            if tr '\0' '\n' <"$pmu_ex_node" 2>/dev/null |
                grep -v -E 'dsu|cmn|smmu|spe|cspmu' |
                grep -q -E 'armv8-pmuv3|^arm,.*-pmu$'; then
                PMU_EVIDENCE="devicetree node $pmu_ex_dir"
                return 0
            fi
        done
    done
    pmu_ex_cfg="${PMU_CONFIG_GZ:-/proc/config.gz}"
    if [ -r "$pmu_ex_cfg" ]; then
        if { gzip -dc "$pmu_ex_cfg" 2>/dev/null || zcat "$pmu_ex_cfg" 2>/dev/null; } |
            grep -q -E '^CONFIG_ARM_PMU(V3)?=y'; then
            PMU_EVIDENCE="kernel config enables CONFIG_ARM_PMU/CONFIG_ARM_PMUV3"
            return 0
        fi
    fi
    pmu_ex_log=""
    if [ -n "${PMU_DMESG_FILE:-}" ]; then
        pmu_ex_log="$(grep -i -E 'hw perfevents|PMU driver|armv8_pmuv3' "$PMU_DMESG_FILE" 2>/dev/null | head -n 1)"
    elif command -v dmesg >/dev/null 2>&1; then
        pmu_ex_log="$(dmesg 2>/dev/null | grep -i -E 'hw perfevents|PMU driver|armv8_pmuv3' | head -n 1)"
    fi
    if [ -n "$pmu_ex_log" ]; then
        PMU_EVIDENCE="kernel log: $pmu_ex_log"
        return 0
    fi
    return 1
}

# pmu_check_prereqs
# Verify that the PMU validation is applicable on this image and device.
# Sets PMU_SKIP_REASON for a SKIP and PMU_FAIL_REASON for a FAIL.
# A missing sysfs PMU is a SKIP only when pmu_cpu_pmu_expected finds no
# devicetree, kernel config or kernel log evidence that the platform has one.
# Returns: 0 applicable, 1 PMU described by the platform but not registered
# (FAIL), 2 not applicable (SKIP).
pmu_check_prereqs() {
    # shellcheck disable=SC2034 # Consumed by the sourcing suites.
    PMU_SKIP_REASON=""
    # shellcheck disable=SC2034 # Consumed by the sourcing suites.
    PMU_FAIL_REASON=""
    if ! command -v perf >/dev/null 2>&1; then
        PMU_SKIP_REASON="perf tool is not present in the image"
        return 2
    fi
    if [ -z "$(pmu_list_devices)" ]; then
        if pmu_cpu_pmu_expected; then
            PMU_FAIL_REASON="PMU described by the platform but not registered: no armv8_*/armv9_* PMU under $PMU_SYSFS_ROOT ($PMU_EVIDENCE)"
            return 1
        fi
        PMU_SKIP_REASON="No Arm PMUv3 CPU PMU (armv8_*/armv9_*) found under $PMU_SYSFS_ROOT and no devicetree, kernel config or kernel log evidence of one"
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
            if [ -z "${PMU_READ_FILE:-}" ] || [ ! -f "$PMU_READ_FILE" ] || [ ! -r "$PMU_READ_FILE" ]; then
                printf 'PMU_READ_FILE is unset or not a readable file: %s\n' "${PMU_READ_FILE:-}" >"$pmu_m_out"
                PMU_COUNT=""
                return 1
            fi
            # A failed checksum fails the workload; its stderr stays in the perf output.
            # shellcheck disable=SC2016 # Script is intentionally expanded by the child shell.
            set -- sh -c 'n=0; while [ "$n" -lt 3 ]; do cksum "$1" >/dev/null || exit 1; n=$((n+1)); done' sh "$PMU_READ_FILE"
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
# The raw file is not modified. log() neutralizes LAVA signal tokens.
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

# pmu_schedulable_cpu_of_device <pmu-name>
# Print the lowest online CPU served by a PMU instance that taskset can
# schedule on, so an isolated CPU does not fail a PMU that has a usable one.
# Output: a CPU index on stdout.
# Returns: 0 CPU found, 1 no schedulable online CPU, 2 taskset is missing so a
# workload cannot be pinned to the PMU.
pmu_schedulable_cpu_of_device() {
    command -v taskset >/dev/null 2>&1 || return 2
    pmu_sc_list="$(pmu_device_cpus "$1")"
    for pmu_sc_cpu in $(get_online_cpus); do
        if [ -n "$pmu_sc_list" ] && ! cpu_in_list "$pmu_sc_cpu" "$pmu_sc_list"; then
            continue
        fi
        if cpu_is_schedulable "$pmu_sc_cpu" >/dev/null 2>&1; then
            printf '%s\n' "$pmu_sc_cpu"
            return 0
        fi
    done
    return 1
}

# pmu_reexec_with_transcript <transcript-file> <script> [args...]
# Run the calling suite again with stdout and stderr copied to a suite-owned
# transcript, then exit with the status of that run. Call it once, right after
# sourcing the helpers and before any logging. The re-run sees
# PMU_TRANSCRIPT_ACTIVE=1 so callers can skip this step. When tee or mktemp is
# unavailable the function returns 1 and the suite continues without a
# transcript.
pmu_reexec_with_transcript() {
    pmu_rt_log="$1"
    shift
    command -v tee >/dev/null 2>&1 || return 1
    pmu_rt_rc="$(mktemp "${TMPDIR:-/tmp}/pmu_rc.XXXXXX" 2>/dev/null)" || return 1
    : >"$pmu_rt_log" || {
        rm -f "$pmu_rt_rc"
        return 1
    }
    {
        PMU_TRANSCRIPT_ACTIVE=1 sh "$@" 2>&1
        printf '%s\n' "$?" >"$pmu_rt_rc"
    } | tee "$pmu_rt_log"
    pmu_rt_status="$(cat "$pmu_rt_rc" 2>/dev/null)"
    rm -f "$pmu_rt_rc"
    case "$pmu_rt_status" in
        ''|*[!0-9]*)
            pmu_rt_status=1
            ;;
    esac
    exit "$pmu_rt_status"
}

# pmu_event_count <perf-stat-csv-file> <event>
# Print the value recorded for one event in "perf stat -x," output, so each
# member of a counter group measured in one run can be read back. The event
# column may carry a PMU prefix (armv8_pmuv3/cycles/) or a modifier suffix
# (cycles:u); both are accepted.
# Output: a decimal count, "<not supported>", "<not counted>" or nothing when
# the event has no record.
pmu_event_count() {
    awk -F, -v ev="$2" '
        /^#/ { next }
        {
            name = $3
            sub(/:[A-Za-z]+$/, "", name)
            n = split(name, part, "/")
            if (name == ev || (n >= 2 && part[2] == ev)) { print $1; exit }
        }
    ' "$1" 2>/dev/null
}
