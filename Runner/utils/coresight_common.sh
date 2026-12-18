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

# coresight_find_sink <device> <dev-root> <visited-paths>
# Traverse only output connections, resolving sysfs links. Print first readable
# sink path, return 1 if no connected character-device sink is usable.
coresight_find_sink() (
    cs_node=$(CDPATH='' cd "$1" && pwd -P) || exit 1
    cs_devs=$2
    cs_visited=${3:-}
    case "|$cs_visited|" in
        *"|$cs_node|"*)
            exit 1
            ;;
    esac
    if [ -r "$cs_node/enable_sink" ] && [ -c "$cs_devs/${cs_node##*/}" ]; then
        printf '%s\n' "$cs_node"
        exit 0
    fi
    for cs_link in "$cs_node"/connections/out:* "$cs_node"/out:*; do
        [ -d "$cs_link" ] || continue
        if coresight_find_sink "$cs_link" "$cs_devs" "$cs_visited|$cs_node"; then
            exit 0
        fi
    done
    exit 1
)

# coresight_find_pair <sysfs-root> <dev-root> [source-names]
# Print source|sink|cpu for a schedulable CPU source and connected readable sink.
# Optional space-separated source names restrict the candidates, the default
# is every CoreSight device. Return 4 when no usable route exists. No mutation
# and diagnostics on stderr.
coresight_find_pair() (
    cs_root=$1
    cs_devs=$2
    CS_BASE="$cs_root"
    cs_names=${3:-$(cs_find_sources '')}
    for cs_source_name in $cs_names; do
        cs_candidate_source="$cs_root/$cs_source_name"
        [ -r "$cs_candidate_source/enable_source" ] || continue
        [ -r "$cs_candidate_source/cpu" ] || continue
        cs_cpu=$(cat "$cs_candidate_source/cpu") || exit 1
        is_unsigned_number "$cs_cpu" || exit 1
        taskset -c "$cs_cpu" sh -c 'true' >/dev/null 2>&1 || continue
        cs_candidate_sink=$(coresight_find_sink "$cs_candidate_source" "$cs_devs" "") || continue
        printf '%s|%s|%s\n' "$cs_candidate_source" "$cs_candidate_sink" "$cs_cpu"
        exit 0
    done
    echo "No schedulable CPU trace source connected to a character-device sink" >&2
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

# coresight_capture <sysfs-root> <dev-root> <outdir> [source-names]
# Capture a bounded CPU workload and fresh trace, restoring owned controls.
# Optional source names restrict route selection as in coresight_find_pair.
# Writes route.txt, trace.bin and, when the source exports it, traceid.txt.
# Logs stdout. Return 0/1/4 = PASS/FAIL/SKIP. Active tracing is left untouched.
coresight_capture() (
    cs_root=$1
    cs_devs=$2
    cs_out=$3
    cs_only=${4:-}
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
    cs_pair=$(coresight_find_pair "$cs_root" "$cs_devs" "$cs_only") || exit $?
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
