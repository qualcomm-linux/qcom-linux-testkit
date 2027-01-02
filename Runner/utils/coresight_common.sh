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
# Write/read back an enable flag. No stdout, return nonzero on failure. With
# CORESIGHT_WRITE_LOG=1 each write is logged to stderr with its status, the
# kernel's error and the value read back, so a console log shows every step.
coresight_write() (
    cs_attribute="$1"
    cs_setting="$2"
    cs_status=0
    cs_err=""
    case "$cs_attribute" in
        */enable_sink)
            cs_component=${cs_attribute%/*}
            CS_BASE=${cs_component%/*}
            if [ "$cs_setting" = 1 ]; then
                cs_err=$(cs_enable_sink "${cs_component##*/}" 2>&1) || cs_status=1
            else
                cs_err=$(cs_disable_sink "${cs_component##*/}" 2>&1) || cs_status=1
            fi
            ;;
        *)
            cs_err=$( (printf '%s\n' "$cs_setting" >"$cs_attribute") 2>&1) || cs_status=1
            ;;
    esac
    cs_read=$(cat "$cs_attribute" 2>/dev/null) || cs_read=unreadable
    if [ "${CORESIGHT_WRITE_LOG:-0}" = 1 ]; then
        cs_err=$(printf '%s\n' "$cs_err" | sed '$!d; s/.*: //')
        log_info "[sysfs] ${cs_attribute#/sys/bus/coresight/devices/} <- $cs_setting: status $cs_status${cs_err:+ ($cs_err)}, reads back $cs_read" >&2
    fi
    [ "$cs_status" -eq 0 ] && [ "$cs_read" = "$cs_setting" ]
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

# coresight_frame_decode <trace-file> <ids|summary|stream> [trace-id] [max-bytes] [stream-file]
# Decode CoreSight formatter frames (16 bytes: ID or data in even bytes, data
# in odd bytes, auxiliary bits in byte 15) as a stream, one frame at a time,
# so memory stays constant and the time grows linearly with the capture size.
# ids prints "<trace-id> <data-bytes>" and summary prints "<trace-id>
# <data-bytes> <async>" for every non-null trace ID seen, where <async> is 1
# when that ID's de-formatted stream contains an ETMv4/ETE alignment
# synchronization packet (eleven 0x00 bytes then 0x80). stream prints the
# de-formatted data bytes of [trace-id], one decimal byte per line, in
# capture order; with ids or summary, [stream-file] receives that stream.
# With [max-bytes] above 0 only the first [max-bytes] of the capture, in whole
# frames, are decoded. Prints nothing for an empty or unframed capture. Uses
# od and awk only.
coresight_frame_decode() {
    od -An -v -tu1 "$1" 2>/dev/null | awk -v mode="$2" -v want="${3:--1}" -v max="${4:-0}" -v sf="${5:-}" '
        function put(id, v) {
            cnt[id]++
            if (trk) {
                if (v == 0) {
                    z[id]++
                } else {
                    if (v == 128 && z[id] >= 11) as[id] = 1
                    z[id] = 0
                }
            }
            if (id == want) {
                if (mode == "stream") print v
                else if (sf != "") print v > sf
            }
        }
        BEGIN {
            p2[0] = 1
            for (i = 1; i < 8; i++) p2[i] = p2[i - 1] * 2
            trk = (mode == "summary")
            want += 0
            maxf = int(max / 16)
            cur = 0
            k = 0
            nfr = 0
        }
        {
            for (j = 1; j <= NF; j++) {
                fr[k++] = $j
                if (k < 16) continue
                k = 0
                aux = fr[15]
                for (i = 0; i < 8; i++) {
                    b = fr[2 * i]
                    abit = int(aux / p2[i]) % 2
                    if (b % 2 == 1) {
                        nid = int(b / 2)
                        if (i < 7) {
                            if (abit) {
                                put(cur, fr[2 * i + 1])
                                cur = nid
                            } else {
                                cur = nid
                                put(cur, fr[2 * i + 1])
                            }
                        } else {
                            cur = nid
                        }
                    } else {
                        put(cur, b + abit)
                        if (i < 7) put(cur, fr[2 * i + 1])
                    }
                }
                if (maxf > 0 && ++nfr >= maxf) exit
            }
        }
        END {
            if (mode == "stream") exit
            for (id in cnt) {
                if (id == 0 || id == 127) continue
                if (mode == "summary") print id, cnt[id], as[id] + 0
                else print id, cnt[id]
            }
        }
    '
}

# coresight_frame_id_bytes <trace-file>
# Print "<trace-id> <data-bytes>" for every non-null trace ID in a capture of
# CoreSight formatter frames, decoded by coresight_frame_decode.
coresight_frame_id_bytes() {
    coresight_frame_decode "$1" ids
}

# coresight_frame_stream <trace-file> <trace-id>
# Print the de-formatted data bytes of one trace ID, one decimal byte per line,
# in capture order. The formatter rules match coresight_frame_id_bytes.
coresight_frame_stream() {
    coresight_frame_decode "$1" stream "$2"
}

# coresight_frame_tail_summary <trace-file> <max-bytes>
# Print coresight_frame_id_summary lines for the newest whole formatter
# frames of a capture, at most <max-bytes> (0 or less decodes the whole
# capture). Frames are aligned to the start of the capture, so the window
# starts on a 16-byte boundary. <trace-file>.tail is scratch and is removed.
# Return 1 when the window cannot be cut.
coresight_frame_tail_summary() {
    cfts_total=$(wc -c <"$1" 2>/dev/null | tr -d ' ')
    case "$cfts_total" in
        ''|*[!0-9]*) return 1 ;;
    esac
    cfts_skip=0
    if [ "$2" -gt 0 ] && [ "$cfts_total" -gt "$2" ]; then
        cfts_skip=$(((cfts_total - $2 + 15) / 16 * 16))
    fi
    tail -c "$((cfts_total - cfts_skip))" "$1" >"$1.tail" 2>/dev/null || { rm -f "$1.tail"; return 1; }
    coresight_frame_decode "$1.tail" summary
    rm -f "$1.tail"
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

# coresight_source_stream_check <capture-dir> [max-bytes]
# Check that a coresight_capture directory holds trace from the enabled source
# itself, not only formatter padding: data for the trace ID saved in
# traceid.txt, containing an ETMv4/ETE alignment synchronization packet.
# The capture is decoded once. With [max-bytes] above 0 only its first
# [max-bytes] are decoded, which bounds the time for a large buffer. Writes
# trace-ids.txt ("<trace-id> <data-bytes> <async>" per ID) and
# source-stream.txt there and prints a one-line description that starts with
# the source's byte count. Returns 0 when both hold, 1 otherwise.
coresight_source_stream_check() {
    cssc_dir=$1
    cssc_max=${2:-0}
    cssc_id_hex=$(cat "$cssc_dir/traceid.txt" 2>/dev/null) || cssc_id_hex=""
    cssc_total=$(wc -c <"$cssc_dir/trace.bin" 2>/dev/null | tr -d ' ')
    cssc_scope=""
    case "$cssc_max" in
        0x[0-9a-fA-F]*) cssc_max=$((cssc_max)) ;;
        ""|*[!0-9]*) cssc_max=0 ;;
    esac
    if [ "$cssc_max" -gt 0 ] && [ "${cssc_total:-0}" -gt "$cssc_max" ]; then
        cssc_scope=", decoded the first $((cssc_max / 16 * 16)) of $cssc_total bytes"
    fi
    case "$cssc_id_hex" in
        0x[0-9a-fA-F]*|[0-9]*) cssc_id=$((cssc_id_hex)) ;;
        *) cssc_id=-1 ;;
    esac
    : >"$cssc_dir/source-stream.txt"
    coresight_frame_decode "$cssc_dir/trace.bin" summary "$cssc_id" "$cssc_max" "$cssc_dir/source-stream.txt" >"$cssc_dir/trace-ids.txt"
    cssc_ids=$(tr '\n' ';' <"$cssc_dir/trace-ids.txt")
    if [ "$cssc_id" -lt 0 ]; then
        printf 'the source reported no trace ID through mgmt/trctraceid (trace IDs, bytes and sync in the capture: %s%s)\n' "${cssc_ids:-none}" "$cssc_scope"
        return 1
    fi
    cssc_line=$(awk -v id="$cssc_id" '$1 == id' "$cssc_dir/trace-ids.txt")
    cssc_bytes=$(printf '%s\n' "$cssc_line" | awk '{ print $2 + 0 }')
    cssc_async=$(printf '%s\n' "$cssc_line" | awk '{ print $3 + 0 }')
    if [ "$cssc_bytes" -eq 0 ]; then
        printf 'no data for the source trace ID %s (trace IDs, bytes and sync in the capture: %s%s)\n' "$cssc_id_hex" "${cssc_ids:-none}" "$cssc_scope"
        return 1
    fi
    if [ "$cssc_async" -ne 1 ]; then
        printf '%s bytes for the source trace ID %s, but no alignment synchronization packet%s\n' "$cssc_bytes" "$cssc_id_hex" "$cssc_scope"
        return 1
    fi
    printf '%s bytes for the source trace ID %s, with an alignment synchronization packet%s\n' "$cssc_bytes" "$cssc_id_hex" "$cssc_scope"
}

# coresight_source_window_check <capture-dir> <window-bytes>
# Bounded coresight_source_stream_check for a large buffer: the oldest
# <window-bytes> of the capture and, when the capture is larger, its newest
# <window-bytes> must both hold data for the source's trace ID with an
# alignment synchronization packet. <window-bytes> 0 decodes the whole
# capture once. Writes trace-ids.txt and, for the newest window,
# trace-ids-newest.txt in <capture-dir>. Prints a one-line description that
# starts with the oldest window's source byte count. Returns 0 when every
# decoded window holds, 1 otherwise.
coresight_source_window_check() {
    cswc_dir=$1
    case "$2" in
        0x[0-9a-fA-F]*) cswc_win=$(($2)) ;;
        ""|*[!0-9]*) cswc_win=0 ;;
        *) cswc_win=$2 ;;
    esac
    if ! cswc_old=$(coresight_source_stream_check "$cswc_dir" "$cswc_win"); then
        printf '%s\n' "$cswc_old"
        return 1
    fi
    cswc_total=$(wc -c <"$cswc_dir/trace.bin" 2>/dev/null | tr -d ' ')
    if [ "$cswc_win" -le 0 ] || [ "${cswc_total:-0}" -le "$cswc_win" ]; then
        printf '%s\n' "$cswc_old"
        return 0
    fi
    if ! coresight_frame_tail_summary "$cswc_dir/trace.bin" "$cswc_win" >"$cswc_dir/trace-ids-newest.txt"; then
        printf '%s; the newest %s bytes could not be cut from the %s-byte capture\n' "$cswc_old" "$cswc_win" "$cswc_total"
        return 1
    fi
    cswc_id_hex=$(cat "$cswc_dir/traceid.txt" 2>/dev/null)
    cswc_line=$(awk -v id="$((cswc_id_hex))" '$1 == id' "$cswc_dir/trace-ids-newest.txt")
    cswc_bytes=$(printf '%s\n' "$cswc_line" | awk '{ print $2 + 0 }')
    cswc_async=$(printf '%s\n' "$cswc_line" | awk '{ print $3 + 0 }')
    if [ "$cswc_bytes" -eq 0 ] || [ "$cswc_async" -ne 1 ]; then
        printf '%s; but the newest %s bytes hold %s bytes for the source trace ID %s with async=%s (trace IDs, bytes and sync there: %s)\n' \
            "$cswc_old" "$cswc_win" "$cswc_bytes" "$cswc_id_hex" "$cswc_async" "$(tr '\n' ';' <"$cswc_dir/trace-ids-newest.txt")"
        return 1
    fi
    printf '%s; newest %s bytes: %s bytes for the source trace ID %s, with an alignment synchronization packet\n' \
        "$cswc_old" "$cswc_win" "$cswc_bytes" "$cswc_id_hex"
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

