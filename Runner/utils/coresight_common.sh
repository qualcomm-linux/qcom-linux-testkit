#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# --- Logging helpers ---
CS_BASE="/sys/bus/coresight/devices"
CS_RESET_NODE="/sys/bus/coresight/reset_source_sink"

# Helper for all reset
cs_global_reset() {
    if [ -f "$CS_RESET_NODE" ]; then
        echo 1 > "$CS_RESET_NODE" 2>/dev/null
    else
        for _sink in tmc_etr0 tmc_etf0 coresight-tmc-etr coresight-tmc-etf; do
            if [ -f "$CS_BASE/$_sink/enable_sink" ]; then
                echo 0 > "$CS_BASE/$_sink/enable_sink" 2>/dev/null
            fi
        done
    fi
}

# Helper to find sinks
cs_find_sinks() {
    # shellcheck disable=SC2010
    ls "$CS_BASE" 2>/dev/null | grep -E "tmc.et[fr]|tmc-et[fr]"
}

# coresight_etr_devices <sysfs-root>
# Print each TMC-ETR device directory, identified by the ETR-only
# buf_modes_available attribute. Returns 1 when none is registered.
coresight_etr_devices() {
    cs_etr_found=1
    for cs_etr_mode in "$1"/*/buf_modes_available; do
        [ -e "$cs_etr_mode" ] || continue
        printf '%s\n' "${cs_etr_mode%/buf_modes_available}"
        cs_etr_found=0
    done
    return "$cs_etr_found"
}

# Helper to enable sinks
cs_enable_sink() {
    _sname="$1"
    _spath="$CS_BASE/$_sname"
    if [ ! -f "$_spath/enable_sink" ]; then
        return 1
    fi
    echo 1 > "$_spath/enable_sink"
}

# Helper to disable sink
cs_disable_sink() {
    _sname="$1"
    _spath="$CS_BASE/$_sname"
    if [ -f "$_spath/enable_sink" ]; then
        echo 0 > "$_spath/enable_sink" 2>/dev/null
    fi
}

# Helper to find sources
cs_find_sources() {
    _pattern="${1:-}"
    # shellcheck disable=SC2010
    ls "$CS_BASE" 2>/dev/null | grep "$_pattern"
}

# Helper to check bases
cs_check_base() {
    if [ ! -d "$CS_BASE" ]; then
        log_fail "Coresight sysfs not found: $CS_BASE"
        return 1
    fi
    return 0
}

# coresight_find_sink <device> <dev-root> <visited-paths> [sink]
# Traverse only output connections, resolving sysfs links. Print first readable
# sink path, return 1 if no connected character-device sink is usable. With
# [sink], a resolved sink path, accept only that sink and pass through others,
# such as an ETF acting as a link ahead of an ETR.
coresight_find_sink() (
    cs_node=$(CDPATH='' cd "$1" && pwd -P) || exit 1
    cs_devs=$2
    cs_visited=${3:-}
    cs_want=${4:-}
    case "|$cs_visited|" in
        *"|$cs_node|"*)
            exit 1
            ;;
    esac
    if [ -r "$cs_node/enable_sink" ] && [ -c "$cs_devs/${cs_node##*/}" ] &&
       { [ -z "$cs_want" ] || [ "$cs_node" = "$cs_want" ]; }; then
        printf '%s\n' "$cs_node"
        exit 0
    fi
    for cs_link in "$cs_node"/connections/out:* "$cs_node"/out:*; do
        [ -d "$cs_link" ] || continue
        if coresight_find_sink "$cs_link" "$cs_devs" "$cs_visited|$cs_node" "$cs_want"; then
            exit 0
        fi
    done
    exit 1
)

# coresight_find_pair <sysfs-root> <dev-root> [source-names] [sink]
# Print source|sink|cpu for a schedulable CPU source and connected readable sink.
# Optional space-separated source names restrict the candidates, the default
# is every CoreSight device. With [sink], a sink directory, only routes ending
# at that sink are accepted. Return 4 when no usable route exists. No mutation
# and diagnostics on stderr.
coresight_find_pair() (
    cs_root=$1
    cs_devs=$2
    cs_want=""
    if [ -n "${4:-}" ]; then
        cs_want=$(CDPATH='' cd "$4" && pwd -P) || exit 1
    fi
    CS_BASE="$cs_root"
    cs_names=${3:-$(cs_find_sources '')}
    for cs_source_name in $cs_names; do
        cs_candidate_source="$cs_root/$cs_source_name"
        [ -r "$cs_candidate_source/enable_source" ] || continue
        [ -r "$cs_candidate_source/cpu" ] || continue
        cs_cpu=$(cat "$cs_candidate_source/cpu") || exit 1
        is_unsigned_number "$cs_cpu" || exit 1
        taskset -c "$cs_cpu" sh -c 'true' >/dev/null 2>&1 || continue
        cs_candidate_sink=$(coresight_find_sink "$cs_candidate_source" "$cs_devs" "" "$cs_want") || continue
        printf '%s|%s|%s\n' "$cs_candidate_source" "$cs_candidate_sink" "$cs_cpu"
        exit 0
    done
    if [ -n "$cs_want" ]; then
        echo "No schedulable CPU trace source is connected to ${cs_want##*/}" >&2
    else
        echo "No schedulable CPU trace source connected to a character-device sink" >&2
    fi
    exit 4
)

