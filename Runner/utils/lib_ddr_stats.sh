#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Helpers for the Qualcomm qcom_stats DDR statistics debugfs interface.
#
# drivers/soc/qcom/qcom_stats.c creates <debugfs>/qcom_stats/ddr_stats for
# qcom,rpmh-stats nodes when the always-on processor publishes the DDR stats
# magic key in message RAM. Each read sends the QMP "ddr freqsync" request
# when the node references an AOSS QMP, so durations are current. Lines are:
#   DDR LPM Stat Name:0x<name>\tcount:<n>\tDuration (ticks):<ticks>
#   DDR Freq <mhz>Mhz:\tCP IDX:<idx>\tcount:<n>\tDuration (ticks):<ticks>
# Frequency entries with a zero count are not printed. Durations are in Arm
# generic timer ticks.

# shellcheck disable=SC2034 # DDR_STATS_* results are read by sourcing runners.
DDR_STATS_REASON=""

# ddr_stats_dt_nodes <output-file>
# List enabled qcom stats DT nodes as "<node-dir>|<compatible>" lines.
# Returns 1 when no node is present.
ddr_stats_dt_nodes() {
    dsdn_list=$(dt_list_compatible_nodes '(^|[[:space:]])qcom,([[:alnum:]]+-)?rpmh?-stats([[:space:]]|$)' regex) || return 1
    : >"$1"
    for dsdn_node in $dsdn_list; do
        printf '%s|%s\n' "$dsdn_node" "$(dt_property_text "$dsdn_node" compatible 2>/dev/null | tr '\n' ' ')" >>"$1"
    done
    [ -s "$1" ]
}

# ddr_stats_layout_has_ddr <compatible-list>
# Return 0 when the driver match data for the compatible exports ddr_stats.
# Only the generic qcom,rpmh-stats layout sets ddr_stats_offset; the
# sdm845 RPMh layout and RPM layouts do not.
ddr_stats_layout_has_ddr() {
    case " $1 " in
        *" qcom,sdm845-rpmh-stats "*) return 1 ;;
        *" qcom,rpmh-stats "*) return 0 ;;
    esac
    return 1
}

# ddr_stats_parse <ddr_stats-file> <normalized-output> <malformed-output>
# Read ddr_stats once and normalize each entry to one line:
#   lpm <name-hex> <count> <duration-ticks>
#   freq <mhz>:<cp-idx> <count> <duration-ticks>
# Lines matching neither format are written to the malformed file.
# Returns: 0 parsed with at least one entry, 1 read failure, 2 malformed or
# empty content. Sets DDR_STATS_REASON on failure.
ddr_stats_parse() {
    DDR_STATS_REASON=""
    dsp_raw="$2.raw"
    if ! cat "$1" >"$dsp_raw" 2>"$2.err"; then
        DDR_STATS_REASON="reading $1 failed: $(head -n 1 "$2.err" 2>/dev/null)"
        return 1
    fi
    awk -v bad="$3" '
        {
            line = $0
            gsub(/\t/, " ", line)
            if (line ~ /^[[:space:]]*$/) {
                next
            }
            if (match(line, /^DDR LPM Stat Name:0x[0-9a-fA-F]+ +count:[0-9]+ +Duration \(ticks\):[0-9]+ *$/)) {
                split(line, w, " ")
                sub(/^Name:/, "", w[4])
                name = w[4]
                sub(/^count:/, "", w[5])
                count = w[5]
                sub(/^\(ticks\):/, "", w[7])
                dur = w[7]
                print "lpm", tolower(name), count, dur
                entries++
                next
            }
            if (match(line, /^DDR Freq [0-9]+Mhz: +CP IDX:[0-9]+ +count:[0-9]+ +Duration \(ticks\):[0-9]+ *$/)) {
                split(line, w, " ")
                mhz = w[3]
                sub(/Mhz:$/, "", mhz)
                cp = w[5]
                sub(/^IDX:/, "", cp)
                count = w[6]
                sub(/^count:/, "", count)
                dur = w[8]
                sub(/^\(ticks\):/, "", dur)
                print "freq", mhz ":" cp, count, dur
                entries++
                next
            }
            print $0 > bad
            badn++
        }
        END {
            if (badn > 0) {
                exit 2
            }
            if (entries == 0) {
                exit 3
            }
        }
    ' "$dsp_raw" >"$2"
    dsp_rc=$?
    case "$dsp_rc" in
        0)
            return 0
            ;;
        2)
            DDR_STATS_REASON="$1 has lines in neither the LPM nor the frequency format, first: $(head -n 1 "$3")"
            return 2
            ;;
        *)
            DDR_STATS_REASON="$1 reported no DDR LPM or frequency entries"
            return 2
            ;;
    esac
}