# coresight_tpdm_grown_id <sysfs-root> <dev-root> <tpdm-dir> <sink-dir> <outdir> <min-bytes>
# Find the trace ID that carries a TPDM's integration-test data through
# <sink-dir> on a route that does not export it, such as one through a TPDA.
# A control capture with no integration_test writes goes to
# <outdir>/control, then test captures with value 1 (64-bit) and, when that
# delivers nothing, value 2 (32-bit) go to <outdir>/value<N>. The test data
# is the one trace ID that grew by at least <min-bytes> over the control.
# Print "<value> <id> <test-bytes> <control-bytes>". Capture logs and the
# per-value result are kept in <outdir>. Return 0 when exactly one ID grew,
# 3 when none or several did (summary in <outdir>/tried.txt), 4 when the
# route is busy and 1 when a capture failed (reason in <outdir>/reason.txt).
coresight_tpdm_grown_id() {
    ctgi_out=$5
    mkdir -p "$ctgi_out/control" || return 1
    : >"$ctgi_out/tried.txt"
    coresight_tpdm_capture "$1" "$2" "$3" "$4" "$ctgi_out/control" 0 >"$ctgi_out/control.log" 2>&1
    ctgi_rc=$?
    case "$ctgi_rc" in
        0) ;;
        4) return 4 ;;
        *)
            printf 'control capture through %s failed: %s\n' "${4##*/}" "$(tail -n 1 "$ctgi_out/control.log")" >"$ctgi_out/reason.txt"
            return 1
            ;;
    esac
    coresight_frame_id_bytes "$ctgi_out/control/trace.bin" >"$ctgi_out/control/trace-ids.txt"
    for ctgi_mode in 1 2; do
        ctgi_dir="$ctgi_out/value$ctgi_mode"
        mkdir -p "$ctgi_dir" || return 1
        if ! coresight_tpdm_capture "$1" "$2" "$3" "$4" "$ctgi_dir" "" "$ctgi_mode" >"$ctgi_dir/capture.log" 2>&1; then
            printf 'integration_test=%s capture through %s failed: %s\n' "$ctgi_mode" "${4##*/}" "$(tail -n 1 "$ctgi_dir/capture.log")" >"$ctgi_out/reason.txt"
            return 1
        fi
        coresight_frame_id_bytes "$ctgi_dir/trace.bin" >"$ctgi_dir/trace-ids.txt"
        coresight_grown_ids "$ctgi_out/control/trace-ids.txt" "$ctgi_dir/trace-ids.txt" "$6" >"$ctgi_dir/grown-ids.txt"
        ctgi_n=$(awk 'END { print NR }' "$ctgi_dir/grown-ids.txt")
        if [ "$ctgi_n" -eq 1 ]; then
            read -r ctgi_id ctgi_test ctgi_ctl <"$ctgi_dir/grown-ids.txt"
            printf '%s %s %s %s\n' "$ctgi_mode" "$ctgi_id" "$ctgi_test" "$ctgi_ctl"
            return 0
        fi
        printf 'integration_test=%s: %s IDs grew (IDs seen: %s; control: %s)\n' "$ctgi_mode" "$ctgi_n" \
            "$(tr '\n' ';' <"$ctgi_dir/trace-ids.txt")" "$(tr '\n' ';' <"$ctgi_out/control/trace-ids.txt")" \
            >>"$ctgi_out/tried.txt"
    done
    return 3
}

# coresight_module_load <module> <config-symbol> <reason-file>
# Load a CoreSight driver module that is built as a module (or whose build
# is unknown) and not loaded yet, so devices it drives register on the bus,
# through kernel_module_ensure_loaded. Modules this call loaded are appended
# to CORESIGHT_LOADED_MODULES for coresight_module_unload, so call it in the
# current shell, not in a command substitution. A module already present in
# /sys/module is left alone. Writes the reason to <reason-file> when loading
# fails and empties it otherwise. Return 0 when the module is loaded, built
# in or already present, 1 otherwise.
coresight_module_load() {
    : >"$3"
    cml_sys=$(printf '%s' "$1" | tr '-' '_')
    [ ! -d "/sys/module/$cml_sys" ] || return 0
    cml_cfg=$(kernel_config_state "$2" 2>/dev/null || printf 'unknown\n')
    if ! kernel_module_ensure_loaded "$1" "$cml_cfg" "$3.modprobe"; then
        printf '%s (%s=%s)\n' "${KERNEL_MODULE_REASON:-loading $1 failed}" "$2" "$cml_cfg" >"$3"
        rm -f "$3.modprobe"
        return 1
    fi
    rm -f "$3.modprobe"
    [ "$KERNEL_MODULE_LOADED" != 1 ] || CORESIGHT_LOADED_MODULES="${CORESIGHT_LOADED_MODULES:-} $1"
    return 0
}

# coresight_module_unload
# Unload the modules coresight_module_load loaded, newest first. Return 1
# when one is still in use.
coresight_module_unload() {
    cmu_rc=0
    cmu_rev=""
    for cmu_m in ${CORESIGHT_LOADED_MODULES:-}; do
        cmu_rev="$cmu_m $cmu_rev"
    done
    CORESIGHT_LOADED_MODULES=""
    for cmu_m in $cmu_rev; do
        modprobe -r "$cmu_m" >/dev/null 2>&1 || cmu_rc=1
    done
    return "$cmu_rc"
}

# coresight_log_tpdm_grown <label> <outdir>
# Log the evidence of a coresight_tpdm_grown_id run: each capture's log,
# its byte count per trace ID, a bounded hexdump of each test capture, the
# grown IDs and the failure summary.
coresight_log_tpdm_grown() {
    for cltg_run in control value1 value2; do
        cltg_dir="$2/$cltg_run"
        [ -d "$cltg_dir" ] || continue
        cltg_log="$cltg_dir/capture.log"
        [ "$cltg_run" != control ] || cltg_log="$2/control.log"
        log_file_with_label "$1 $cltg_run" "$cltg_log" 20
        [ ! -f "$cltg_dir/trace-ids.txt" ] || coresight_log_ids "$1 $cltg_run ids (id bytes)" "$cltg_dir/trace-ids.txt"
        if [ "$cltg_run" != control ] && [ -f "$cltg_dir/trace.bin" ]; then
            coresight_log_hex "$1 $cltg_run trace" "$cltg_dir/trace.bin" 64
        fi
        [ ! -s "$cltg_dir/grown-ids.txt" ] || log_file_with_label "$1 $cltg_run grown (id test control)" "$cltg_dir/grown-ids.txt" 8
    done
    [ ! -s "$2/tried.txt" ] || log_file_with_label "$1 tried" "$2/tried.txt" 4
    [ ! -s "$2/reason.txt" ] || log_file_with_label "$1 reason" "$2/reason.txt" 4
}

# coresight_in_port <device-dir> <source-name>
# Print the input port number of <device-dir> that <source-name> feeds,
# from its connections/in:<port> links. Return 1 when none points to it.
coresight_in_port() {
    for cip_link in "$1"/connections/in:* "$1"/in:*; do
        [ -e "$cip_link" ] || continue
        cip_target=$(readlink -f "$cip_link" 2>/dev/null) || continue
        if [ "${cip_target##*/}" = "$2" ]; then
            printf '%s\n' "${cip_link##*:}"
            return 0
        fi
    done
    return 1
}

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

# coresight_route_traceid <sysfs-root> <device-name>
# Print the trace ID that tags data leaving a TraceNoC: its own traceid, or
# for an interconnect TNOC without one, the traceid of the nearest
# downstream TraceNoC. A TPDA re-tags data without exporting its ID, so the
# search stops there. Return 1 when the ID is not known.
coresight_route_traceid() {
    crt_root=$1
    crt_frontier=$2
    crt_depth=0
    while [ -n "$crt_frontier" ] && [ "$crt_depth" -lt 8 ]; do
        crt_next=""
        for crt_dev in $crt_frontier; do
            if [ -r "$crt_root/$crt_dev/traceid" ]; then
                cat "$crt_root/$crt_dev/traceid" 2>/dev/null && return 0
            fi
            case "$crt_dev" in
                tpda*) continue ;;
            esac
            crt_next="$crt_next $(coresight_out_targets "$crt_root/$crt_dev" | tr '\n' ' ')"
        done
        crt_frontier=$crt_next
        crt_depth=$((crt_depth + 1))
    done
    return 1
}

# coresight_id_bytes <trace-ids-file> <id>
# Print the data byte count recorded for one decimal trace ID in a
# coresight_frame_id_bytes or coresight_frame_id_summary file, 0 when absent.
coresight_id_bytes() {
    awk -v id="$2" '$1 == id { n = $2 } END { print n + 0 }' "$1"
}

