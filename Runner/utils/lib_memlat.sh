#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Helpers for the memory-latency (memlat) scaling paths of qcom-next, which
# scale the CPU caches and memory buses with the CPUs. Sourced after
# functestlib.sh.
#
# Two paths exist, and a SoC uses one of them:
# - SCMI memlat (drivers/devfreq/scmi-qcom-memlat-devfreq.c, glymur, mahua,
#   hamoa, purwa and kaanapali machine data): the CPUCP firmware samples the
#   CPU AMU counters and votes DDR, LLCC and DDR QoS from per-cluster
#   monitors. Each bus is a faux devfreq device ("ddr", "llcc", "ddr-qos")
#   with the "remote" governor, whose cur_freq is read back from the firmware.
#   The driver binds to the CPUCP SCMI vendor protocol (protocol@80).
# - CPU OPP bandwidth votes (qcom-cpufreq-hw, older SoCs): CPU nodes declare
#   interconnects and their OPPs carry opp-peak-kBps, so each CPUFreq policy
#   CPU votes the bandwidth of its current OPP on its L3 (epss-l3/osm-l3) and
#   DDR paths. interconnect_summary lists those requests as "cpuN" rows on
#   every node of the path, and each node line carries the aggregated vote,
#   the maximum of the request peaks (icc_std_aggregate), that the provider
#   programs: an epss-l3 node sets the L3 frequency from it.

# shellcheck disable=SC2034 # MEMLAT_* results are read by sourcing runners.
MEMLAT_MODE=""
MEMLAT_DEVICES=""
MEMLAT_ICC_DIR=""
MEMLAT_CPU_CONSUMERS=""
MEMLAT_MACHINE=""
MEMLAT_REASON=""

# memlat_path_discover
# Find the memlat path of this SoC. Sets MEMLAT_MODE to "devfreq" or "cpu",
# MEMLAT_DEVICES (devfreq directories, devfreq mode), MEMLAT_ICC_DIR and
# MEMLAT_CPU_CONSUMERS (an extended regular expression of the "cpuN"
# interconnect consumers, cpu mode) and MEMLAT_MACHINE. Returns 0 when a path
# is usable, 1 when the device tree declares a path that does not work (FAIL),
# 2 when the SoC has no memlat path or its votes cannot be read (SKIP), with
# MEMLAT_REASON explaining a non-zero return.
memlat_path_discover() {
    MEMLAT_MODE=""
    MEMLAT_REASON=""
    mpd_root=$(dt_runtime_root 2>/dev/null || true)
    MEMLAT_MACHINE=$(dt_property_text "$mpd_root" compatible 2>/dev/null | tr '\n' ' ')
    MEMLAT_MACHINE=${MEMLAT_MACHINE% }
    [ -n "$MEMLAT_MACHINE" ] || MEMLAT_MACHINE=unknown
    MEMLAT_DEVICES=$(devfreq_devices_by_governor remote 2>/dev/null | tr '\n' ' ')
    MEMLAT_DEVICES=${MEMLAT_DEVICES% }

    mpd_vendor=""
    for mpd_node in $(dt_list_compatible_nodes arm,scmi fixed 2>/dev/null); do
        if [ -d "$mpd_node/protocol@80" ] && dt_node_enabled "$mpd_node/protocol@80"; then
            mpd_vendor="$mpd_node/protocol@80"
        fi
    done
    mpd_config=$(kernel_config_value CONFIG_SCMI_QCOM_MEMLAT_DEVFREQ 2>/dev/null ||
        printf '%s\n' "CONFIG_SCMI_QCOM_MEMLAT_DEVFREQ unknown")

    if [ -n "$MEMLAT_DEVICES" ]; then
        MEMLAT_MODE=devfreq
        return 0
    fi
    case "$mpd_config" in
        *=y|*=m)
            if [ -n "$mpd_vendor" ]; then
                MEMLAT_REASON="$mpd_config and the device tree enables the SCMI vendor protocol $mpd_vendor, but no devfreq device uses the remote (memlat) governor, check dmesg for scmi-qcom-devfreq-memlat probe errors and the CPUCP firmware memlat support"
                return 1
            fi
            ;;
    esac

    mpd_cpus=""
    for mpd_cpu in /sys/devices/system/cpu/cpu[0-9]*; do
        mpd_of=$(readlink -f "$mpd_cpu/of_node" 2>/dev/null) || continue
        dt_node_has_property "$mpd_of" interconnects && mpd_cpus="$mpd_cpus ${mpd_cpu##*/}"
    done
    mpd_cpus=${mpd_cpus# }
    if [ -z "$mpd_cpus" ]; then
        MEMLAT_REASON="no memory-latency scaling path on $MEMLAT_MACHINE: no devfreq device uses the remote (SCMI memlat) governor ($mpd_config, SCMI vendor protocol@80 node: ${mpd_vendor:-none}) and no CPU node declares interconnects; this needs CONFIG_SCMI_QCOM_MEMLAT_DEVFREQ with a CPUCP protocol@80 node in the device tree, or CPU OPP tables with opp-peak-kBps L3/DDR votes"
        return 2
    fi
    MEMLAT_ICC_DIR=$(interconnect_debugfs_dir 2>/dev/null || true)
    if [ -z "$MEMLAT_ICC_DIR" ]; then
        MEMLAT_REASON="CPU nodes ($mpd_cpus) declare interconnects but /sys/kernel/debug/interconnect/interconnect_summary is not readable, mount debugfs on /sys/kernel/debug (CONFIG_DEBUG_FS) to read their votes"
        return 2
    fi
    MEMLAT_CPU_CONSUMERS=$(interconnect_summary_consumer_peaks "$MEMLAT_ICC_DIR/interconnect_summary" 'cpu[0-9]+' 2>/dev/null |
        awk '{ printf "%s%s", sep, $1; sep = "|" }')
    if [ -z "$MEMLAT_CPU_CONSUMERS" ]; then
        MEMLAT_REASON="CPU nodes ($mpd_cpus) declare interconnects but interconnect_summary has no cpuN request, so CPUFreq does not vote OPP bandwidth, check the CPU OPP tables (opp-peak-kBps) and dmesg for qcom-cpufreq-hw errors"
        return 1
    fi
    MEMLAT_MODE=cpu
    return 0
}