# ddr_stats_compare <before> <after> <delta-output>
# Compare two normalized snapshots. Every entry of the first snapshot must
# still be present with non-decreasing count and duration. Writes one line per
# entry of the second snapshot: "<type> <key> <count-delta> <duration-delta>".
# Sets DDR_STATS_FREQ_TICKS (sum of frequency duration deltas),
# DDR_STATS_LPM_COUNT (sum of LPM count deltas) and DDR_STATS_REASON.
# Returns 0 when monotonic, 1 when an entry vanished or went backwards.
ddr_stats_compare() {
    DDR_STATS_REASON=""
    DDR_STATS_FREQ_TICKS=0
    DDR_STATS_LPM_COUNT=0
    awk -v out="$3" '
        FNR == NR {
            key = $1 " " $2
            bc[key] = $3
            bd[key] = $4
            next
        }
        {
            key = $1 " " $2
            seen[key] = 1
            pc = (key in bc) ? bc[key] : 0
            pd = (key in bd) ? bd[key] : 0
            dc = $3 - pc
            dd = $4 - pd
            if (dc < 0 || dd < 0) {
                printf "regressed %s count %s->%s duration %s->%s\n", key, pc, $3, pd, $4
                bad = 1
            }
            printf "%s %s %.0f %.0f\n", $1, $2, dc, dd > out
            if ($1 == "freq") {
                ft += dd
            } else {
                lc += dc
            }
        }
        END {
            for (k in bc) {
                if (!(k in seen)) {
                    printf "vanished %s count %s duration %s\n", k, bc[k], bd[k]
                    bad = 1
                }
            }
            printf "totals %.0f %.0f\n", ft, lc
            exit bad
        }
    ' "$1" "$2" >"$3.check"
    dsc_rc=$?
    dsc_totals=$(awk '$1 == "totals" { print $2, $3 }' "$3.check")
    DDR_STATS_FREQ_TICKS=${dsc_totals% *}
    DDR_STATS_LPM_COUNT=${dsc_totals#* }
    if [ "$dsc_rc" -ne 0 ]; then
        DDR_STATS_REASON=$(grep -v '^totals ' "$3.check" | head -n 1)
        return 1
    fi
    return 0
}

# ddr_stats_avg_mhz <delta-file>
# Print the residency-weighted average DDR frequency in MHz of a delta file,
# or nothing when no frequency residency accumulated.
ddr_stats_avg_mhz() {
    awk '
        $1 == "freq" && $4 > 0 {
            split($2, k, ":")
            w += $4
            s += k[1] * $4
        }
        END {
            if (w > 0) {
                printf "%.0f\n", s / w
            }
        }
    ' "$1"
}

# ddr_stats_freq_total <snapshot>
# Print the total frequency residency ticks of a normalized snapshot.
ddr_stats_freq_total() {
    awk '$1 == "freq" { t += $4 } END { printf "%.0f\n", t }' "$1"
}

# ddr_stats_wait_advance <ddr_stats-file> <reference> <output> <timeout-s> <malformed>
# Without a freqsync the always-on processor publishes frequency residency
# when DDR changes frequency. Sample once a second until the total frequency
# residency exceeds that of the <reference> snapshot, leaving the last sample
# in <output>. Sets DDR_STATS_WAITED to the monotonic seconds waited. Returns
# 0 when it advanced, 1 on timeout and 2 when a read fails (DDR_STATS_REASON).
ddr_stats_wait_advance() {
    dswa_ref=$(ddr_stats_freq_total "$2")
    dswa_start=$(get_monotonic_seconds)
    DDR_STATS_WAITED=0
    while :; do
        ddr_stats_parse "$1" "$3" "$5" || return 2
        DDR_STATS_WAITED=$(($(get_monotonic_seconds) - dswa_start))
        [ "$(ddr_stats_freq_total "$3")" -gt "$dswa_ref" ] && return 0
        [ "$DDR_STATS_WAITED" -lt "$4" ] || return 1
        sleep 1
    done
}

# ddr_stats_icc_ddr_votes <output>
# Write "<node> <avg> <peak>" for the DDR (ebi) nodes of the interconnect
# summary to <output>. These aggregated bandwidth votes set the DDR
# frequency. Providers with dynamic node IDs name them "ebi@<provider>". Returns 1 when the summary is unreadable or lists no ebi node,
# with the cause in DDR_STATS_ICC_REASON.
ddr_stats_icc_ddr_votes() {
    DDR_STATS_ICC_REASON=""
    : >"$1"
    if ! dsiv_dir=$(interconnect_debugfs_dir); then
        DDR_STATS_ICC_REASON="interconnect_summary and interconnect_graph are not readable under /sys/kernel/debug/interconnect"
        return 1
    fi
    awk '
        /^[^[:space:]-]/ && $1 ~ /(^|_)ebi([.@_]|$)/ && NF >= 3 {
            print $1, $(NF - 1), $NF
            found = 1
        }
        END {
            exit !found
        }' "$dsiv_dir/interconnect_summary" >"$1" 2>/dev/null && return 0
    dsiv_nodes=$(awk '/^[^[:space:]-]/ && NF >= 3 { n++ } END { print n + 0 }' \
        "$dsiv_dir/interconnect_summary" 2>/dev/null)
    DDR_STATS_ICC_REASON="$dsiv_dir/interconnect_summary lists ${dsiv_nodes:-0} nodes but no ebi node"
    return 1
}

# ddr_stats_vote_note <before-votes> <during-votes>
# Print why no residency was published, from two ddr_stats_icc_ddr_votes
# files taken before and during a memory load. When either file is empty,
# print DDR_STATS_ICC_REASON instead.
ddr_stats_vote_note() {
    if [ ! -s "$1" ] || [ ! -s "$2" ]; then
        [ -n "${DDR_STATS_ICC_REASON:-}" ] || return 0
        printf 'the interconnect DDR vote is unknown: %s\n' "$DDR_STATS_ICC_REASON"
        return 0
    fi
    dsvn_before=$(tr '\n' ' ' <"$1")
    dsvn_during=$(tr '\n' ' ' <"$2")
    if [ "$dsvn_before" = "$dsvn_during" ]; then
        printf 'the interconnect DDR vote (node avg peak, kBps: %s) did not change under the load, so nothing asked DDR to change frequency\n' "${dsvn_before% }"
    else
        printf 'the interconnect DDR vote changed under the load (%s-> %s) but the always-on processor published no residency\n' "$dsvn_before" "${dsvn_during% }"
    fi
}

# ddr_stats_ticks_above <delta-file> <mhz>
# Print the frequency residency ticks of a delta file accumulated at DDR
# frequencies above <mhz>, 0 when there are none.
ddr_stats_ticks_above() {
    awk -v floor="$2" '
        $1 == "freq" && $4 > 0 {
            split($2, k, ":")
            if (k[1] + 0 > floor + 0) {
                t += $4
            }
        }
        END {
            printf "%.0f\n", t
        }
    ' "$1"
}

# ddr_stats_residency_table <delta-file>
# Print "<mhz>MHz=<percent>%" for each frequency with residency in the delta.
ddr_stats_residency_table() {
    awk '
        $1 == "freq" && $4 > 0 {
            split($2, k, ":")
            r[k[1]] += $4
            w += $4
        }
        END {
            for (m in r) {
                printf "%sMHz=%.1f%%\n", m, 100 * r[m] / w
            }
        }
    ' "$1" | sort -t M -k 1,1n | tr '\n' ' '
}

# qcom_sleep_stat_field <stat-file> <Count|Accumulated Duration>
# Print one field of a qcom_stats sleep stats file such as ddr, aosd or cxsd.
qcom_sleep_stat_field() {
    awk -v want="$2" '
        index($0, want ":") == 1 {
            v = substr($0, length(want) + 2)
            gsub(/[[:space:]]/, "", v)
            if (v ~ /^[0-9]+$/) {
                print v
                found = 1
            }
            exit
        }
        END {
            exit !found
        }
    ' "$1" 2>/dev/null
}

# ddr_stats_load_start <seconds> <workers> <dir>
# Start bounded memory bandwidth workers: each copies 16 MiB blocks from
# /dev/zero to /dev/null until a monotonic deadline <seconds> away. PIDs are
# kept in DDR_STATS_LOAD_PIDS, and ddr_stats_load_wait reaps them.
ddr_stats_load_start() {
    DDR_STATS_LOAD_PIDS=""
    DDR_STATS_LOAD_SECONDS=$1
    DDR_STATS_LOAD_DIR=$3
    dsls_i=0
    while [ "$dsls_i" -lt "$2" ]; do
        (
            dsls_end=$(($(get_monotonic_seconds) + $1))
            while [ "$(get_monotonic_seconds)" -lt "$dsls_end" ]; do
                dd if=/dev/zero of=/dev/null bs=16M count=32 2>/dev/null || exit 1
            done
        ) >"$3/load-worker-$dsls_i.log" 2>&1 &
        DDR_STATS_LOAD_PIDS="$DDR_STATS_LOAD_PIDS $!"
        dsls_i=$((dsls_i + 1))
    done
}

# ddr_stats_load_wait
# Wait for the load workers through wait_pids_bounded, at most 30s past the
# load duration, with each "<pid> <status>" in <dir>/load-status.txt.
# Returns 1 when a worker failed or had to be stopped.
ddr_stats_load_wait() {
    [ -n "${DDR_STATS_LOAD_PIDS:-}" ] || return 0
    dslw_rc=0
    # shellcheck disable=SC2086 # One word per PID.
    wait_pids_bounded "$((DDR_STATS_LOAD_SECONDS + 30))" "$DDR_STATS_LOAD_DIR/load-status.txt" \
        $DDR_STATS_LOAD_PIDS || dslw_rc=1
    awk '$2 != 0 { bad = 1 } END { exit bad }' "$DDR_STATS_LOAD_DIR/load-status.txt" || dslw_rc=1
    DDR_STATS_LOAD_PIDS=""
    return "$dslw_rc"
}

# ddr_stats_load_stop
# Stop any remaining load workers, for cleanup callbacks.
ddr_stats_load_stop() {
    for dsls_pid in $DDR_STATS_LOAD_PIDS; do
        kill "$dsls_pid" 2>/dev/null || true
    done
    for dsls_pid in $DDR_STATS_LOAD_PIDS; do
        wait "$dsls_pid" 2>/dev/null || true
    done
    DDR_STATS_LOAD_PIDS=""
}

# ddr_stats_locate <evidence-dir>
# Find the ddr_stats file of the bound qcom_stats device. Loads a modular
# qcom_stats driver when it is not bound (DDR_STATS_MODULE_LOADED=1) and mounts
# debugfs when needed (through debugfs_root_mount_owned). Call
# ddr_stats_release from cleanup. Sets DDR_STATS_FILE, DDR_STATS_DIR,
# DDR_STATS_REASON and DDR_STATS_FREQSYNC (1 when the node has qcom,qmp, so
# every read refreshes the durations, else 0). Without qcom,qmp it sets
# DDR_STATS_QMP_HINT to the device-tree change that would enable freqsync,
# and DDR_STATS_QMP_MISSING=1 when an AOSS QMP node exists that the stats
# node could reference, so stale residency is a fixable DT integration gap.
# Returns: 0 found, 2 not applicable or unavailable prerequisite, including
# firmware that publishes no ddr_stats, 1 failure on applicable hardware.
ddr_stats_locate() {
    DDR_STATS_FILE=""
    DDR_STATS_FREQSYNC=""
    DDR_STATS_QMP_HINT=""
    DDR_STATS_QMP_MISSING=0
    DDR_STATS_DIR=""
    DDR_STATS_REASON=""
    dsl_nodes="$1/qcom-stats-nodes.log"
    if ! ddr_stats_dt_nodes "$dsl_nodes"; then
        DDR_STATS_REASON="No enabled qcom,rpmh-stats or qcom,*rpm-stats node is present in the runtime device tree"
        return 2
    fi
    while IFS='|' read -r dsl_node dsl_compat; do
        log_info "[ddr-stats DT] node=$dsl_node compatible=$dsl_compat"
    done <"$dsl_nodes"
    dsl_node=""
    while IFS='|' read -r dsl_n dsl_compat; do
        if ddr_stats_layout_has_ddr "$dsl_compat"; then
            dsl_node=$dsl_n
            break
        fi
    done <"$dsl_nodes"
    if [ -z "$dsl_node" ]; then
        DDR_STATS_REASON="The qcom stats node layout exports no DDR statistics (only qcom,rpmh-stats does): $(cut -d'|' -f2 "$dsl_nodes" | tr '\n' ' ')"
        return 2
    fi
    if ! dsl_dev=$(find_platform_device_for_dt_node "$dsl_node"); then
        DDR_STATS_REASON="qcom,rpmh-stats node $dsl_node has no platform device"
        return 1
    fi
    dsl_drv=$(platform_device_driver_name "$dsl_dev" || true)
    if [ -z "$dsl_drv" ]; then
        dsl_cfg=$(kernel_config_state CONFIG_QCOM_STATS 2>/dev/null || printf '%s\n' unknown)
        if [ "$dsl_cfg" != y ] && ! is_module_loaded qcom_stats &&
           command -v modprobe >/dev/null 2>&1 && modprobe qcom_stats >/dev/null 2>&1; then
            DDR_STATS_MODULE_LOADED=1
            log_info "Loaded the qcom_stats module for this test"
            dsl_drv=$(platform_device_driver_name "$dsl_dev" || true)
        fi
        if [ -z "$dsl_drv" ]; then
            case "$dsl_cfg" in
                n)
                    DDR_STATS_REASON="CONFIG_QCOM_STATS is disabled although the device tree declares qcom,rpmh-stats; enable CONFIG_QCOM_STATS"
                    ;;
                *)
                    DDR_STATS_REASON="$(basename "$dsl_dev") is not bound to qcom_stats (CONFIG_QCOM_STATS=$dsl_cfg), check the module and the AOSS QMP dependency"
                    ;;
            esac
            return 1
        fi
    fi
    if [ "$dsl_drv" != qcom_stats ]; then
        DDR_STATS_REASON="$(basename "$dsl_dev") is bound to unexpected driver $dsl_drv"
        return 1
    fi
    log_info "[ddr-stats] $(basename "$dsl_dev") is bound to qcom_stats"
    if [ -e "$dsl_node/qcom,qmp" ]; then
        DDR_STATS_FREQSYNC=1
        log_info "[ddr-stats] $dsl_node has qcom,qmp, each read requests a duration freqsync from the always-on processor"
    else
        DDR_STATS_FREQSYNC=0
        dsl_aoss=$(dt_list_compatible_nodes '(^|[[:space:]])qcom,([a-z0-9]+-)?aoss-qmp([[:space:]]|$)' regex 2>/dev/null | head -n 1)
        if [ -n "$dsl_aoss" ]; then
            DDR_STATS_QMP_MISSING=1
            DDR_STATS_QMP_HINT="the stats node ${dsl_node##*/} has no qcom,qmp although AOSS QMP ${dsl_aoss##*/} exists, add qcom,qmp = <&aoss_qmp> to it so each read requests a freqsync"
        else
            DDR_STATS_QMP_HINT="the stats node ${dsl_node##*/} has no qcom,qmp and the device tree has no AOSS QMP node, so reads cannot request a freqsync"
        fi
        log_info "[ddr-stats] $dsl_node has no qcom,qmp, durations are only as fresh as the always-on processor's own updates"
    fi
    if ! debugfs_root_mount_owned; then
        DDR_STATS_REASON="debugfs is not mounted and cannot be mounted on /sys/kernel/debug; CONFIG_DEBUG_FS and root access are needed to read qcom_stats"
        return 2
    fi
    DDR_STATS_DIR="$DEBUGFS_ROOT/qcom_stats"
    if [ ! -d "$DDR_STATS_DIR" ]; then
        DDR_STATS_REASON="qcom_stats is bound but $DDR_STATS_DIR is missing or not readable by uid $(id -u)"
        if [ "$(id -u)" -ne 0 ]; then
            return 2
        fi
        return 1
    fi
    DDR_STATS_FILE="$DDR_STATS_DIR/ddr_stats"
    if [ ! -e "$DDR_STATS_FILE" ]; then
        DDR_STATS_REASON="$DDR_STATS_FILE is missing: the always-on processor firmware does not publish the DDR stats magic key in message RAM"
        return 2
    fi
    return 0
}

# ddr_stats_release
# Undo ddr_stats_locate side effects: unmount an owned debugfs mount and
# unload a qcom_stats module loaded by the test. Returns 1 on failure.
ddr_stats_release() {
    dsr_rc=0
    debugfs_release_owned_mount || dsr_rc=1
    if [ "${DDR_STATS_MODULE_LOADED:-0}" -eq 1 ]; then
        if modprobe -r qcom_stats >/dev/null 2>&1; then
            DDR_STATS_MODULE_LOADED=0
        else
            dsr_rc=1
        fi
    fi
    return "$dsr_rc"
}