# coresight_grown_ids <control-ids> <test-ids> <min-bytes>
# Print "<id> <test-bytes> <control-bytes>" for every trace ID whose data grew
# by at least <min-bytes> from the control capture to the test capture.
coresight_grown_ids() {
    awk -v min="$3" '
        FILENAME == ARGV[1] { ctl[$1] = $2; next }
        $2 - ctl[$1] >= min { print $1, $2, ctl[$1] + 0 }
    ' "$1" "$2"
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

# coresight_component_absent_reason <compatible> <registered-glob> <component> <config-option> <log-mark> <evidence-dir>
# For a CoreSight component a test needs but found no usable instance of,
# print why. The registered devices are counted from <registered-glob> (for
# example "$CS_ROOT/stm*"). Return 0 when the live device tree has no enabled
# node with the exact <compatible> (the hardware is absent) or the kernel is
# built with <config-option> not set or absent from a readable kernel config
# (the image does not ship the driver): a SKIP. Return 1 when the tree has more enabled nodes than the kernel
# registered devices: a probe, module or driver defect, a FAIL, printed with
# the option state and the kernel's probe error (kernel_log_probe_error,
# logs saved under <evidence-dir>). Return 2 when every declared node is
# registered and the registered devices lack what the test needs.
coresight_component_absent_reason() {
    ccar_reg=0
    for ccar_dev in $2; do
        [ -e "$ccar_dev" ] && ccar_reg=$((ccar_reg + 1))
    done
    ccar_nodes=$(dt_list_compatible_nodes "(^|[[:space:]])$1([[:space:]]|\$)" regex 2>/dev/null | awk 'NF')
    ccar_count=$(printf '%s\n' "$ccar_nodes" | awk 'NF' | wc -l | tr -d ' ')
    if [ "${ccar_count:-0}" -eq 0 ]; then
        printf 'The live device tree has no enabled %s node, this board has no %s\n' "$1" "$3"
        return 0
    fi
    # An option whose dependency is off is absent from a readable config.
    if ccar_cfg=$(kernel_config_state "$4" 2>/dev/null); then
        :
    elif kernel_config_source >/dev/null 2>&1; then
        ccar_cfg=absent
    else
        ccar_cfg=unknown
    fi
    if [ "$ccar_cfg" = n ] || [ "$ccar_cfg" = absent ]; then
        printf 'The kernel is built without %s (%s in its config), so the %s enabled %s node(s) have no driver\n' "$4" "$ccar_cfg" "$ccar_count" "$1"
        return 0
    fi
    if [ "$ccar_reg" -lt "$ccar_count" ]; then
        ccar_drv=${1#*,}
        ccar_err=$(kernel_log_probe_error "$5" "$ccar_drv|coresight ${ccar_drv#coresight-}" "$6" 2>/dev/null) ||
            ccar_err="no probe error in the kernel log"
        printf 'The live device tree has %s enabled %s node(s) (%s) but the kernel registered %s %s device(s), %s=%s; kernel: %s\n' \
            "$ccar_count" "$1" "$(printf '%s\n' "$ccar_nodes" | sed 's#.*/##' | tr '\n' ' ' | sed 's/ $//')" \
            "$ccar_reg" "$3" "$4" "$ccar_cfg" "$ccar_err"
        return 1
    fi
    printf 'All %s enabled %s node(s) are registered as %s devices\n' "$ccar_count" "$1" "$3"
    return 2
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

# coresight_stm_write <dev-node> <count> <output-file> [stm-sysfs-dir]
# Write <count> fixed 32-byte messages to an STM class device through one
# open file, as a logging client does, then write two more messages with
# one open each. Saves the total bytes written as the first line of
# <output-file>; a rejected reopened write adds "reopen: <error>" as the
# second line, with the STM's enable_source value when [stm-sysfs-dir] is
# given. Return 1 when a write through the held file is rejected, naming
# the message number and the error in <output-file>.
coresight_stm_write() (
    csw_err="$3.err"
    if ! exec 3>"$1"; then
        printf 'failed to open %s\n' "$1" >"$3"
        exit 1
    fi
    csw_n=0
    while [ "$csw_n" -lt "$2" ]; do
        csw_n=$((csw_n + 1))
        if ! printf 'testkit-stm-message-%011d\n' "$csw_n" 2>"$csw_err" >&3; then
            printf 'failed at message %s: %s\n' "$csw_n" "$(tr '\n' ' ' <"$csw_err")" >"$3"
            exit 1
        fi
    done
    exec 3>&-
    csw_bytes=$((csw_n * 32))
    csw_note=""
    for csw_r in 1 2; do
        if printf 'testkit-stm-reopen-%012d\n' "$csw_r" 2>"$csw_err" >"$1"; then
            csw_bytes=$((csw_bytes + 32))
        else
            csw_note="reopen: write $csw_r through a new open failed: $(tr '\n' ' ' <"$csw_err")"
            [ -z "${4:-}" ] || csw_note="$csw_note; ${4##*/}/enable_source now reads $(cat "$4/enable_source" 2>/dev/null || printf 'unreadable')"
            break
        fi
    done
    rm -f "$csw_err"
    printf '%s\n' "$csw_bytes" >"$3"
    [ -z "$csw_note" ] || printf '%s\n' "$csw_note" >>"$3"
)

# coresight_active_sink_for <device-dir> <active-sinks> [depth]
# Print the sink the kernel selects for a sysfs session of <device-dir> while
# the space-separated sink names in <active-sinks> are enabled: the first
# enabled sink found depth-first along the output connections in port order,
# as coresight_find_activated_sysfs_sink does. Return 1 when none is reachable.
coresight_active_sink_for() (
    cas_dev=$(CDPATH='' cd "$1" && pwd -P) || exit 1
    case " $2 " in
        *" ${cas_dev##*/} "*)
            printf '%s\n' "${cas_dev##*/}"
            exit 0
            ;;
    esac
    cas_depth=${3:-0}
    [ "$cas_depth" -lt 16 ] || exit 1
    cas_links=$(for cas_l in "$cas_dev"/connections/out:* "$cas_dev"/out:*; do
                    [ -e "$cas_l" ] && printf '%s\t%s\n' "${cas_l##*out:}" "$cas_l"
                done | sort -n | cut -f2-)
    for cas_link in $cas_links; do
        coresight_active_sink_for "$cas_link" "$2" $((cas_depth + 1)) && exit 0
    done
    exit 1
)

# coresight_multi_capture <sysfs-root> <dev-root> <outdir> <sinks> <sources> [workload-loops] [stm-messages]
# Trace several sources at once. Every listed sink and source must be idle.
# Enables the space-separated sink directories <sinks>, then every source
# named in <sources>, holding each CPU source's CPU out of power-down idle,
# and saves "<name> <trace-id> <cpu|->" per source to <outdir>/sources.txt.
# It then starts, at the same time, one finite workload of [workload-loops]
# (default 20000) shell iterations pinned to each CPU source's CPU and, for
# an STM source, [stm-messages] (default 200) writes to its STM device, and
# waits for every worker. The worker window is saved to <outdir>/window.txt
# as "<start-ns> <end-ns> <start-uptime> <end-uptime>" for clock_ns_interval. Sources are disabled and each sink is read to
# <outdir>/<sink-name>.bin. Owned controls are restored on every exit.
# Logs stdout. Return 0 captured, 1 failed, 4 when a component is busy.
coresight_multi_capture() (
    cm_root=$1
    cm_devs=$2
    cm_out=$3
    cm_sinks=$4
    cm_sources=$5
    cm_loops=${6:-20000}
    cm_msgs=${7:-200}
    for cm_s in $cm_sinks; do
        if [ "$(cat "$cm_s/enable_sink" 2>/dev/null)" != 0 ]; then
            echo "Sink ${cm_s##*/} is not idle, leave existing tracing untouched"
            exit 4
        fi
    done
    for cm_n in $cm_sources; do
        if [ "$(cat "$cm_root/$cm_n/enable_source" 2>/dev/null)" != 0 ]; then
            echo "Source $cm_n is not idle, leave existing tracing untouched"
            exit 4
        fi
    done
    cm_owned=""
    cm_sinks_on=""
    cm_idle=""
    cm_f=""
    cm_rc=0
    trap 'cm_rc=$?
        trap - 0
        for cm_n in $cm_owned; do
            coresight_write "$cm_root/$cm_n/enable_source" 0 || { echo "Could not disable $cm_n" >&2; cm_rc=1; }
        done
        for cm_s in $cm_sinks_on; do
            coresight_write "$cm_s/enable_sink" 0 || { echo "Could not disable ${cm_s##*/}" >&2; cm_rc=1; }
        done
        for cm_f in $cm_idle; do
            cpuidle_restore "$cm_f" || { echo "Could not restore cpuidle from $cm_f" >&2; cm_rc=1; }
        done
        exit "$cm_rc"' 0
    trap 'exit 1' HUP INT TERM
    : >"$cm_out/sources.txt" || exit 1
    for cm_s in $cm_sinks; do
        cm_sinks_on="$cm_s $cm_sinks_on"
        if ! coresight_write "$cm_s/enable_sink" 1; then
            echo "Cannot enable sink ${cm_s##*/}"
            exit 1
        fi
    done
    cm_stm=""
    for cm_n in $cm_sources; do
        cm_cpu=-
        if [ -r "$cm_root/$cm_n/cpu" ]; then
            cm_cpu=$(cat "$cm_root/$cm_n/cpu") || exit 1
            cpuidle_hold_shallow "$cm_cpu" "$cm_out/cpuidle-$cm_n.txt"
            case $? in
                0|2) cm_idle="$cm_idle $cm_out/cpuidle-$cm_n.txt" ;;
                *)
                    echo "Could not hold CPU $cm_cpu out of power-down idle for $cm_n"
                    exit 1
                    ;;
            esac
        elif [ -c "/dev/$cm_n" ]; then
            cm_stm=$cm_n
        fi
        cm_owned="$cm_n $cm_owned"
        if ! coresight_write "$cm_root/$cm_n/enable_source" 1; then
            echo "Cannot enable source $cm_n"
            exit 1
        fi
        cm_id=$(coresight_source_traceid "$cm_root/$cm_n") || cm_id=-
        printf '%s %s %s\n' "$cm_n" "$cm_id" "$cm_cpu" >>"$cm_out/sources.txt"
    done
    echo "Tracing $(tr '\n' ';' <"$cm_out/sources.txt") into$(for cm_s in $cm_sinks; do printf ' %s' "${cm_s##*/}"; done)"
    cm_pids=""
    read -r cm_u0 _ </proc/uptime || cm_u0=""
    cm_c0=$(get_clock_ns) || cm_c0=""
    while read -r cm_n cm_id cm_cpu; do
        [ "$cm_cpu" = - ] && continue
        # shellcheck disable=SC2016 # Expanded by the pinned shell.
        taskset -c "$cm_cpu" sh -c 'n=0; while [ "$n" -lt "$1" ]; do n=$((n + 1)); done' sh "$cm_loops" &
        cm_pids="$cm_pids $!"
    done <"$cm_out/sources.txt"
    if [ -n "$cm_stm" ]; then
        coresight_stm_write "/dev/$cm_stm" "$cm_msgs" "$cm_out/stm-written.txt" "$cm_root/$cm_stm" &
        cm_pids="$cm_pids $!"
    fi
    # shellcheck disable=SC2086 # PID list.
    if ! wait_pids_bounded 120 "$cm_out/workers.txt" $cm_pids; then
        echo "A trace workload did not finish within 120 s, see $cm_out/workers.txt"
        exit 1
    fi
    if awk '$2 != 0 { bad = 1 } END { exit !bad }' "$cm_out/workers.txt"; then
        echo "A trace workload failed (pid status: $(tr '\n' ';' <"$cm_out/workers.txt")) $(cat "$cm_out/stm-written.txt" 2>/dev/null)"
        exit 1
    fi
    cm_c1=$(get_clock_ns) || cm_c1=""
    read -r cm_u1 _ </proc/uptime || cm_u1=""
    printf '%s %s %s %s\n' "$cm_c0" "$cm_c1" "$cm_u0" "$cm_u1" >"$cm_out/window.txt" || exit 1
    for cm_n in $cm_owned; do
        if ! coresight_write "$cm_root/$cm_n/enable_source" 0; then
            echo "Cannot disable source $cm_n"
            exit 1
        fi
    done
    cm_owned=""
    for cm_s in $cm_sinks; do
        if ! run_with_managed_timeout 30 "$cm_out" coresight-read cat "$cm_devs/${cm_s##*/}" >"$cm_out/${cm_s##*/}.bin"; then
            echo "Reading sink ${cm_s##*/} failed"
            exit 1
        fi
        echo "Read $(wc -c <"$cm_out/${cm_s##*/}.bin" | tr -d ' ') bytes from ${cm_s##*/}"
    done
)

# coresight_tmc_full <sink-dir>
# Return 0 when the TMC status register (mgmt/sts) reports the trace buffer
# full, that is the write pointer has wrapped, 1 when it does not, 2 when the
# register is unreadable.
coresight_tmc_full() {
    ctf_sts=""
    read -r ctf_sts 2>/dev/null <"$1/mgmt/sts" || return 2
    case "$ctf_sts" in
        0x[0-9a-fA-F]*|[0-9]*) ;;
        *) return 2 ;;
    esac
    [ $((ctf_sts & 1)) -eq 1 ]
}