# coresight_write <attribute> <value>
# Write/read back an enable flag. No stdout, return nonzero on failure.
coresight_write() (
    cs_attribute="$1"
    cs_setting="$2"
    case "$cs_attribute" in
        */enable_sink)
            cs_component=${cs_attribute%/*}
            CS_BASE=${cs_component%/*}
            if [ "$cs_setting" = 1 ]; then
                cs_enable_sink "${cs_component##*/}" || exit 1
            else
                cs_disable_sink "${cs_component##*/}" || exit 1
            fi
            ;;
        *)
            printf '%s\n' "$cs_setting" >"$cs_attribute" || exit 1
            ;;
    esac
    [ "$(cat "$cs_attribute")" = "$cs_setting" ]
)

# coresight_restore
# Restore only source/sink controls owned by this capture, then any cpuidle
# states it held. Return 1 on failure.
coresight_restore() {
    cs_restore_rc=0
    if [ "$cs_source_changed" = 1 ]; then
        coresight_write "$cs_source/enable_source" 0 || cs_restore_rc=1
    fi
    if [ "$cs_sink_changed" = 1 ]; then
        coresight_write "$cs_sink/enable_sink" 0 || cs_restore_rc=1
    fi
    if [ -n "${cs_idle_file:-}" ]; then
        cpuidle_restore "$cs_idle_file" || cs_restore_rc=1
    fi
    return "$cs_restore_rc"
}

# coresight_capture <sysfs-root> <dev-root> <outdir> [source-names] [sink]
# Capture a bounded CPU workload and fresh trace, restoring owned controls.
# Optional source names restrict route selection as in coresight_find_pair,
# and with [sink] the route must end at that sink.
# Writes route.txt, trace.bin and, when the source exports it, traceid.txt.
# Logs stdout. Return 0/1/4 = PASS/FAIL/SKIP. Active tracing is left untouched.
coresight_capture() (
    cs_root=$1
    cs_devs=$2
    cs_out=$3
    cs_only=${4:-}
    cs_target=${5:-}
    for cs_flag in "$cs_root"/*/enable_source "$cs_root"/*/enable_sink; do
        [ -e "$cs_flag" ] || continue
        cs_value=$(cat "$cs_flag") || exit 1
        case "$cs_value" in
            0) ;;
            1)
                echo "Trace component already active: $cs_flag, leave existing tracing untouched"
                exit 4
                ;;
            *)
                echo "Unexpected trace enable value '$cs_value' at $cs_flag"
                exit 1
                ;;
        esac
    done
    cs_pair=$(coresight_find_pair "$cs_root" "$cs_devs" "$cs_only" "$cs_target") || exit $?
    cs_source=${cs_pair%%|*}
    cs_tail=${cs_pair#*|}
    cs_sink=${cs_tail%%|*}
    cs_cpu=${cs_tail##*|}
    cs_source_changed=0
    cs_sink_changed=0
    cs_idle_file=""
    trap 'cs_rc=$?
        trap - 0
        managed_timeout_cancel_bounded 2 || cs_rc=1
        if ! coresight_restore; then
            echo "CoreSight restoration failed, source=$cs_source sink=$cs_sink cpuidle=${cs_idle_file:-none}" >&2
            cs_rc=1
        fi
        exit "$cs_rc"' 0
    trap 'exit 1' HUP INT TERM
    echo "source=$cs_source sink=$cs_sink cpu=$cs_cpu"
    printf '%s\n' "$cs_pair" >"$cs_out/route.txt" || exit 1
    # A power-down idle state can power off the trace unit or its cluster's
    # QDSS logic while tracing, and the CPU PM notifier then refuses idle entry.
    cs_idle_file="$cs_out/cpuidle-restore.txt"
    cpuidle_hold_shallow "$cs_cpu" "$cs_idle_file"
    case $? in
        0) echo "CPU $cs_cpu held out of power-down idle while tracing: $(tr '\n' ';' <"$cs_idle_file")" ;;
        2) echo "CPU $cs_cpu has no cpuidle state deeper than WFI, tracing with default idle" ;;
        *)
            echo "Could not hold CPU $cs_cpu out of power-down idle (needs root and cpuidle sysfs), see $cs_idle_file"
            exit 1
            ;;
    esac
    cs_sink_changed=1
    coresight_write "$cs_sink/enable_sink" 1 || exit 1
    cs_source_changed=1
    coresight_write "$cs_source/enable_source" 1 || exit 1
    # The trace ID read while enabled identifies this source's frames.
    if [ -r "$cs_source/mgmt/trctraceid" ]; then
        cat "$cs_source/mgmt/trctraceid" >"$cs_out/traceid.txt" 2>/dev/null || true
    fi
    # A finite instruction workload avoids leaving CPU burners after signals.
    # shellcheck disable=SC2016
    run_with_managed_timeout 10 "$cs_out" coresight-workload taskset -c "$cs_cpu" sh -c '
        n=0
        while [ "$n" -lt 10000 ]; do
            n=$((n + 1))
        done
    ' || exit 1
    coresight_write "$cs_source/enable_source" 0 || exit 1
    # Reading the stopped source flushes the TMC buffer through its driver.
    run_with_managed_timeout 10 "$cs_out" coresight-read cat "$cs_devs/${cs_sink##*/}" >"$cs_out/trace.bin"
    cs_rc=$?
    [ "$cs_rc" -eq 0 ] || exit 1
    [ -s "$cs_out/trace.bin" ] || exit 1
    echo "Captured $(wc -c <"$cs_out/trace.bin") bytes, raw trace retained at $cs_out/trace.bin"
)