# memlat_policies
# Print "<policy> <load-cpu> <related-cpus>" for every CPUFreq policy with an
# online CPU: the policy name, its first online (affected) CPU, which carries
# the load, and its related CPUs separated by commas. Returns 1 when there is
# no policy.
memlat_policies() {
    mpo_found=1
    for mpo_dir in /sys/devices/system/cpu/cpufreq/policy[0-9]*; do
        [ -r "$mpo_dir/affected_cpus" ] || continue
        mpo_cpu=$(read_first_line "$mpo_dir/affected_cpus")
        mpo_cpu=${mpo_cpu%% *}
        is_unsigned_number "$mpo_cpu" || continue
        mpo_related=$(read_first_line "$mpo_dir/related_cpus" | tr ' ' ',')
        printf '%s %s %s\n' "${mpo_dir##*/}" "$mpo_cpu" "${mpo_related:-$mpo_cpu}"
        mpo_found=0
    done
    return "$mpo_found"
}

# memlat_policy_consumer <related-cpus>
# Print the "cpuN" interconnect consumer of MEMLAT_CPU_CONSUMERS that belongs
# to a policy with the comma-separated <related-cpus>, cpu mode only. Returns
# 1 when the policy has no consumer.
memlat_policy_consumer() {
    for mpc_cpu in $(printf '%s\n' "$1" | tr ',' ' '); do
        case "|$MEMLAT_CPU_CONSUMERS|" in
            *"|cpu$mpc_cpu|"*)
                printf 'cpu%s\n' "$mpc_cpu"
                return 0
                ;;
        esac
    done
    return 1
}

# memlat_sample <phase> <samples-file> [consumer-ere]
# Append one sample of every memlat vote as "<phase> <key> <value> <ms>"
# lines, <ms> from monotonic_ms_now. devfreq mode: key is the devfreq device
# name and value its cur_freq (Hz, or the 1/100 level of ddr-qos). cpu mode:
# "cpuN@<node>" keys carry the peak kBps each consumer matching
# [consumer-ere] (default MEMLAT_CPU_CONSUMERS) votes on a node of its path,
# and "node:<node>" keys the node's aggregated peak. Returns 1 when nothing
# was readable.
memlat_sample() {
    monotonic_ms_now
    if [ "$MEMLAT_MODE" = devfreq ]; then
        ms_any=1
        for ms_dev in $MEMLAT_DEVICES; do
            ms_val=""
            { read -r ms_val <"$ms_dev/cur_freq"; } 2>/dev/null || continue
            case "$ms_val" in
                ''|*[!0-9]*) continue ;;
            esac
            printf '%s %s %s %s\n' "$1" "${ms_dev##*/}" "$ms_val" "$MONOTONIC_MS" >>"$2"
            ms_any=0
        done
        return "$ms_any"
    fi
    ms_want=${3:-$MEMLAT_CPU_CONSUMERS}
    [ -n "$ms_want" ] || return 1
    MS_WANT="^(${ms_want})\$" awk -v phase="$1" -v t="$MONOTONIC_MS" '
        BEGIN {
            want = ENVIRON["MS_WANT"]
        }
        /^[^[:space:]]/ {
            node = ""
            if (NF == 3 && $3 ~ /^[0-9]+$/) {
                node = $1
                node_peak = $3
            }
            next
        }
        node != "" && NF == 4 && $1 ~ want && $4 ~ /^[0-9]+$/ {
            print phase, $1 "@" node, $4, t
            if (!(node in seen)) {
                seen[node] = 1
                print phase, "node:" node, node_peak, t
            }
            found = 1
        }
        END {
            exit !found
        }
    ' "$MEMLAT_ICC_DIR/interconnect_summary" >>"$2" 2>/dev/null
}