# coresight_log_environment
# Log the kernel release, board and SoC identity, OS build and CoreSight
# kernel configuration at the start of a run.
coresight_log_environment() {
    log_info "[env] kernel $(uname -r 2>/dev/null || printf 'unknown')"
    cle_model=$( (tr -d '\000' </proc/device-tree/model) 2>/dev/null) || cle_model=unknown
    log_info "[env] board $cle_model"
    log_soc_info
    cle_os=$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | tr -d '"')
    log_info "[env] os ${cle_os:-unknown}"
    cle_cfg=""
    for cle_sym in CORESIGHT CORESIGHT_LINK_AND_SINK_TMC CORESIGHT_STM CORESIGHT_SOURCE_ETM4X CORESIGHT_TPDM CORESIGHT_TPDA CORESIGHT_TNOC CORESIGHT_CTCU; do
        cle_cfg="$cle_cfg $cle_sym=$(kernel_config_state "CONFIG_$cle_sym" 2>/dev/null || printf '?')"
    done
    log_info "[env] config$cle_cfg"
}

# coresight_log_device <sysfs-root> <device-name>
# Log a CoreSight device with its device-tree node, driver and output
# targets, so the console shows which instance a test selected.
coresight_log_device() {
    cld_dev="$1/$2"
    cld_node=$(coresight_dt_node "$cld_dev" 2>/dev/null || printf 'none')
    cld_drv=$(readlink -f "$cld_dev/../driver" 2>/dev/null || printf 'unbound')
    log_info "[device] $2: dt=${cld_node#/sys/firmware/devicetree/base} driver=${cld_drv##*/} outputs=$(coresight_out_targets "$cld_dev" | tr '\n' ' ')"
}

# coresight_log_tmc <sysfs-root> <label>
# Log the raw management registers of every TMC (ctl, mode, sts, rwp, rrp,
# ffsr), one line per TMC.
coresight_log_tmc() {
    for clt_dev in "$1"/*; do
        [ -r "$clt_dev/mgmt/ctl" ] || continue
        clt_line=""
        for clt_reg in ctl mode sts rwp rrp ffsr; do
            clt_v=$(cat "$clt_dev/mgmt/$clt_reg" 2>/dev/null || printf '?')
            clt_line="$clt_line $clt_reg=$clt_v"
        done
        log_info "[$2] ${clt_dev##*/}:$clt_line enable_sink=$(cat "$clt_dev/enable_sink" 2>/dev/null || printf '-')"
    done
}

# coresight_log_ids <label> <trace-ids-file>
# Log a coresight_frame_id_bytes or coresight_frame_id_summary file, one
# trace ID per line, at most 32 lines.
coresight_log_ids() {
    if [ -s "$2" ]; then
        log_file_with_label "$1" "$2" 32
    else
        log_info "[$1] no framed trace data"
    fi
}

# coresight_log_hex <label> <file> [max-bytes]
# Log a bounded hexdump of a trace file (default the first 128 bytes) with
# a truncation note naming the full size and file.
coresight_log_hex() {
    clh_max=${3:-128}
    clh_total=$(wc -c <"$2" 2>/dev/null | tr -d ' ')
    case "$clh_total" in ''|*[!0-9]*) clh_total=0 ;; esac
    if [ "$clh_total" -eq 0 ]; then
        log_info "[$1] empty, 0 bytes"
        return 0
    fi
    od -A x -t x1 -v -N "$clh_max" "$2" 2>/dev/null >"$2.hex" || return 0
    log_file_with_label "$1" "$2.hex" 16
    rm -f "$2.hex"
    [ "$clh_total" -le "$clh_max" ] ||
        log_info "[$1] first $clh_max of $clh_total bytes shown, full trace at $2"
}

# coresight_log_faults <fault-file> [label]
# Log the kernel fault block found by coresight_kernel_faults, at most 40
# lines, escaped so LAVA does not act on records inside it.
coresight_log_faults() {
    [ -s "$1" ] || return 0
    log_file_with_label_escaped "${2:-kernel-faults}" "$1" 40
}

# coresight_tmc_state <sink-dir>
# Print "<capture> <mode>" from a TMC's control and mode registers
# (mgmt/ctl bit 0 TraceCaptEn, mgmt/mode 0 circular buffer, 1 software
# FIFO, 2 hardware FIFO, the mode of an ETF acting as a link). Return 1 when
# a register is unreadable or not a number.
coresight_tmc_state() {
    cts_ctl=""
    cts_mode=""
    read -r cts_ctl 2>/dev/null <"$1/mgmt/ctl" || return 1
    read -r cts_mode 2>/dev/null <"$1/mgmt/mode" || return 1
    for cts_v in "$cts_ctl" "$cts_mode"; do
        case "$cts_v" in
            0x[0-9a-fA-F]*|[0-9]*) ;;
            *) return 1 ;;
        esac
    done
    printf '%s %s\n' "$((cts_ctl & 1))" "$((cts_mode & 3))"
}

# coresight_reset_sysfs <sysfs-root>
# Disable every enabled CoreSight source, then deselect every activated
# sink, as a user resets sysfs tracing, and check that each control reads
# back 0. Print the names of the controls that were set. Return 1 when a
# control still reads nonzero or cannot be read.
coresight_reset_sysfs() {
    crs_rc=0
    crs_set=""
    for crs_attr in "$1"/*/enable_source "$1"/*/enable_sink; do
        [ -e "$crs_attr" ] || continue
        crs_v=$(cat "$crs_attr" 2>/dev/null) || { crs_rc=1; continue; }
        [ "$crs_v" = 0 ] && continue
        crs_dev=${crs_attr%/*}
        crs_set="$crs_set ${crs_dev##*/}"
        coresight_write "$crs_attr" 0 || crs_rc=1
    done
    printf '%s\n' "${crs_set# }"
    return "$crs_rc"
}

# coresight_stm_stream <dev-node> <stop-file> <output-file>
# Write 32-byte messages to an STM class device through one open file until
# <stop-file> exists or a write fails, as a logging client streams. Run it
# in the background. <output-file>.started appears after the first message
# is written. At exit, <output-file> holds "<bytes-written> ok" or
# "<bytes-written> error <message>". Keeping one open file matters: closing
# the STM device disables a sysfs-enabled source (stm_char_release unlinks
# it), which would end the session early.
coresight_stm_stream() (
    css_err="$3.err"
    css_n=0
    rm -f "$3.started"
    if ! exec 3>"$1"; then
        printf '0 error failed to open %s\n' "$1" >"$3"
        exit 1
    fi
    while [ ! -e "$2" ]; do
        if ! printf 'testkit-stm-stream-%012d\n' "$css_n" 2>"$css_err" >&3; then
            printf '%s error message %s: %s\n' "$((css_n * 32))" "$((css_n + 1))" "$(tr '\n' ' ' <"$css_err")" >"$3"
            exec 3>&-
            exit 1
        fi
        css_n=$((css_n + 1))
        [ "$css_n" -eq 1 ] && : >"$3.started"
    done
    exec 3>&-
    rm -f "$css_err"
    printf '%s ok\n' "$((css_n * 32))" >"$3"
)

# coresight_pick_source <sysfs-root> <stm-state-file> <requested> <work-dir>
# Choose a source that can be kept producing trace: the STM when it accepts
# writes (coresight_stm_prepare records its setup in <stm-state-file>), else
# the first CPU trace source on a schedulable CPU. A nonempty <requested>
# name must be one of them. Writes <work-dir>/cpu-sources.txt and, when the
# STM exists but cannot be written, <work-dir>/stm-error.txt. Print
# "<name> <cpu>", with "-" as the CPU of the STM. Return 0 on success, 2
# when <requested> is not usable (reason on stderr), 4 when no source is.
coresight_pick_source() {
    cps_root=$1
    cps_state=$2
    cps_want=$3
    cps_dir=$4
    coresight_cpu_sources "$cps_root" >"$cps_dir/cpu-sources.txt"
    rm -f "$cps_dir/stm-error.txt"
    if cps_stm=$(coresight_stm_device "$cps_root"); then
        if [ -z "$cps_want" ] || [ "$cps_want" = "$cps_stm" ]; then
            coresight_stm_prepare "$cps_stm" "$cps_state" 2>"$cps_dir/stm-prepare.err"
            case $? in
                0)
                    printf '%s -\n' "$cps_stm"
                    return 0
                    ;;
                4) ;;
                *) cp "$cps_dir/stm-prepare.err" "$cps_dir/stm-error.txt" 2>/dev/null ;;
            esac
            if [ "$cps_want" = "$cps_stm" ]; then
                echo "STM $cps_stm cannot be written: $(cat "$cps_dir/stm-prepare.err" 2>/dev/null)" >&2
                return 2
            fi
        fi
    fi
    if [ -n "$cps_want" ]; then
        cps_cpu=$(awk -v want="$cps_want" '$1 == want { print $2 }' "$cps_dir/cpu-sources.txt")
        if [ -z "$cps_cpu" ]; then
            echo "$cps_want is neither a writable STM nor a CPU trace source on a schedulable CPU" >&2
            return 2
        fi
        printf '%s %s\n' "$cps_want" "$cps_cpu"
        return 0
    fi
    awk 'NR == 1 { print $1, $2; found = 1 } END { exit !found }' "$cps_dir/cpu-sources.txt" || return 4
}