# coresight_frame_id_bytes <trace-file>
# Decode CoreSight formatter frames (16 bytes: ID or data in even bytes, data
# in odd bytes, auxiliary bits in byte 15) and print "<trace-id> <data-bytes>"
# for every non-null trace ID seen. Prints nothing for an empty or unframed
# capture. Uses od and awk only.
coresight_frame_id_bytes() {
    od -An -v -tu1 "$1" 2>/dev/null | awk '
        BEGIN { p2[0] = 1; for (i = 1; i < 8; i++) p2[i] = p2[i - 1] * 2 }
        { for (i = 1; i <= NF; i++) buf[n++] = $i }
        END {
            cur = 0
            for (f = 0; f + 16 <= n; f += 16) {
                aux = buf[f + 15]
                for (i = 0; i < 8; i++) {
                    b = buf[f + 2 * i]
                    abit = int(aux / p2[i]) % 2
                    if (b % 2 == 1) {
                        nid = int(b / 2)
                        if (i < 7) {
                            if (abit) {
                                cnt[cur]++
                                cur = nid
                            } else {
                                cur = nid
                                cnt[cur]++
                            }
                        } else {
                            cur = nid
                        }
                    } else {
                        cnt[cur]++
                        if (i < 7) {
                            cnt[cur]++
                        }
                    }
                }
            }
            for (id in cnt) {
                if (id != 0 && id != 127) {
                    print id, cnt[id]
                }
            }
        }
    '
}

# coresight_frame_stream <trace-file> <trace-id>
# Print the de-formatted data bytes of one trace ID, one decimal byte per line,
# in capture order. The formatter rules match coresight_frame_id_bytes.
coresight_frame_stream() {
    od -An -v -tu1 "$1" 2>/dev/null | awk -v want="$2" '
        BEGIN { p2[0] = 1; for (i = 1; i < 8; i++) p2[i] = p2[i - 1] * 2 }
        { for (i = 1; i <= NF; i++) buf[n++] = $i }
        END {
            cur = 0
            for (f = 0; f + 16 <= n; f += 16) {
                aux = buf[f + 15]
                for (i = 0; i < 8; i++) {
                    b = buf[f + 2 * i]
                    abit = int(aux / p2[i]) % 2
                    if (b % 2 == 1) {
                        nid = int(b / 2)
                        if (i < 7) {
                            if (abit) {
                                if (cur == want) print buf[f + 2 * i + 1]
                                cur = nid
                            } else {
                                cur = nid
                                if (cur == want) print buf[f + 2 * i + 1]
                            }
                        } else {
                            cur = nid
                        }
                    } else if (cur == want) {
                        print b + abit
                        if (i < 7) print buf[f + 2 * i + 1]
                    }
                }
            }
        }
    '
}

# coresight_stream_has_async <byte-stream-file>
# Return 0 when an ETMv4/ETE alignment synchronization packet (eleven 0x00
# bytes followed by 0x80) is present in a de-formatted byte stream.
coresight_stream_has_async() {
    awk '
        $1 == 0 { z++; next }
        $1 == 128 && z >= 11 { found = 1; exit }
        { z = 0 }
        END { exit !found }
    ' "$1"
}

# coresight_source_stream_check <capture-dir>
# Check that a coresight_capture directory holds trace from the enabled source
# itself, not only formatter padding: data for the trace ID saved in
# traceid.txt, containing an ETMv4/ETE alignment synchronization packet.
# Writes trace-ids.txt and source-stream.txt there and prints a one-line
# description. Returns 0 when both hold, 1 otherwise.
coresight_source_stream_check() {
    cssc_dir=$1
    cssc_id_hex=$(cat "$cssc_dir/traceid.txt" 2>/dev/null) || cssc_id_hex=""
    coresight_frame_id_bytes "$cssc_dir/trace.bin" >"$cssc_dir/trace-ids.txt"
    cssc_ids=$(tr '\n' ';' <"$cssc_dir/trace-ids.txt")
    case "$cssc_id_hex" in
        0x[0-9a-fA-F]*|[0-9]*) ;;
        *)
            printf 'the source reported no trace ID through mgmt/trctraceid (trace IDs and bytes in the capture: %s)\n' "${cssc_ids:-none}"
            return 1
            ;;
    esac
    cssc_id=$((cssc_id_hex))
    coresight_frame_stream "$cssc_dir/trace.bin" "$cssc_id" >"$cssc_dir/source-stream.txt"
    cssc_bytes=$(wc -l <"$cssc_dir/source-stream.txt" | tr -d ' ')
    if [ "$cssc_bytes" -eq 0 ]; then
        printf 'no data for the source trace ID %s (trace IDs and bytes in the capture: %s)\n' "$cssc_id_hex" "${cssc_ids:-none}"
        return 1
    fi
    if ! coresight_stream_has_async "$cssc_dir/source-stream.txt"; then
        printf '%s bytes for the source trace ID %s, but no alignment synchronization packet\n' "$cssc_bytes" "$cssc_id_hex"
        return 1
    fi
    printf '%s bytes for the source trace ID %s, with an alignment synchronization packet\n' "$cssc_bytes" "$cssc_id_hex"
}

