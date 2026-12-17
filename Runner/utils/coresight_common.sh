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
# Restore only source/sink controls owned by this capture. Return 1 on failure.
coresight_restore() {
    cs_restore_rc=0
    if [ "$cs_source_changed" = 1 ]; then
        coresight_write "$cs_source/enable_source" 0 || cs_restore_rc=1
    fi
    if [ "$cs_sink_changed" = 1 ]; then
        coresight_write "$cs_sink/enable_sink" 0 || cs_restore_rc=1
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
    trap 'cs_rc=$?
        trap - 0
        managed_timeout_cancel_bounded 2 || cs_rc=1
        if ! coresight_restore; then
            echo "CoreSight restoration failed, source=$cs_source sink=$cs_sink" >&2
            cs_rc=1
        fi
        exit "$cs_rc"' 0
    trap 'exit 1' HUP INT TERM
    echo "source=$cs_source sink=$cs_sink cpu=$cs_cpu"
    printf '%s\n' "$cs_pair" >"$cs_out/route.txt" || exit 1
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

# Qualcomm Trigger Generation Unit (TGU, drivers/hwtracing/qcom/tgu.c).
# The dataset registers are exposed under step<N>_<kind>/reg<M>, plus
# step<N>_condition_select/default. Stores only update a shadow table that
# the driver programs into hardware when enable_tgu is set.
TGU_DRIVER="qcom-tgu"
TGU_CONDITION_DECODE_NOT="0x1000000"

# tgu_dataset_files <tgu-device-dir>
# Prints the dataset register paths relative to the device, one per line.
# Returns 1 when the device exposes none.
tgu_dataset_files() {
    tdf_found=1
    for tdf_file in "$1"/step*_*/*; do
        [ -f "$tdf_file" ] || continue
        printf '%s\n' "${tdf_file#"$1"/}"
        tdf_found=0
    done
    return "$tdf_found"
}

# tgu_dataset_layout <tgu-device-dir>
# Checks the dataset groups against the TGU sysfs ABI: steps numbered from 0,
# every step with the same groups and register counts, numbered registers
# contiguous from reg0 and within the hardware limits (8 steps, 18 priority,
# 4 condition decode, 4 condition select plus default, 2 timer and 2 counter
# registers), all four priority groups or none, and a condition select
# default in every step. Prints "steps=N priority=R decode=D select=S
# timer=T counter=C" followed by one "problem: ..." line per violation.
# Returns 0 when the layout is valid and 1 otherwise.
tgu_dataset_layout() {
    tgu_dataset_files "$1" | awk -F/ '
        function problem(msg) { print "problem: " msg; bad = 1 }
        {
            g = $1; f = $2
            if (g !~ /^step[0-9]+_/) { problem("unexpected group " g); next }
            s = substr(g, 5) + 0
            k = g; sub(/^step[0-9]+_/, "", k)
            if (!(s in steps)) { steps[s] = 1; nsteps++ }
            if (s > maxs) maxs = s
            if (!(k in kinds)) { kinds[k] = 1; kindlist[++nk] = k }
            seen[s, k] = 1
            if (f == "default") { def[s, k] = 1; next }
            if (f !~ /^reg[0-9]+$/) { problem("unexpected attribute " $0); next }
            r = substr(f, 4) + 0
            n[s, k]++
            if (r + 1 > top[s, k]) top[s, k] = r + 1
        }
        END {
            if (!nsteps) { print "steps=0"; print "problem: no dataset groups exposed"; exit 1 }
            limit["priority0"] = limit["priority1"] = limit["priority2"] = limit["priority3"] = 18
            limit["condition_decode"] = 4; limit["condition_select"] = 4
            limit["timer"] = 2; limit["counter"] = 2
            if (maxs > 7) problem("step" maxs " exceeds the 8 steps the TGU supports")
            for (s = 0; s <= maxs; s++)
                if (!(s in steps)) problem("step" s " is missing below step" maxs)
            npri = 0
            for (i = 1; i <= nk; i++) {
                k = kindlist[i]
                if (!(k in limit)) { problem("unknown group kind " k); continue }
                if (k ~ /^priority/) npri++
                for (s = 0; s <= maxs; s++) {
                    if (!(s in steps)) continue
                    if (!((s, k) in seen)) { problem("step" s " lacks " k); continue }
                    if (n[s, k] + 0 != top[s, k] + 0)
                        problem("step" s "_" k " registers are not contiguous from reg0")
                    if (top[s, k] > limit[k])
                        problem("step" s "_" k " has " top[s, k] " registers, at most " limit[k])
                    if (n[s, k] + 0 != n[0, k] + 0)
                        problem("step" s "_" k " has " n[s, k] + 0 " registers, step0 has " n[0, k] + 0)
                    if (k == "condition_select" && !((s, k) in def))
                        problem("step" s "_condition_select has no default register")
                }
            }
            if (npri && npri != 4) problem(npri " of the 4 priority groups are exposed")
            if (!("condition_select" in kinds)) problem("no condition_select group is exposed")
            printf "steps=%d priority=%d decode=%d select=%d timer=%d counter=%d\n", maxs + 1,
                n[0, "priority0"], n[0, "condition_decode"], n[0, "condition_select"],
                n[0, "timer"], n[0, "counter"]
            exit bad
        }'
}

# tgu_dataset_save <tgu-device-dir> <output-file>
# Saves "relative-path value" for every dataset register. Returns 1 when a
# register cannot be read or the output cannot be written.
tgu_dataset_save() {
    tds_dev="$1"
    : >"$2" || return 1
    tgu_dataset_files "$tds_dev" >"$2.files" || { rm -f "$2.files"; return 1; }
    tds_rc=0
    while IFS= read -r tds_rel; do
        tds_val=$(cat "$tds_dev/$tds_rel" 2>/dev/null) || { tds_rc=1; continue; }
        printf '%s %s\n' "$tds_rel" "$tds_val" >>"$2" || tds_rc=1
    done <"$2.files"
    rm -f "$2.files"
    return "$tds_rc"
}

# tgu_dataset_restore <tgu-device-dir> <saved-file>
# Writes back every value saved by tgu_dataset_save and verifies the
# read-back. Prints each register that could not be restored. Returns 1 when
# any register differs afterwards.
tgu_dataset_restore() {
    tdr_rc=0
    while read -r tdr_rel tdr_val; do
        [ -n "$tdr_rel" ] || continue
        if ! (printf '%s\n' "$tdr_val" >"$1/$tdr_rel") 2>/dev/null ||
           [ "$(cat "$1/$tdr_rel" 2>/dev/null)" != "$tdr_val" ]; then
            printf '%s\n' "$tdr_rel"
            tdr_rc=1
        fi
    done <"$2"
    return "$tdr_rc"
}

# tgu_dataset_check_reset <tgu-device-dir>
# Verifies that every dataset register holds the value reset_tgu sets: the
# NOT condition (0x1000000) for condition decode registers and 0x0 for all
# others. Prints each register that differs. Returns 1 on any difference.
tgu_dataset_check_reset() {
    tdc_rc=0
    for tdc_rel in $(tgu_dataset_files "$1"); do
        case "$tdc_rel" in
            *_condition_decode/*) tdc_want="$TGU_CONDITION_DECODE_NOT" ;;
            *) tdc_want="0x0" ;;
        esac
        tdc_got=$(cat "$1/$tdc_rel" 2>/dev/null || printf 'unreadable')
        if [ "$tdc_got" != "$tdc_want" ]; then
            printf '%s=%s expected %s\n' "$tdc_rel" "$tdc_got" "$tdc_want"
            tdc_rc=1
        fi
    done
    return "$tdc_rc"
}

# tgu_bound_device <dt-node>
# Prints the device created for a qcom,tgu node. Returns 0 when it is bound
# to qcom-tgu, 1 when it exists but is unbound or bound elsewhere, and 2 when
# no device was created for the node.
tgu_bound_device() {
    tbd_any=""
    for tbd_dev in $(find_device_for_dt_node "$1" 2>/dev/null); do
        [ -n "$tbd_any" ] || tbd_any="$tbd_dev"
        if [ "$(platform_device_driver_name "$tbd_dev" 2>/dev/null)" = "$TGU_DRIVER" ]; then
            printf '%s\n' "$tbd_dev"
            return 0
        fi
    done
    [ -n "$tbd_any" ] || return 2
    printf '%s\n' "$tbd_any"
    return 1
}