# coresight_activity_start <source-name> <cpu|-> <work-dir>
# Keep a source producing trace: for the STM (CPU "-") stream messages to
# /dev/<source-name> with coresight_stm_stream until coresight_activity_stop,
# waiting up to 5 s for the first message; for a CPU trace source start a
# busy loop pinned to <cpu> with cpu_load_start. The STM writer's result is
# saved to <work-dir>/stream.txt. Return 1 with the reason in
# <work-dir>/reason.txt when the activity does not start.
coresight_activity_start() {
    if [ "$2" = - ]; then
        CORESIGHT_ACTIVITY_STOP="$3/stream.stop"
        rm -f "$CORESIGHT_ACTIVITY_STOP"
        coresight_stm_stream "/dev/$1" "$CORESIGHT_ACTIVITY_STOP" "$3/stream.txt" &
        CORESIGHT_ACTIVITY_PID=$!
        cas_wait=0
        while [ ! -e "$3/stream.txt.started" ] && [ "$cas_wait" -lt 50 ]; do
            kill -0 "$CORESIGHT_ACTIVITY_PID" 2>/dev/null || break
            sleep 0.1 2>/dev/null || sleep 1
            cas_wait=$((cas_wait + 1))
        done
        if [ ! -e "$3/stream.txt.started" ]; then
            coresight_activity_stop
            printf 'the STM writer did not write to /dev/%s: %s\n' "$1" "$(cat "$3/stream.txt" 2>/dev/null)" >"$3/reason.txt"
            return 1
        fi
        return 0
    fi
    if ! cpu_load_start "$2"; then
        cpu_load_stop
        printf 'the busy load on CPU %s could not be started\n' "$2" >"$3/reason.txt"
        return 1
    fi
    return 0
}

# coresight_activity_stop
# Stop and wait for the activity coresight_activity_start started, if any.
coresight_activity_stop() {
    if [ -n "${CORESIGHT_ACTIVITY_PID:-}" ]; then
        : >"$CORESIGHT_ACTIVITY_STOP"
        wait "$CORESIGHT_ACTIVITY_PID" 2>/dev/null || true
        CORESIGHT_ACTIVITY_PID=""
    fi
    cpu_load_stop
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

# coresight_sink_drain <sink-dir> <dev-root> <work-dir>
# Read a disabled sink once and discard the data. A read with the sink
# disabled hands an ETR's retained sysfs buffer back to the driver, which
# frees it (tmc_read_unprepare_etr). Enabled or unreadable sinks are left.
coresight_sink_drain() {
    [ -c "$2/${1##*/}" ] || return 0
    [ "$(cat "$1/enable_sink" 2>/dev/null)" = 0 ] || return 0
    run_with_managed_timeout 30 "$3" etr-drain cat "$2/${1##*/}" >/dev/null 2>&1 || true
}

# coresight_sink_fill_time <sysfs-root> <dev-root> <outdir> <cpu-source> <sink-dir> <timeout-s>
# Measure how long a CPU trace source takes to fill a TMC sink. With the
# source's CPU held out of power-down idle, enables the sink and the source,
# starts a workload pinned to the CPU and polls mgmt/sts until the buffer
# reports Full (write pointer wrapped) or <timeout-s> seconds of
# /proc/uptime pass. The source is then disabled, the sink read to
# <outdir>/fill.bin and disabled, and the owned controls are restored on
# every exit. Saves "<start-ns> <full-ns> <start-uptime> <full-uptime>" to
# <outdir>/fill.txt for clock_ns_interval and the source trace ID to
# <outdir>/traceid.txt; an ETR keeps its buffer until coresight_sink_drain.
# Logs stdout. Return 0 filled, 3 not full within the
# timeout, 1 failed, 4 when the source or sink is busy.
coresight_sink_fill_time() (
    cf_root=$1
    cf_devs=$2
    cf_out=$3
    cf_src=$cf_root/$4
    cf_sink=$5
    cf_limit=$6
    for cf_flag in "$cf_src/enable_source" "$cf_sink/enable_sink"; do
        if [ "$(cat "$cf_flag" 2>/dev/null)" != 0 ]; then
            echo "Trace component not idle: $cf_flag, leave existing tracing untouched"
            exit 4
        fi
    done
    cf_cpu=$(cat "$cf_src/cpu" 2>/dev/null) || { echo "$4 has no cpu attribute"; exit 1; }
    cf_src_on=0
    cf_sink_on=0
    cf_idle=""
    cf_pid=""
    cf_rc=0
    trap 'cf_rc=$?
        trap - 0
        if [ -n "$cf_pid" ]; then
            kill -KILL "$cf_pid" 2>/dev/null
            wait "$cf_pid" 2>/dev/null
        fi
        if [ "$cf_src_on" -eq 1 ] && ! coresight_write "$cf_src/enable_source" 0; then
            echo "Could not disable $4" >&2
            cf_rc=1
        fi
        if [ "$cf_sink_on" -eq 1 ] && ! coresight_write "$cf_sink/enable_sink" 0; then
            echo "Could not disable ${cf_sink##*/}" >&2
            cf_rc=1
        fi
        if [ -n "$cf_idle" ] && ! cpuidle_restore "$cf_idle"; then
            echo "Could not restore cpuidle from $cf_idle" >&2
            cf_rc=1
        fi
        exit "$cf_rc"' 0
    trap 'exit 1' HUP INT TERM
    cpuidle_hold_shallow "$cf_cpu" "$cf_out/cpuidle-restore.txt"
    case $? in
        0|2) cf_idle="$cf_out/cpuidle-restore.txt" ;;
        *)
            echo "Could not hold CPU $cf_cpu out of power-down idle"
            exit 1
            ;;
    esac
    cf_sink_on=1
    coresight_write "$cf_sink/enable_sink" 1 || { echo "Cannot enable sink ${cf_sink##*/}"; exit 1; }
    cf_src_on=1
    coresight_write "$cf_src/enable_source" 1 || { echo "Cannot enable source $4"; exit 1; }
    coresight_source_traceid "$cf_src" >"$cf_out/traceid.txt" 2>/dev/null || : >"$cf_out/traceid.txt"
    read -r cf_u0 _ </proc/uptime || exit 1
    cf_c0=$(get_clock_ns) || exit 1
    # The pinned workload runs until it is killed once the buffer is full;
    # its loop count only bounds it if this shell is killed first.
    # shellcheck disable=SC2016 # Expanded by the pinned shell.
    taskset -c "$cf_cpu" sh -c 'n=0; while [ "$n" -lt 400000000 ]; do n=$((n + 1)); done' &
    cf_pid=$!
    cf_deadline=${cf_u0%.*}
    cf_deadline=$((cf_deadline + cf_limit))
    cf_full=0
    while :; do
        cf_sts=""
        read -r cf_sts 2>/dev/null <"$cf_sink/mgmt/sts" || { echo "Cannot read ${cf_sink##*/}/mgmt/sts"; exit 1; }
        case "$cf_sts" in
            0x[0-9a-fA-F]*|[0-9]*) ;;
            *) echo "Unexpected ${cf_sink##*/}/mgmt/sts value '$cf_sts'"; exit 1 ;;
        esac
        if [ $((cf_sts & 1)) -eq 1 ]; then
            cf_c1=$(get_clock_ns) || exit 1
            read -r cf_u1 _ </proc/uptime || exit 1
            cf_full=1
            break
        fi
        read -r cf_u1 _ </proc/uptime || exit 1
        [ "${cf_u1%.*}" -lt "$cf_deadline" ] || break
        kill -0 "$cf_pid" 2>/dev/null || { echo "The pinned trace workload exited early"; exit 1; }
    done
    kill -KILL "$cf_pid" 2>/dev/null
    wait "$cf_pid" 2>/dev/null
    cf_pid=""
    coresight_write "$cf_src/enable_source" 0 || { echo "Cannot disable source $4"; exit 1; }
    cf_src_on=0
    if ! run_with_managed_timeout 60 "$cf_out" coresight-read cat "$cf_devs/${cf_sink##*/}" >"$cf_out/fill.bin"; then
        echo "Reading sink ${cf_sink##*/} failed"
        exit 1
    fi
    coresight_write "$cf_sink/enable_sink" 0 || { echo "Cannot disable sink ${cf_sink##*/}"; exit 1; }
    cf_sink_on=0
    echo "Read $(wc -c <"$cf_out/fill.bin" | tr -d ' ') bytes from ${cf_sink##*/}"
    if [ "$cf_full" -eq 0 ]; then
        echo "${cf_sink##*/} did not report Full within ${cf_limit}s of tracing $4"
        exit 3
    fi
    printf '%s %s %s %s\n' "$cf_c0" "$cf_c1" "$cf_u0" "$cf_u1" >"$cf_out/fill.txt" || exit 1
)

# coresight_idle_hold_all <restore-file>
# Hold every online CPU out of power-down idle for a whole trace run, not
# only the traced CPU: on CPU PM entry coresight_pm_save() disables the path
# up to the sink, ETF links included, from the idle task. Logs the states
# held per CPU. Returns as cpuidle_hold_shallow_online.
coresight_idle_hold_all() {
    cpuidle_hold_shallow_online "$1"
    cih_rc=$?
    case "$cih_rc" in
        0)
            cpuidle_state_report "$1" >"$1.held"
            log_info "cpuidle held at WFI on every online CPU for the run, so no CPU PM save runs on the trace path:"
            log_file_with_label "cpuidle-held" "$1.held" 64
            ;;
        2) log_info "No online CPU exposes a cpuidle state deeper than WFI, tracing with the default idle" ;;
        *) log_fail "Could not hold every online CPU out of power-down idle (needs root and cpuidle sysfs), see $1" ;;
    esac
    return "$cih_rc"
}

# coresight_idle_release_all <restore-file>
# Restore the cpuidle states held by coresight_idle_hold_all and log them.
# Does nothing when they are already restored, so the normal path and an
# EXIT trap can both call it. Return 1 when a state could not be restored.
coresight_idle_release_all() {
    [ -s "$1" ] || return 0
    if cpuidle_release "$1" "$1.restored"; then
        log_info "cpuidle states restored on every online CPU:"
        log_file_with_label "cpuidle-restored" "$1.restored" 64
        return 0
    fi
    log_fail "Could not restore the cpuidle states recorded in $1"
    return 1
}

# coresight_uptime
# Print the first /proc/uptime field, the clock the kernel log timestamps
# follow closely, to bound a capture window. Prints 0 when it is unreadable.
coresight_uptime() {
    awk '{ print $1; exit }' /proc/uptime 2>/dev/null || printf '0\n'
}

# coresight_capture_window <tsv> <id> <group> <start-uptime> <bytes> <intact> [bytes-per-s]
# Append one capture to <tsv> for coresight_tmc_ready_verdict: its id, the
# group of captures whose bytes are comparable (same sink and settings), the
# uptime at its start and now, the bytes read, whether the suite's integrity
# checks passed (1), failed (0) or did not run (-), and the measured
# throughput when the suite has a more precise one than the window.
coresight_capture_window() {
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$2" "$3" "$4" "$(coresight_uptime)" "$5" "$6" "${7:--}" >>"$1"
}