# Each TPDM integration_test write makes the driver (coresight-tpdm.c) issue
# INTEGRATION_TEST_CYCLE (10) ATB transfers of 32 or 64 bits. The byte floor
# assumes the narrower 32-bit transfer, so a route that delivers the test
# data adds at least this many bytes per write over a control capture.
CORESIGHT_TPDM_TEST_WRITES=5
# shellcheck disable=SC2034 # Read by sourcing runners.
CORESIGHT_TPDM_TEST_BYTES_PER_WRITE=40

# coresight_tpdm_capture <sysfs-root> <dev-root> <tpdm> <sink> <outdir> [writes] [mode]
# Enable an idle sink and TPDM source, write the TPDM integration_test control
# [writes] times (default CORESIGHT_TPDM_TEST_WRITES) to emit test data, stop
# the source and read the sink into <outdir>/trace.bin. [mode] is the value
# written: 1 (default) for 64-bit or 2 for 32-bit ATB transfers, per
# Documentation/ABI/testing/sysfs-bus-coresight-devices-tpdm. With 0 writes
# the capture is a control run holding only what the route emits on its own.
# Restores only the controls it changed. Logs stdout.
# Return 0/1/4 = captured/failed/route busy.
coresight_tpdm_capture() (
    cs_root=$1
    cs_devs=$2
    cs_source=$3
    cs_sink=$4
    cs_out=$5
    cs_writes=${6:-$CORESIGHT_TPDM_TEST_WRITES}
    cs_mode=${7:-1}
    for cs_flag in "$cs_source/enable_source" "$cs_sink/enable_sink"; do
        cs_value=$(cat "$cs_flag" 2>/dev/null) || exit 1
        if [ "$cs_value" != 0 ]; then
            echo "Trace component already active: $cs_flag=$cs_value, leave existing tracing untouched"
            exit 4
        fi
    done
    cs_source_changed=0
    cs_sink_changed=0
    cs_tpdm_rc=0
    trap 'cs_tpdm_rc=$?
        trap - 0
        if ! coresight_restore; then
            echo "CoreSight restoration failed, source=$cs_source sink=$cs_sink" >&2
            cs_tpdm_rc=1
        fi
        exit "$cs_tpdm_rc"' 0
    trap 'exit 1' HUP INT TERM
    echo "source=$cs_source sink=$cs_sink"
    printf '%s|%s\n' "$cs_source" "$cs_sink" >"$cs_out/route.txt" || exit 1
    cs_sink_changed=1
    coresight_write "$cs_sink/enable_sink" 1 || exit 1
    cs_source_changed=1
    coresight_write "$cs_source/enable_source" 1 || exit 1
    if [ -r "$cs_source/traceid" ]; then
        cat "$cs_source/traceid" >"$cs_out/traceid.txt" 2>/dev/null || true
    fi
    echo "integration_test writes: $cs_writes (value $cs_mode)"
    cs_iter=0
    while [ "$cs_iter" -lt "$cs_writes" ]; do
        if ! printf '%s\n' "$cs_mode" >"$cs_source/integration_test" 2>/dev/null; then
            echo "TPDM integration_test write of $cs_mode was rejected by $cs_source"
            exit 1
        fi
        cs_iter=$((cs_iter + 1))
    done
    coresight_write "$cs_source/enable_source" 0 || exit 1
    cs_source_changed=0
    run_with_managed_timeout 10 "$cs_out" coresight-read cat "$cs_devs/${cs_sink##*/}" >"$cs_out/trace.bin" || exit 1
    [ -s "$cs_out/trace.bin" ] || [ "$cs_writes" -eq 0 ] || {
        echo "Sink ${cs_sink##*/} returned no data after $cs_writes TPDM integration_test writes"
        exit 1
    }
    echo "Captured $(wc -c <"$cs_out/trace.bin") bytes, raw trace retained at $cs_out/trace.bin"
)

# coresight_dt_node <device>
# Print the device-tree node directory of the bus device that registered a
# CoreSight device. Return 1 when the device has no device-tree node.
coresight_dt_node() {
    cdn_parent=$(readlink -f "$1/.." 2>/dev/null) || return 1
    [ -e "$cdn_parent/of_node" ] || return 1
    readlink -f "$cdn_parent/of_node" 2>/dev/null
}

# coresight_device_for_dt_node <sysfs-root> <dt-node-dir>
# Print the CoreSight device whose parent bus device was created from the
# given device-tree node. Return 1 when no registered device matches.
coresight_device_for_dt_node() {
    cdfdn_want=$(readlink -f "$2" 2>/dev/null) || return 1
    for cdfdn_dev in "$1"/*; do
        [ -d "$cdfdn_dev" ] || continue
        if [ "$(coresight_dt_node "$cdfdn_dev")" = "$cdfdn_want" ]; then
            printf '%s\n' "$cdfdn_dev"
            return 0
        fi
    done
    return 1
}

# coresight_out_targets <device>
# Print the CoreSight device names connected to the output ports of a device.
coresight_out_targets() {
    for cot_link in "$1"/connections/out:* "$1"/out:*; do
        [ -e "$cot_link" ] || continue
        cot_target=$(readlink -f "$cot_link" 2>/dev/null) || continue
        printf '%s\n' "${cot_target##*/}"
    done
}