# memlat_sample_window <phase> <samples-file> <duration-ms> <interval-ms> [consumer-ere]
# Sample with memlat_sample every <interval-ms> for <duration-ms> of
# monotonic time. Returns 1 when no sample was readable.
memlat_sample_window() {
    monotonic_ms_now
    msw_end=$((MONOTONIC_MS + $3))
    msw_sleep=$(awk -v ms="$4" 'BEGIN { printf "%.3f", ms / 1000 }')
    msw_rc=1
    while :; do
        memlat_sample "$1" "$2" "${5:-}" && msw_rc=0
        monotonic_ms_now
        [ "$MONOTONIC_MS" -lt "$msw_end" ] || break
        sleep "$msw_sleep" 2>/dev/null || sleep 1
    done
    return "$msw_rc"
}

# memlat_key_is_vote <key>
# Return 0 for a key that is one vote of the memlat path (a devfreq device,
# or a "cpuN@<node>" request row), 1 for a derived "node:" aggregate key.
memlat_key_is_vote() {
    case "$1" in
        node:*) return 1 ;;
    esac
    return 0
}

# memlat_scan_kernel_errors <kernel-log> <output-file>
# Save the memlat, SCMI, CPUFreq, devfreq and interconnect error messages and
# the fault blocks whose stack names those paths. Returns 0 when something
# was saved, 1 when the log is clean.
memlat_scan_kernel_errors() {
    grep -E '(scmi-qcom-devfreq-memlat|qcom-cpufreq-hw|arm-scmi|scmi_|devfreq|interconnect|osm-l3|epss-l3|qnoc|icc[-_])[^ ]*[: ]' "$1" 2>/dev/null |
        grep -Ei 'fail|error|timed out|timeout|refused|invalid' >"$2" 2>/dev/null || true
    kernel_log_filter_faults "$1" 'devfreq|scmi|icc_|interconnect|osm_l3|qcom_cpufreq|cpufreq_' >>"$2" 2>/dev/null || true
    [ -s "$2" ]
}

# memlat_log_samples <label> <samples-file> [phase-ere] [max-lines]
# Print the sampled votes to the console so a verdict can be checked from the
# log alone: one "<phase> <key> n=<count> min/median/max=<a>/<b>/<c>" line per
# phase and key, then the raw samples, one "<phase> t=<ms> <key>=<value> ..."
# line per sample time (aggregate "node:" keys only in the summary), bounded
# to [max-lines] (default 150) with a truncation note naming the file; 0
# prints the summary only.
# [phase-ere] (default every phase) selects phases by extended regular
# expression.
memlat_log_samples() {
    [ -s "${2:-}" ] || {
        log_info "[$1] no samples in ${2:-<none>}"
        return 0
    }
    mls_ere=${3:-.}
    mls_out="$2.console"
    MLS_ERE="$mls_ere" awk '
        BEGIN { ere = ENVIRON["MLS_ERE"] }
        $1 ~ ere && NF >= 4 {
            id = $1 " " $2
            if (!(id in n)) order[++m] = id
            v[id, ++n[id]] = $3 + 0
        }
        END {
            for (i = 1; i <= m; i++) {
                id = order[i]
                c = n[id]
                for (a = 1; a <= c; a++) s[a] = v[id, a]
                for (a = 2; a <= c; a++) { x = s[a]; for (b = a - 1; b >= 1 && s[b] > x; b--) s[b + 1] = s[b]; s[b + 1] = x }
                printf "%s n=%d min/median/max=%.0f/%.0f/%.0f\n", id, c, s[1], s[int((c + 1) / 2)], s[c]
            }
        }
    ' "$2" >"$mls_out.summary"
    log_file_with_label "$1 summary" "$mls_out.summary" 400
    MLS_ERE="$mls_ere" awk '
        BEGIN { ere = ENVIRON["MLS_ERE"] }
        $1 ~ ere && NF >= 4 && index($2, "node:") != 1 {
            id = $1 " t=" $4
            if (id != last) {
                if (line != "") print line
                line = id
                last = id
            }
            line = line " " $2 "=" $3
        }
        END { if (line != "") print line }
    ' "$2" >"$mls_out"
    [ "${4:-150}" != 0 ] || return 0
    log_file_with_label "$1 samples" "$mls_out" "${4:-150}"
}

# memlat_log_kernel_errors <kernel-errors-file>
# Print the saved memlat, CPUFreq, devfreq and interconnect errors and fault
# blocks to the console, bounded to 60 lines.
memlat_log_kernel_errors() {
    [ -s "${1:-}" ] || return 0
    log_file_with_label_escaped "kernel errors" "$1" 60
}