# coresight_tmc_ready_split <faults-file> <tmc-ready-file> <other-file>
# Split coresight_kernel_faults evidence into the "timeout while waiting for
# TMC to be Ready" lines and everything else. A TMC logs that line when its
# TMCReady poll (about 100 us) ends before the formatter and FIFO drained,
# which very high ETM/ETE trace throughput causes (qualcomm-linux/kernel#1726).
# Return 0 when other faults remain.
coresight_tmc_ready_split() {
    cts_re='coresight(-[a-z0-9-]+)? tmc_[a-z]+[0-9]*: timeout while waiting for TMC to be Ready'
    grep -E "$cts_re" "$1" >"$2" 2>/dev/null
    grep -vE "$cts_re" "$1" >"$3" 2>/dev/null
    [ -s "$3" ]
}

# coresight_tmc_ready_verdict <tmc-ready-file> <windows-tsv> <report-file>
# Attribute every TMC ready timeout line to the capture window of
# coresight_capture_window that contains its kernel timestamp (0.1 s slack)
# and judge whether those captures lost trace data. A capture with timeouts
# lost data when its integrity checks failed, or when it read less than 75%
# of the bytes of the smallest timeout-free intact capture of its group: the
# bytes of a fixed workload vary between captures, so only a gross shortfall
# is attributed to the timeout, and the integrity checks catch the rest.
# Writes to
# <report-file> one "group=..." line per group with timeouts (captures,
# timeouts, lost and unchecked counts, bytes against the timeout-free
# captures, and the throughput in bytes/s of the captures with timeouts),
# one "lost ..." line per capture that lost data and "outside_captures=<n>"
# for timeouts outside every window. Return 1 when a capture lost data.
coresight_tmc_ready_verdict() {
    : >"$3" || return 1
    [ -s "$1" ] || return 0
    [ -e "$2" ] || : >"$2"
    awk -F '\t' -v report="$3" '
        FILENAME == ARGV[1] {
            if (match($0, /\[ *[0-9]+\.[0-9]+\]/)) {
                ts = substr($0, RSTART + 1, RLENGTH - 2)
                gsub(/ /, "", ts)
                t[++nt] = ts + 0
            }
            next
        }
        {
            n++
            id[n] = $1; grp[n] = $2; s[n] = $3 + 0; e[n] = $4 + 0
            b[n] = $5; ok[n] = $6; bps[n] = $7
            if (!($2 in seen)) { seen[$2] = 1; order[++ng] = $2 }
        }
        END {
            outside = 0
            for (i = 1; i <= nt; i++) {
                hit = 0
                for (r = n; r >= 1; r--) {
                    if (t[i] >= s[r] - 0.1 && t[i] <= e[r] + 0.1) { hit = r; break }
                }
                if (hit) to[hit]++; else outside++
            }
            lost_any = 0
            for (r = 1; r <= n; r++) {
                g = grp[r]
                cap[g]++
                if (to[r] == 0 && ok[r] == "1" && b[r] ~ /^[0-9]+$/) {
                    if (!(g in cmin) || b[r] + 0 < cmin[g]) cmin[g] = b[r] + 0
                }
            }
            for (r = 1; r <= n; r++) {
                if (to[r] == 0) continue
                g = grp[r]
                wt[g]++
                tt[g] += to[r]
                if (b[r] ~ /^[0-9]+$/) {
                    if (!(g in bmin) || b[r] + 0 < bmin[g]) bmin[g] = b[r] + 0
                    if (!(g in bmax) || b[r] + 0 > bmax[g]) bmax[g] = b[r] + 0
                    rate = (bps[r] ~ /^[0-9.]+$/) ? bps[r] + 0 : ((e[r] > s[r]) ? b[r] / (e[r] - s[r]) : -1)
                    if (rate >= 0) {
                        if (!(g in rmin) || rate < rmin[g]) rmin[g] = rate
                        if (!(g in rmax) || rate > rmax[g]) rmax[g] = rate
                    }
                }
                if (ok[r] == "0" || (ok[r] == "1" && (g in cmin) && b[r] ~ /^[0-9]+$/ && b[r] + 0 < cmin[g] * 0.75)) {
                    lost[g]++
                    lost_any = 1
                    printf "lost id=%s group=%s timeouts=%d bytes=%s integrity=%s clean_min_bytes=%s\n", \
                        id[r], g, to[r], b[r], (ok[r] == "1" ? "ok" : "failed"), ((g in cmin) ? cmin[g] : "none") >report
                } else if (ok[r] == "1") {
                    intact[g]++
                } else {
                    unchecked[g]++
                }
            }
            for (k = 1; k <= ng; k++) {
                g = order[k]
                if (!wt[g]) continue
                printf "group=%s captures=%d with_timeout=%d timeouts=%d intact=%d lost=%d unchecked=%d timeout_bytes=%s clean_min_bytes=%s timeout_throughput_Bps=%s\n", \
                    g, cap[g], wt[g], tt[g], intact[g] + 0, lost[g] + 0, unchecked[g] + 0, \
                    ((g in bmin) ? bmin[g] ".." bmax[g] : "-"), ((g in cmin) ? cmin[g] : "none"), \
                    ((g in rmin) ? sprintf("%.0f..%.0f", rmin[g], rmax[g]) : "-") >report
            }
            if (outside) printf "outside_captures=%d\n", outside >report
            exit lost_any
        }
    ' "$1" "$2"
}

# coresight_tmc_ready_report <kernel-faults> <windows-tsv> <outdir> <label> [known-file]
# Shared kernel-fault verdict of the CPU trace suites, which trace with every
# online CPU held out of power-down idle. Faults other than the TMC ready
# timeout are a FAIL. TMC ready timeouts alone are the known high-throughput
# behaviour of kernel#1726: a WARN with the throughput when every capture they
# hit kept its trace data, a FAIL when one lost or corrupted it. [known-file]
# is the known-issue file of coresight_kernel_faults: the ETF timeouts it
# keeps out of <kernel-faults> are judged here too, so a capture they hit
# still fails when it lost trace data. Logs the evidence and records the
# result through test_result_record.
coresight_tmc_ready_report() {
    ctr_dir=$3
    ctr_in=$1
    if [ -n "${5:-}" ] && [ -s "$5" ]; then
        ctr_in=$ctr_dir/kernel-faults-with-known.log
        cat "$1" "$5" >"$ctr_in" 2>/dev/null || :
    fi
    if coresight_tmc_ready_split "$ctr_in" "$ctr_dir/tmc-ready-timeouts.log" "$ctr_dir/kernel-faults-other.log"; then
        log_file_with_label "kernel-fault" "$ctr_dir/kernel-faults-other.log" 40
        test_result_record FAIL "Kernel logged CoreSight errors during the $4, see $1: $(head -n 1 "$ctr_dir/kernel-faults-other.log")"
    fi
    [ -s "$ctr_dir/tmc-ready-timeouts.log" ] || return 0
    ctr_n=$(wc -l <"$ctr_dir/tmc-ready-timeouts.log" | tr -d ' ')
    log_file_with_label "tmc-ready-timeout" "$ctr_dir/tmc-ready-timeouts.log" 20
    coresight_tmc_ready_verdict "$ctr_dir/tmc-ready-timeouts.log" "$2" "$ctr_dir/tmc-ready-verdict.txt"
    ctr_rc=$?
    log_file_with_label "tmc-ready-verdict" "$ctr_dir/tmc-ready-verdict.txt" 40
    ctr_rates=$(awk '/^group=/ { for (i = 1; i <= NF; i++) if ($i ~ /^timeout_throughput_Bps=/) { sub(/^[^=]*=/, "", $i); printf "%s%s", sep, $i; sep = ", " } }' "$ctr_dir/tmc-ready-verdict.txt")
    if [ "$ctr_rc" -ne 0 ]; then
        test_result_record FAIL "$ctr_n TMC ready timeouts with cpuidle held on every online CPU, and a capture they hit lost or corrupted trace data (kernel#1726), throughput ${ctr_rates:-unknown} bytes/s, see $ctr_dir/tmc-ready-verdict.txt"
    else
        ctr_out=$(sed -n 's/^outside_captures=//p' "$ctr_dir/tmc-ready-verdict.txt")
        log_warn "known high-throughput TMC ready timeout (kernel#1726): $ctr_n timeouts with cpuidle held on every online CPU at ${ctr_rates:-unknown} bytes/s, the captures they hit kept their trace data${ctr_out:+, $ctr_out outside a checked capture}, see $ctr_dir/tmc-ready-verdict.txt"
    fi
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
# Decode CoreSight formatter frames in one streaming pass and print
# "<trace-id> <data-bytes> <async>" for every non-null trace ID, where
# <async> is 1 when that ID's de-formatted stream contains an ETMv4/ETE
# alignment synchronization packet (eleven 0x00 bytes then 0x80) and 0
# otherwise (coresight_frame_decode summary), so several sources sharing one
# sink are checked without a decode pass per source.
coresight_frame_id_summary() {
    coresight_frame_decode "$1" summary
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
    if [ "$ckf_known" -gt 0 ]; then
        grep -E -- "$CORESIGHT_KNOWN_FAULT_REGEX" "$1" 2>/dev/null | head -n 20 | while IFS= read -r ckf_line; do
            log_info "not counted (rule $CORESIGHT_KNOWN_FAULT_ISSUE, ETF TMCReady timeout): $ckf_line"
        done
        [ "$ckf_known" -le 20 ] || log_info "not counted: $((ckf_known - 20)) more line(s) of $CORESIGHT_KNOWN_FAULT_ISSUE"
    fi
    ckf_read=$(wc -l <"$1" 2>/dev/null | tr -d ' ')
    ckf_counted=$(awk 'NF' "$2" 2>/dev/null | wc -l | tr -d ' ')
    awk 'NF' "$2" 2>/dev/null | head -n 20 | while IFS= read -r ckf_line; do
        log_info "counted (CoreSight fault block or device error): $ckf_line"
    done
    ckf_sum="CoreSight kernel-log scan of ${1##*/}: ${ckf_read:-0} lines read; rules: fault blocks (WARNING/BUG/Oops) naming a CoreSight driver, and 'coresight[-<driver>] <dev>: ' messages with error/fail/timeout/unable; benign: $ckf_known line(s) of $CORESIGHT_KNOWN_FAULT_ISSUE; counted: ${ckf_counted:-0}"
    [ "${ckf_counted:-0}" -eq 0 ] || ckf_sum="$ckf_sum, first: $(awk 'NF' "$2" | head -n 1)"
    log_info "$ckf_sum"
    [ -s "$2" ]
}

# coresight_tpdm_tnoc_routes <sysfs-root> <device-names>
# Print "<tpdm> <device> <tpdm-dt-node>" for every TPDM with an
# integration_test control whose output port feeds one of the
# space-separated device names directly: TraceNoC names (its data then
# carries that TraceNoC's trace ID) or TPDA names. Nothing is enabled.
coresight_tpdm_tnoc_routes() {
    for cttr_src in "$1"/tpdm*; do
        [ -e "$cttr_src/enable_source" ] || continue
        [ -e "$cttr_src/integration_test" ] || continue
        cttr_node=$(coresight_dt_node "$cttr_src" || printf 'none')
        for cttr_tgt in $(coresight_out_targets "$cttr_src"); do
            case " $2 " in
                *" $cttr_tgt "*) printf '%s %s %s\n' "${cttr_src##*/}" "$cttr_tgt" "${cttr_node##*/}" ;;
            esac
        done
    done
}