# coresight_cpu_sources <sysfs-root> [name-glob]
# Print "<name> <cpu>" for every CPU trace source (ETMv4 or ETE, a source with
# a cpu attribute) whose CPU is online and schedulable, in CPU order. The
# optional glob, for example 'ete*', restricts the names.
coresight_cpu_sources() {
    for ccs_dev in "$1"/${2:-*}; do
        [ -r "$ccs_dev/enable_source" ] || continue
        [ -r "$ccs_dev/cpu" ] || continue
        ccs_cpu=$(cat "$ccs_dev/cpu" 2>/dev/null) || continue
        is_unsigned_number "$ccs_cpu" || continue
        taskset -c "$ccs_cpu" sh -c 'true' >/dev/null 2>&1 || continue
        printf '%s %s\n' "${ccs_dev##*/}" "$ccs_cpu"
    done | sort -k2,2n
}

# coresight_bus_absent_reason
# For a system without a runtime CoreSight bus, print why and return 0 when
# the live device tree has no enabled arm,coresight-* node (the SoC's device
# tree describes no CoreSight, nothing to test), 1 when it has enabled
# CoreSight nodes that the kernel did not register (a defect), 2 when no
# device tree can be inspected.
coresight_bus_absent_reason() {
    if [ ! -d /proc/device-tree ] && [ ! -d /sys/firmware/devicetree/base ]; then
        printf 'No runtime CoreSight bus and no device tree to inspect\n'
        return 2
    fi
    cbar_nodes=$(dt_list_compatible_nodes 'arm,coresight-' fixed 2>/dev/null | awk 'NF' | wc -l | tr -d ' ')
    if [ "${cbar_nodes:-0}" -eq 0 ]; then
        printf 'No runtime CoreSight bus and the live device tree has no enabled arm,coresight-* node, this SoC exposes no CoreSight\n'
        return 0
    fi
    printf 'The live device tree has %s enabled arm,coresight-* nodes but the kernel registered no CoreSight bus, CONFIG_CORESIGHT=%s\n' \
        "$cbar_nodes" "$(kernel_config_state CONFIG_CORESIGHT 2>/dev/null || printf 'unknown')"
    return 1
}

# coresight_source_arch <source-dir>
# Print "ete" or "etmv4" from the source's TRCDEVARCH register (ARCHITECT
# Arm, PRESENT set, ARCHID 0x5a13 for ETE or 0x4a13 for ETMv4), followed by
# the register value. Print "other <value>" for another architecture and
# return 1 when the register cannot be read.
coresight_source_arch() {
    csa_val=$(cat "$1/mgmt/trcdevarch" 2>/dev/null) || return 1
    case "$csa_val" in
        0x*|0X*) ;;
        *) return 1 ;;
    esac
    case $((csa_val & 0xFFF0FFFF)) in
        $((0x47705A13))) printf 'ete %s\n' "$csa_val" ;;
        $((0x47704A13))) printf 'etmv4 %s\n' "$csa_val" ;;
        *) printf 'other %s\n' "$csa_val" ;;
    esac
}

# coresight_source_traceid <source-dir>
# Print the trace ID of an enabled source as a decimal number: mgmt/trctraceid
# for ETMv4/ETE, traceid for STM and other sources. Return 1 when the source
# exports none or it is not a number.
coresight_source_traceid() {
    for cst_attr in "$1/mgmt/trctraceid" "$1/traceid"; do
        [ -r "$cst_attr" ] || continue
        cst_val=$(cat "$cst_attr" 2>/dev/null) || continue
        case "$cst_val" in
            0x[0-9a-fA-F]*|[0-9]*)
                printf '%s\n' "$((cst_val))"
                return 0
                ;;
        esac
    done
    return 1
}

# coresight_stm_device <sysfs-root>
# Print the name of the first CoreSight STM source that has an STM class
# character device (/dev/<name>). Return 1 when none is registered.
coresight_stm_device() {
    for csd_dev in "$1"/stm*; do
        [ -r "$csd_dev/enable_source" ] || continue
        [ -c "/dev/${csd_dev##*/}" ] || continue
        printf '%s\n' "${csd_dev##*/}"
        return 0
    done
    return 1
}

# coresight_stm_prepare <stm-name> <state-file>
# Make /dev/<stm-name> writable by any task. The STM class gives a writer
# the "default" node of the device's STP policy (stm_char_write in
# drivers/hwtracing/stm/core.c), so mount configfs, load the basic STP
# protocol and create a "<stm>:p_basic.testkit" policy with a default node
# when the device has none. Every action is recorded in <state-file> for
# coresight_stm_release. Return 0 ready, 4 when the kernel has no STP policy
# support, 1 on a failed step (reason on stderr).
coresight_stm_prepare() {
    csp_stm=$1
    csp_state=$2
    : >"$csp_state" || return 1
    csp_cfs=/sys/kernel/config
    if ! awk -v m="$csp_cfs" '$2 == m && $3 == "configfs" { f = 1 } END { exit !f }' /proc/mounts 2>/dev/null; then
        if ! mount -t configfs configfs "$csp_cfs" 2>/dev/null; then
            echo "configfs is not mounted at $csp_cfs and could not be mounted" >&2
            return 4
        fi
        printf 'umount %s\n' "$csp_cfs" >>"$csp_state"
    fi
    if [ ! -d "$csp_cfs/stp-policy" ]; then
        echo "$csp_cfs/stp-policy is missing, the kernel lacks STM policy support (CONFIG_STM with CONFIG_CONFIGFS_FS)" >&2
        return 4
    fi
    for csp_pol in "$csp_cfs/stp-policy/$csp_stm".* "$csp_cfs/stp-policy/$csp_stm":*; do
        [ -d "$csp_pol" ] || continue
        [ -d "$csp_pol/default" ] && return 0
        if ! mkdir "$csp_pol/default" 2>/dev/null; then
            echo "Cannot add a default node to the existing STP policy $csp_pol" >&2
            return 1
        fi
        printf 'rmdir %s\n' "$csp_pol/default" >>"$csp_state"
        return 0
    done
    if [ ! -d /sys/module/stm_p_basic ] && modprobe stm_p_basic >/dev/null 2>&1; then
        printf 'modprobe-r stm_p_basic\n' >>"$csp_state"
    fi
    csp_pol="$csp_cfs/stp-policy/$csp_stm:p_basic.testkit"
    if ! mkdir "$csp_pol" 2>/dev/null; then
        echo "Cannot create the STP policy $csp_pol, the basic STP protocol (CONFIG_STM_PROTO_BASIC) is unavailable" >&2
        return 1
    fi
    printf 'rmdir %s\n' "$csp_pol" >>"$csp_state"
    if ! mkdir "$csp_pol/default" 2>/dev/null; then
        echo "Cannot create $csp_pol/default" >&2
        return 1
    fi
    printf 'rmdir %s\n' "$csp_pol/default" >>"$csp_state"
}