# coresight_tpdm_enable_prepare <sysfs-root> <dev-root> <out-dir>
# Select the TPDMs a sysfs enable test can switch on, from the topology
# alone: nothing is enabled. coresight_enable_sysfs() returns EINVAL for a
# TPDM whose output connection has no registered device, so when the device
# tree has an enabled TPDA but no tpda device is registered (the driver is a
# module that is not autoloaded) coresight-tpda is loaded through
# coresight_module_load. A TPDM qualifies when its output feeds a registered
# TPDA input (coresight_tpdm_tnoc_routes), no device downstream of that
# TPDA is a TraceNoC (traceNoc*: sysfs enables on TraceNoC routes reset
# glymur and sm8750, so those routes are left to the TraceNoC suites) and
# the path reaches a readable sink (coresight_find_sink). The sink most
# TPDMs reach is selected.
# Writes <out-dir>/tpdm-routes.txt ("<tpdm> <tpda> <sink-dir>" per selected
# TPDM) and <out-dir>/tpdm-excluded.txt ("<tpdm>: <reason>" for every other
# TPDM with enable_source). Sets CORESIGHT_TPDM_SINK to the sink directory,
# CORESIGHT_TPDM_NOTE to the module load outcome, CORESIGHT_TPDM_REASON to
# the reason when no TPDM qualifies, and through coresight_module_load
# CORESIGHT_LOADED_MODULES for coresight_module_unload, so call it in the
# current shell. Return 0 when a TPDM reaches a sink, 1 when no TPDM feeds a
# registered TPDA, 2 when enabled TPDA nodes have no registered device, 3
# when TPDMs feed a TPDA but no readable sink is connected downstream.
# shellcheck disable=SC2034 # CORESIGHT_TPDM_REASON is read by the callers.
coresight_tpdm_enable_prepare() {
    ctep_root=$1
    ctep_devs=$2
    ctep_out=$3
    CORESIGHT_TPDM_SINK=""
    CORESIGHT_TPDM_NOTE=""
    CORESIGHT_TPDM_REASON=""
    : >"$ctep_out/tpdm-routes.txt"
    : >"$ctep_out/tpdm-excluded.txt"
    ctep_dt=$(dt_list_compatible_nodes '(^|[[:space:]])qcom,coresight-tpda([[:space:]]|$)' regex 2>/dev/null | awk 'NF' | wc -l | tr -d ' ')
    ctep_tpdas=""
    for ctep_d in "$ctep_root"/tpda*; do
        [ -e "$ctep_d" ] && ctep_tpdas="$ctep_tpdas ${ctep_d##*/}"
    done
    if [ "${ctep_dt:-0}" -gt 0 ] && [ -z "$ctep_tpdas" ]; then
        if coresight_module_load coresight-tpda CONFIG_CORESIGHT_TPDA "$ctep_out/tpda-load.txt"; then
            case " ${CORESIGHT_LOADED_MODULES:-} " in
                *" coresight-tpda "*) CORESIGHT_TPDM_NOTE="loaded coresight-tpda, no TPDA was registered at boot" ;;
            esac
        else
            CORESIGHT_TPDM_NOTE="coresight-tpda: $(cat "$ctep_out/tpda-load.txt")"
        fi
        for ctep_d in "$ctep_root"/tpda*; do
            [ -e "$ctep_d" ] && ctep_tpdas="$ctep_tpdas ${ctep_d##*/}"
        done
    fi
    coresight_tpdm_tnoc_routes "$ctep_root" "$ctep_tpdas" >"$ctep_out/tpdm-tpda.txt"
    : >"$ctep_out/tpdm-candidates.txt"
    for ctep_src in "$ctep_root"/tpdm*; do
        [ -e "$ctep_src/enable_source" ] || continue
        ctep_name=${ctep_src##*/}
        if [ ! -e "$ctep_src/integration_test" ]; then
            printf '%s: no integration_test control, a static TPDM\n' "$ctep_name" >>"$ctep_out/tpdm-excluded.txt"
            continue
        fi
        ctep_tpda=$(awk -v t="$ctep_name" '$1 == t { print $2; exit }' "$ctep_out/tpdm-tpda.txt")
        if [ -z "$ctep_tpda" ]; then
            ctep_tgt=$(coresight_out_targets "$ctep_src" | tr '\n' ' ')
            ctep_tgt=${ctep_tgt% }
            printf '%s: output feeds %s, not a registered TPDA input\n' "$ctep_name" "${ctep_tgt:-no registered device}" >>"$ctep_out/tpdm-excluded.txt"
            continue
        fi
        # Breadth-first walk below the TPDA, bounded like
        # coresight_route_traceid, for a TraceNoC on any downstream path.
        ctep_tnoc=""
        ctep_frontier=$ctep_tpda
        ctep_depth=0
        while [ -n "$ctep_frontier" ] && [ -z "$ctep_tnoc" ] && [ "$ctep_depth" -lt 8 ]; do
            ctep_next=""
            for ctep_dev in $ctep_frontier; do
                case "$ctep_dev" in
                    traceNoc*) ctep_tnoc=$ctep_dev; break ;;
                esac
                [ -e "$ctep_root/$ctep_dev/enable_sink" ] && continue
                ctep_next="$ctep_next $(coresight_out_targets "$ctep_root/$ctep_dev" | tr '\n' ' ')"
            done
            ctep_frontier=$ctep_next
            ctep_depth=$((ctep_depth + 1))
        done
        if [ -n "$ctep_tnoc" ]; then
            printf '%s: %s output reaches %s, TraceNoC routes are not enabled by this test\n' "$ctep_name" "$ctep_tpda" "$ctep_tnoc" >>"$ctep_out/tpdm-excluded.txt"
            continue
        fi
        if ctep_sink=$(coresight_find_sink "$ctep_src" "$ctep_devs" ""); then
            printf '%s %s %s\n' "$ctep_name" "$ctep_tpda" "$ctep_sink" >>"$ctep_out/tpdm-candidates.txt"
        else
            printf '%s: %s reaches no readable sink\n' "$ctep_name" "$ctep_tpda" >>"$ctep_out/tpdm-excluded.txt"
        fi
    done
    CORESIGHT_TPDM_SINK=$(awk '
        !($3 in n) { order[++k] = $3 }
        { n[$3]++ }
        END {
            best = ""
            for (i = 1; i <= k; i++) {
                if (best == "" || n[order[i]] > n[best]) best = order[i]
            }
            print best
        }' "$ctep_out/tpdm-candidates.txt")
    awk -v s="$CORESIGHT_TPDM_SINK" '$3 == s' "$ctep_out/tpdm-candidates.txt" >"$ctep_out/tpdm-routes.txt"
    awk -v s="$CORESIGHT_TPDM_SINK" '$3 != s { n = split(s, p, "/"); m = split($3, q, "/"); printf "%s: reaches %s, not the selected sink %s\n", $1, q[m], p[n] }' \
        "$ctep_out/tpdm-candidates.txt" >>"$ctep_out/tpdm-excluded.txt"
    if [ "${ctep_dt:-0}" -gt 0 ] && [ -z "$ctep_tpdas" ]; then
        CORESIGHT_TPDM_REASON="The device tree has $ctep_dt enabled qcom,coresight-tpda nodes but no tpda CoreSight device registered (CONFIG_CORESIGHT_TPDA=$(kernel_config_state CONFIG_CORESIGHT_TPDA 2>/dev/null || printf 'unknown')${CORESIGHT_TPDM_NOTE:+, $CORESIGHT_TPDM_NOTE}), so no TPDM can be enabled"
        return 2
    fi
    [ -z "$CORESIGHT_TPDM_SINK" ] || return 0
    ctep_n=$(grep -c 'reaches no readable sink' "$ctep_out/tpdm-excluded.txt")
    if [ "$ctep_n" -gt 0 ]; then
        CORESIGHT_TPDM_REASON="$ctep_n TPDM(s) feed a registered TPDA but no readable sink is connected downstream of it, a funnel, replicator or TMC driver is not registered, so no TPDM can be enabled"
        return 3
    fi
    ctep_n=$(grep -c 'TraceNoC routes are not enabled' "$ctep_out/tpdm-excluded.txt")
    CORESIGHT_TPDM_REASON="No TPDM with enable_source feeds a registered TPDA input on a route without a TraceNoC (TPDAs:${ctep_tpdas:- none}, enabled TPDA DT nodes: ${ctep_dt:-0}, TPDMs on TraceNoC routes: $ctep_n)"
    return 1
}

# coresight_etr_set_buffer <etr-dir> <size> <restore-file>
# Set an ETR buffer_size, written in the %#x form the driver prints. The first
# change of each ETR appends "<etr>|<mode>|<size>" to <restore-file> for
# coresight_etr_restore_buffers. Return 1 when the ETR rejects the size or
# <etr-dir> is not an ETR (no buf_modes_available; an ETF's buffer_size is
# read-only).
coresight_etr_set_buffer() {
    coresight_etr_save_buffer "$1" "$3" || return 1
    coresight_write "$1/buffer_size" "$(printf '%#x' "$(($2))")"
}

# coresight_etr_save_buffer <etr-dir> <restore-file>
# Append "<etr>|<mode>|<size>" with the current buf_mode_preferred and
# buffer_size of an ETR to <restore-file> for coresight_etr_restore_buffers,
# once per ETR: call it before the first write to either attribute, so the
# saved values are the ones found before the test. Return 1 when <etr-dir> is
# not an ETR (no buf_modes_available) or the file cannot be written.
coresight_etr_save_buffer() {
    [ -e "$1/buf_modes_available" ] || return 1
    grep -q "^$1|" "$2" 2>/dev/null && return 0
    printf '%s|%s|%s\n' "$1" "$(cat "$1/buf_mode_preferred" 2>/dev/null)" "$(cat "$1/buffer_size" 2>/dev/null)" >>"$2"
}

# coresight_etr_set_mode <etr-dir> <mode> <restore-file>
# Save the ETR buffer settings with coresight_etr_save_buffer, then write
# <mode> (flat, tmc-sg, catu, resrv or auto) to buf_mode_preferred and read it
# back. Return 1 when the settings cannot be saved or the ETR rejects the mode.
coresight_etr_set_mode() {
    coresight_etr_save_buffer "$1" "$3" || return 1
    coresight_write "$1/buf_mode_preferred" "$2"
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

# coresight_etr_mode_check <kernel-log> <etr-name> <requested-mode> <dyndbg-on 0|1>
# Judge the buffer mode the driver allocated for one capture from its kernel
# log window (coresight_etr_allocated_mode). Sets CORESIGHT_ETR_MODE_SEEN (a
# text for the case line), CORESIGHT_ETR_MODE_USED and CORESIGHT_ETR_MODE_LINE
# (the driver's allocation line). Returns 0 when the requested mode was
# allocated, 1 when another mode was, 2 when dynamic debug is off so the mode
# cannot be seen, 3 when dynamic debug is on but the window has no allocation
# line. The read frees the buffer (tmc_read_unprepare_etr) and the caller
# frees one left by an unread session first (coresight_etr_drop_idle_buffer),
# so every capture allocates and the line is expected; without it the window
# lost lines or the driver reused a buffer it should not have.
# shellcheck disable=SC2034 # The CORESIGHT_ETR_MODE_* results are read by the callers.
coresight_etr_mode_check() {
    CORESIGHT_ETR_MODE_USED=""
    CORESIGHT_ETR_MODE_LINE=""
    if [ "$4" -ne 1 ]; then
        CORESIGHT_ETR_MODE_SEEN="allocated mode not verified, dynamic debug is unavailable"
        return 2
    fi
    if ! CORESIGHT_ETR_MODE_USED=$(coresight_etr_allocated_mode "$1" "$2"); then
        CORESIGHT_ETR_MODE_SEEN="no allocation message for $2 in the kernel log window ($(wc -l <"$1" 2>/dev/null | tr -d ' ') lines)"
        return 3
    fi
    CORESIGHT_ETR_MODE_LINE=$(grep "coresight $2: allocated buffer of size " "$1" 2>/dev/null | tail -n 1)
    CORESIGHT_ETR_MODE_SEEN="allocated in $CORESIGHT_ETR_MODE_USED mode"
    [ "$CORESIGHT_ETR_MODE_USED" = "$3" ] || return 1
    return 0
}

# coresight_etr_smmu_faults <kernel-log-window> <stream-id-file> <etr-name> <output-file>
# Scan a capture's kernel log window for arm-smmu context faults of the
# stream IDs listed for <etr-name> in <stream-id-file> ("<etr> <sid> <mask>"
# lines). Per stream it logs the window size, the rule, the counted fault
# lines and those of other streams it did not count (20 of each at most, then
# the number left) and the totals. The
# counted lines go to <output-file>. Return 0 when a fault was found, 1 when
# none, 2 when <etr-name> has no stream ID to check.
coresight_etr_smmu_faults() {
    : >"$4"
    cesf_rc=2
    cesf_lines=$(wc -l <"$1" 2>/dev/null | tr -d ' ')
    smmu_context_fault_lines "$1" >"$4.all" 2>/dev/null || : >"$4.all"
    while read -r cesf_etr cesf_sid cesf_mask; do
        [ "$cesf_etr" = "$3" ] || continue
        [ "$cesf_rc" -ne 2 ] || cesf_rc=1
        smmu_context_fault_lines "$1" "$cesf_sid" "$cesf_mask" >"$4.sid" 2>/dev/null || : >"$4.sid"
        cesf_n=$(awk 'NF' "$4.sid" | wc -l | tr -d ' ')
        # One pass: print at most 20 counted and 20 not-counted lines.
        awk -v sid="$cesf_sid" -v mask="$cesf_mask" -v max=20 '
            FILENAME == ARGV[1] { c[$0] = 1; next }
            NF {
                if ($0 in c) {
                    n1++
                    if (n1 <= max) print "counted (stream " sid " under mask " mask "): " $0
                } else {
                    n2++
                    if (n2 <= max) print "not counted (stream not " sid " under mask " mask "): " $0
                }
            }
            END {
                if (n1 > max) print (n1 - max) " more counted line(s)"
                if (n2 > max) print (n2 - max) " more not-counted line(s)"
                print "OTHER " (n2 + 0)
            }' "$4.sid" "$4.all" >"$4.cls"
        cesf_other=$(sed -n 's/^OTHER //p' "$4.cls")
        while IFS= read -r cesf_line; do
            case $cesf_line in OTHER\ *) continue ;; esac
            log_info "SMMU scan $3 $cesf_line"
        done <"$4.cls"
        log_info "SMMU scan $3 stream $cesf_sid mask $cesf_mask: ${cesf_lines:-0} kernel log lines; rule: 'Unhandled context fault|FSR *= .*SID=0x' lines whose cbfrsynra or SID equals the stream under the mask; not counted: $cesf_other; counted: $cesf_n"
        if [ "$cesf_n" -gt 0 ]; then
            cat "$4.sid" >>"$4"
            cesf_rc=0
        fi
    done <"$2"
    rm -f "$4.sid" "$4.all" "$4.cls"
    return "$cesf_rc"
}

# coresight_etr_foreign_sources <sysfs-root> <etr-dir> <own-source-name>
# Print, space separated, every CoreSight source other than <own-source-name>
# whose enable_source reads 1 and whose output connections reach <etr-dir>
# (coresight_find_sink). Such a source keeps the ETR in a sysfs session of
# another owner, so a test must leave it alone without opening the sink:
# every open of a sink in a sysfs session stops and restarts it. Return 0
# when one was found, 1 when none.
coresight_etr_foreign_sources() {
    cefs_want=$(CDPATH='' cd "$2" && pwd -P) || return 1
    cefs_found=""
    for cefs_flag in "$1"/*/enable_source; do
        [ -r "$cefs_flag" ] || continue
        cefs_src=${cefs_flag%/enable_source}
        [ "${cefs_src##*/}" != "$3" ] || continue
        [ "$(cat "$cefs_flag" 2>/dev/null)" = 1 ] || continue
        coresight_find_sink "$cefs_src" /dev "" "$cefs_want" >/dev/null 2>&1 || continue
        cefs_found="$cefs_found ${cefs_src##*/}"
    done
    [ -n "$cefs_found" ] || return 1
    printf '%s\n' "${cefs_found# }"
}

# coresight_etr_drop_idle_buffer <etr-dir> <evidence-dir>
# Free the sysfs buffer a stopped ETR still holds from a session that was
# never read (another suite, or a failed case), so the next enable allocates
# its own buffer and logs the allocation line: tmc_etr_get_sysfs_buffer
# reuses a held buffer of the same size without allocating, and only a read
# of a sink that is not in a sysfs session frees it (tmc_read_unprepare_etr).
# The stale data is read once to <evidence-dir>/stale-buffer.bin, then the
# device is opened again, which must fail with EINVAL (no sysfs_buf,
# tmc_read_prepare_etr). Sets CORESIGHT_ETR_DROP_REASON. Return 0 when no
# buffer is held afterwards, 2 when another owner holds the ETR (a second
# read still succeeds, so a source of another session keeps the sink in a
# sysfs session although enable_sink is 0, or another reader has the device
# open: EBUSY), 1 when enable_sink is not 0 or the read failed another way.
# Callers first rule out enabled sources reaching the ETR
# (coresight_etr_foreign_sources), so the second read is the fallback for a
# source without an enable_source flag; it stops and restarts that session.
coresight_etr_drop_idle_buffer() {
    cedb_etr=${1##*/}
    CORESIGHT_ETR_DROP_REASON=""
    if [ "$(cat "$1/enable_sink" 2>/dev/null)" != 0 ]; then
        CORESIGHT_ETR_DROP_REASON="enable_sink is not 0"
        log_warn "$cedb_etr: $CORESIGHT_ETR_DROP_REASON, a buffer it holds is left in place"
        return 1
    fi
    cedb_held=""
    cedb_out="$2/stale-buffer.bin"
    for cedb_try in 1 2; do
        [ "$cedb_try" -eq 1 ] || cedb_out="$2/stale-buffer-recheck.bin"
        if run_with_managed_timeout 60 "$2" coresight-drop env LC_ALL=C cat "/dev/$cedb_etr" \
            >"$cedb_out" 2>"$2/stale-buffer.err"; then
            if [ "$cedb_try" -eq 2 ]; then
                CORESIGHT_ETR_DROP_REASON="a second read still returned $(wc -c <"$cedb_out" | tr -d ' ') bytes, so a source of another session keeps it in a sysfs session (the two reads stopped and restarted that session's sink)"
                log_warn "$cedb_etr: $CORESIGHT_ETR_DROP_REASON"
                return 2
            fi
            cedb_held=$(wc -c <"$2/stale-buffer.bin" | tr -d ' ')
            continue
        fi
        if grep -q 'Invalid argument' "$2/stale-buffer.err" 2>/dev/null; then
            rm -f "$2/stale-buffer-recheck.bin"
            if [ -n "$cedb_held" ]; then
                log_info "$cedb_etr held a buffer from an unread session: read $cedb_held bytes, and a second open returns EINVAL, so it is freed and this capture allocates its own"
            else
                rm -f "$2/stale-buffer.bin"
                log_info "$cedb_etr holds no buffer (reading it returns EINVAL), this capture allocates a new one"
            fi
            return 0
        fi
        if grep -q 'Device or resource busy' "$2/stale-buffer.err" 2>/dev/null; then
            CORESIGHT_ETR_DROP_REASON="another reader has /dev/$cedb_etr open (EBUSY)"
            log_warn "$cedb_etr: $CORESIGHT_ETR_DROP_REASON"
            return 2
        fi
        CORESIGHT_ETR_DROP_REASON="reading the stopped sink failed: $(tail -n 1 "$2/stale-buffer.err" 2>/dev/null)"
        log_warn "$cedb_etr: $CORESIGHT_ETR_DROP_REASON"
        return 1
    done
    return 1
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

# coresight_stm_wrap_check <trace-file> <buffer-bytes> <stm-trace-id>
# Check an ETR read taken after far more STM data than the buffer holds: the
# buffer must have wrapped, so the read is exactly <buffer-bytes> long
# (coresight-tmc-etr.c reports the whole ring once it is full), and the
# decoded formatter frames must carry data for the STM trace ID. Prints one
# line with the sizes and the trace IDs seen. Return 0 when both hold, 1 on a
# size mismatch, 2 when the STM trace ID is missing from the frames.
coresight_stm_wrap_check() {
    csw_got=$(wc -c <"$1" | tr -d '[:space:]')
    csw_ids=$(coresight_frame_id_bytes "$1" | tr '\n' ';')
    csw_bytes=$(printf '%s\n' "$csw_ids" | tr ';' '\n' | awk -v id="$3" '$1 == id { print $2 + 0 }')
    if [ "$csw_got" -ne "$2" ]; then
        printf 'read %s bytes, expected exactly the %s byte buffer once wrapped (trace IDs and bytes: %s)\n' "$csw_got" "$2" "${csw_ids:-none}"
        return 1
    fi
    if [ -z "$csw_bytes" ] || [ "$csw_bytes" -le 0 ]; then
        printf 'read %s bytes but no data for the STM trace ID %s (trace IDs and bytes: %s)\n' "$csw_got" "$3" "${csw_ids:-none}"
        return 2
    fi
    printf 'read %s bytes (wrapped), %s bytes for the STM trace ID %s (trace IDs and bytes: %s)\n' "$csw_got" "$csw_bytes" "$3" "$csw_ids"
}