# coresight_stm_release <state-file>
# Undo the actions recorded by coresight_stm_prepare, newest first, and empty
# the file. Return 1 when one of them failed.
coresight_stm_release() {
    [ -s "$1" ] || return 0
    csr_rc=0
    csr_list="$1.reverse"
    awk '{ l[NR] = $0 } END { for (i = NR; i > 0; i--) print l[i] }' "$1" >"$csr_list" || return 1
    while read -r csr_op csr_arg; do
        case "$csr_op" in
            rmdir) rmdir "$csr_arg" 2>/dev/null || csr_rc=1 ;;
            umount) umount "$csr_arg" 2>/dev/null || csr_rc=1 ;;
            modprobe-r) modprobe -r "$csr_arg" >/dev/null 2>&1 || csr_rc=1 ;;
        esac
    done <"$csr_list"
    rm -f "$csr_list"
    : >"$1"
    return "$csr_rc"
}

# coresight_sink_capacity <sink-dir>
# Print the trace buffer size of a TMC sink in bytes: an ETR's buffer_size,
# else the TMC RAM size (mgmt/rsz, in 32-bit words). Return 1 when unknown.
coresight_sink_capacity() {
    csc_v=""
    if [ -r "$1/buffer_size" ]; then
        read -r csc_v 2>/dev/null <"$1/buffer_size" || csc_v=""
        case "$csc_v" in
            0x[0-9a-fA-F]*|[1-9]*) printf '%s\n' "$((csc_v))"; return 0 ;;
        esac
    fi
    read -r csc_v 2>/dev/null <"$1/mgmt/rsz" || return 1
    case "$csc_v" in
        0x[0-9a-fA-F]*|[1-9]*) ;;
        *) return 1 ;;
    esac
    [ $((csc_v)) -gt 0 ] || return 1
    printf '%s\n' "$((csc_v * 4))"
}

# coresight_ctcu_prepare <sysfs-root>
# When the device tree has a TMC control unit (qcom,<soc>-ctcu), which filters
# the trace IDs each ETR accepts, but none is registered, load coresight_ctcu
# and set CORESIGHT_CTCU_LOADED=1. Prints one line describing the state.
# ETR-SMMU-Trace-Capture reports a CTCU that is not loaded automatically.
coresight_ctcu_prepare() {
    CORESIGHT_CTCU_LOADED=0
    if ! dt_list_compatible_nodes '(^|[[:space:]])qcom,[a-z0-9]+-ctcu([[:space:]]|$)' regex >/dev/null 2>&1; then
        echo "No TMC control unit in the device tree"
        return 0
    fi
    for ccp_dev in "$1"/ctcu*; do
        if [ -e "$ccp_dev" ]; then
            echo "TMC control unit registered: ${ccp_dev##*/}"
            return 0
        fi
    done
    if modprobe coresight_ctcu >/dev/null 2>&1; then
        CORESIGHT_CTCU_LOADED=1
        echo "Loaded coresight_ctcu, the device tree has a TMC control unit that was not registered automatically"
    else
        echo "The device tree has a TMC control unit but coresight_ctcu could not be loaded, ETR captures can miss trace IDs"
    fi
}

# coresight_ctcu_release
# Unload coresight_ctcu when coresight_ctcu_prepare loaded it.
coresight_ctcu_release() {
    [ "${CORESIGHT_CTCU_LOADED:-0}" = 1 ] || return 0
    CORESIGHT_CTCU_LOADED=0
    modprobe -r coresight_ctcu >/dev/null 2>&1 ||
        log_warn "coresight_ctcu loaded by this test is still in use"
}

# coresight_frame_id_summary <trace-file>
# Decode CoreSight formatter frames in one pass and print
# "<trace-id> <data-bytes> <async>" for every non-null trace ID, where
# <async> is 1 when that ID's de-formatted stream contains an ETMv4/ETE
# alignment synchronization packet (eleven 0x00 bytes then 0x80) and 0
# otherwise. The formatter rules match coresight_frame_id_bytes and
# coresight_frame_stream, so several sources sharing one sink are checked
# without a decode pass per source.
coresight_frame_id_summary() {
    od -An -v -tu1 "$1" 2>/dev/null | awk '
        function emit(id, v) {
            cnt[id]++
            if (v == 0) {
                z[id]++
            } else {
                if (v == 128 && z[id] >= 11) as[id] = 1
                z[id] = 0
            }
        }
        BEGIN { p2[0] = 1; for (i = 1; i < 8; i++) p2[i] = p2[i - 1] * 2 }
        { for (i = 1; i <= NF; i++) buf[n++] = $i }
        END {
            cur = 0
            for (f = 0; f + 16 <= n; f += 16) {
                aux = buf[f + 15]
                for (i = 0; i < 8; i++) {
                    b = buf[f + 2 * i]
                    abit = int(aux / p2[i]) % 2
                    if (b % 2 == 1) {
                        nid = int(b / 2)
                        if (i < 7) {
                            if (abit) {
                                emit(cur, buf[f + 2 * i + 1])
                                cur = nid
                            } else {
                                cur = nid
                                emit(cur, buf[f + 2 * i + 1])
                            }
                        } else {
                            cur = nid
                        }
                    } else {
                        emit(cur, b + abit)
                        if (i < 7) emit(cur, buf[f + 2 * i + 1])
                    }
                }
            }
            for (id in cnt) {
                if (id != 0 && id != 127) print id, cnt[id], as[id] + 0
            }
        }
    '
}

# Known kernel issues that coresight_kernel_faults reports as a warning, not
# as a fault. qualcomm-linux/kernel#1726: tmc_flush_and_stop() waits only
# about 100 us for TMCReady (tmc_wait_for_tmcready, coresight-tmc-core.c), so
# an ETF used as a link in front of an SMMU-backed ETR logs this timeout on
# most path disables, also from the idle task, while the capture still works.
# A TMC that then fails to enable still logs "Failed to enable", a fault.
CORESIGHT_KNOWN_FAULT_REGEX='(^|[] ])coresight tmc_etf[0-9]+: timeout while waiting for TMC to be Ready'
CORESIGHT_KNOWN_FAULT_ISSUE='qualcomm-linux/kernel#1726'

# coresight_kernel_faults <kernel-log> <output-file> [known-file]
# Save CoreSight fault evidence from a kernel log window: fault blocks
# (WARNING, BUG, Oops) whose header or stack names a CoreSight driver, and
# error, failure or timeout messages printed by a CoreSight device. Messages
# are anchored on the device prefix ("coresight <dev>: " or
# "coresight-<driver> <dev>: "), so other drivers and module lists do not
# match. Lines matching CORESIGHT_KNOWN_FAULT_REGEX are never saved as faults;
# they are counted in one warning that names CORESIGHT_KNOWN_FAULT_ISSUE and,
# with [known-file], saved there. Return 0 when fault evidence was found.
coresight_kernel_faults() {
    {
        kernel_log_filter_faults "$1" 'coresight|tmc_|etm4|etm_|ete_|stm_|tpdm|tpda|tnoc|ctcu|funnel|replicator' 2>/dev/null
        grep -E '(^|[] ])coresight(-[a-z0-9-]+)? [^ :]+: .*([Ee]rror|[Ff]ail|[Tt]imeout|[Uu]nable)' "$1" 2>/dev/null |
            grep -vE -- "$CORESIGHT_KNOWN_FAULT_REGEX"
    } >"$2"
    [ -z "${3:-}" ] || { grep -E -- "$CORESIGHT_KNOWN_FAULT_REGEX" "$1" >"$3" 2>/dev/null || : >"$3"; }
    ckf_known=$(grep -cE -- "$CORESIGHT_KNOWN_FAULT_REGEX" "$1" 2>/dev/null) || ckf_known=0
    if [ "$ckf_known" -gt 0 ]; then
        ckf_first=$(grep -E -- "$CORESIGHT_KNOWN_FAULT_REGEX" "$1" 2>/dev/null | head -n 1)
        log_warn "Known kernel issue $CORESIGHT_KNOWN_FAULT_ISSUE, not counted as a test failure: $ckf_known 'timeout while waiting for TMC to be Ready' messages from an ETF, the end of a capture can be truncated; first: $ckf_first${3:+, see $3}"
    fi
    [ -s "$2" ]
}

# coresight_etr_set_buffer <etr-dir> <size> <restore-file>
# Set an ETR buffer_size, written in the %#x form the driver prints. The first
# change of each ETR appends "<etr>|<mode>|<size>" to <restore-file> for
# coresight_etr_restore_buffers. Return 1 when the ETR rejects the size or
# <etr-dir> is not an ETR (no buf_modes_available; an ETF's buffer_size is
# read-only).
coresight_etr_set_buffer() {
    [ -e "$1/buf_modes_available" ] || return 1
    if ! grep -q "^$1|" "$3" 2>/dev/null; then
        printf '%s|%s|%s\n' "$1" "$(cat "$1/buf_mode_preferred" 2>/dev/null)" "$(cat "$1/buffer_size" 2>/dev/null)" >>"$3" || return 1
    fi
    coresight_write "$1/buffer_size" "$(printf '%#x' "$(($2))")"
}

# coresight_etr_restore_buffers <restore-file>
# Restore the buffer mode and size of every ETR recorded in <restore-file>,
# then empty it. Return 1 when one could not be restored.
coresight_etr_restore_buffers() {
    cerb_rc=0
    [ -s "$1" ] || return 0
    while IFS='|' read -r cerb_etr cerb_mode cerb_size; do
        [ -n "$cerb_etr" ] || continue
        if [ -n "$cerb_mode" ] && [ "$(cat "$cerb_etr/buf_mode_preferred" 2>/dev/null)" != "$cerb_mode" ]; then
            coresight_write "$cerb_etr/buf_mode_preferred" "$cerb_mode" || cerb_rc=1
        fi
        coresight_write "$cerb_etr/buffer_size" "$cerb_size" || cerb_rc=1
    done <"$1"
    : >"$1"
    return "$cerb_rc"
}

# coresight_etr_allocated_mode <kernel-log> <etr-name>
# Print the buffer mode name (flat, tmc-sg, catu or resrv) of the last ETR
# buffer <etr-name> allocated in a kernel log window. buf_mode_preferred is
# only tried first: tmc_alloc_etr_buf() (coresight-tmc-etr.c) falls back to
# flat, tmc-sg or catu without an error, and names the mode it used only in
# the dynamic debug message "allocated buffer of size <n>KB in mode <m>",
# where <m> is enum etr_mode. Enable that message with
# kernel_dynamic_debug_enable coresight-tmc-etr.c. Return 1 when the window
# has no allocation message for <etr-name>.
coresight_etr_allocated_mode() {
    awk -v etr="$2" '
        index($0, "coresight " etr ": allocated buffer of size ") {
            m = $0
            sub(/.* in mode /, "", m)
            sub(/[^0-9].*$/, "", m)
            if (m != "") last = m
        }
        END {
            if (last == "") exit 1
            split("flat tmc-sg catu resrv", names, " ")
            name = names[last + 1]
            print (name != "" ? name : "mode-" last)
        }
    ' "$1"
}

# coresight_try_write <attribute> <value> <error-file>
# Write <value> to a sysfs attribute and keep the shell's error text in
# <error-file> (the strerror of the failing errno, for the console log).
# Return 0 when the write was accepted, 1 when the kernel rejected it.
coresight_try_write() {
    ( printf '%s\n' "$2" >"$1" ) 2>"$3"
}

# coresight_tmc_devices <sysfs-root>
# Print each registered TMC device directory (ETB, ETR or ETF), named tmc_*
# by the driver and exporting mgmt/devid (CTI and STM also have a mgmt dir). Return 1 when none exists.
coresight_tmc_devices() {
    ctd_found=1
    for ctd_dev in "$1"/tmc_*/mgmt/devid; do
        [ -e "$ctd_dev" ] || continue
        ctd_dir=${ctd_dev%/mgmt/devid}
        printf '%s\n' "$ctd_dir"
        ctd_found=0
    done
    return "$ctd_found"
}

# coresight_tmc_config_type <tmc-dir>
# Print etb, etr or etf from the CONFIGTYPE field (DEVID bits 7:6) of the TMC
# hardware, as tmc_get_config_type() in coresight-tmc-core.c decodes it.
# Return 1 when mgmt/devid is unreadable or not a hex number.
coresight_tmc_config_type() {
    cct_v=""
    read -r cct_v 2>/dev/null <"$1/mgmt/devid" || return 1
    case "$cct_v" in
        0x[0-9a-fA-F]*) ;;
        *) return 1 ;;
    esac
    case $(( (cct_v >> 6) & 3 )) in
        0) printf 'etb\n' ;;
        1) printf 'etr\n' ;;
        2) printf 'etf\n' ;;
        *) printf 'unknown\n' ;;
    esac
}

# coresight_save_attr <restore-file> <attribute>
# Record "<attribute>|<current value>" once, before the first change, for
# coresight_restore_attrs. Return 1 when the value cannot be read or saved.
coresight_save_attr() {
    ! grep -q "^$2|" "$1" 2>/dev/null || return 0
    csa_v=$(cat "$2" 2>/dev/null) || return 1
    printf '%s|%s\n' "$2" "$csa_v" >>"$1"
}

# coresight_restore_attrs <restore-file>
# Write every saved attribute back in reverse order of recording, then empty
# the file. An attribute that no longer exists counts as already restored.
# Return 1 when one could not be restored (each is logged).
coresight_restore_attrs() {
    cra_rc=0
    [ -s "$1" ] || return 0
    sed '1!G;h;$!d' "$1" >"$1.rev"
    while IFS='|' read -r cra_attr cra_val; do
        [ -n "$cra_attr" ] || continue
        [ -e "$cra_attr" ] || continue
        cra_cur=$(cat "$cra_attr" 2>/dev/null) || cra_cur=""
        # Unchanged value (for example a rejected write): nothing to restore,
        # and read-only-in-practice attributes such as an ETF buffer_size
        # must not be written.
        [ "$cra_cur" != "$cra_val" ] || continue
        case "$cra_attr:$cra_val" in
            */buf_mode_preferred:resrv)
                # Selecting resrv invalidates the reserved crash data
                # (buf_mode_set_resrv), so it is never written back implicitly.
                log_warn "Original $cra_attr was resrv: not restored, writing it would invalidate reserved crash data"
                continue
                ;;
        esac
        if ! coresight_write "$cra_attr" "$cra_val"; then
            log_fail "Could not restore $cra_attr to '$cra_val'"
            cra_rc=1
        fi
    done <"$1.rev"
    rm -f "$1.rev"
    : >"$1"
    return "$cra_rc"
}
