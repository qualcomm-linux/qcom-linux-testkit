#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Helpers for the dual TMC-ETR concurrency suite. Needs functestlib.sh and
# coresight_common.sh to be sourced first.

# dual_etr_list <sysfs-root> <dev-root>
# Print the name of every TMC-ETR with a readable enable_sink and a character
# device, in name order.
dual_etr_list() {
    del_found=1
    for del_dir in "$1"/*/buf_modes_available; do
        [ -e "$del_dir" ] || continue
        del_dir=${del_dir%/buf_modes_available}
        [ -r "$del_dir/enable_sink" ] || continue
        [ -c "$2/${del_dir##*/}" ] || continue
        printf '%s\n' "${del_dir##*/}"
        del_found=0
    done
    return "$del_found"
}

# dual_etr_pick <sysfs-root> <etr-names> <list-a> <list-b>
# Find two different ETRs and two different sources for a routed
# coresight_multi_capture ("<src>=<etr>" entries): a source of <list-a> that
# reaches the first ETR and a source of <list-b> that reaches the second. The
# kernel binds a sysfs source to the first activated sink on its output
# connections when the source is enabled (coresight_find_activated_sysfs_sink)
# and keeps that path afterwards, so each source is modelled with only its own
# ETR activated, plus any sink another user has already activated
# (coresight_active_sink_for). Print "<etr-a> <etr-b> <src-a> <src-b>", return
# 1 when no such pair exists.
dual_etr_pick() {
    dep_root=$1
    dep_busy=""
    for dep_f in "$dep_root"/*/enable_sink; do
        [ -r "$dep_f" ] || continue
        dep_d=${dep_f%/enable_sink}
        case " $2 " in
            *" ${dep_d##*/} "*) continue ;;
        esac
        [ "$(cat "$dep_f" 2>/dev/null)" = 1 ] && dep_busy="$dep_busy ${dep_d##*/}"
    done
    # One reachability walk per source and ETR, "<etr> <source>" per hit.
    # shellcheck disable=SC2086 # Space-separated names.
    dep_all=$(printf '%s\n' $3 $4 | sort -u)
    dep_reach=$(for dep_e in $2; do
                    for dep_s in $dep_all; do
                        dep_got=$(coresight_active_sink_for "$dep_root/$dep_s" "$dep_e$dep_busy") || continue
                        [ "$dep_got" = "$dep_e" ] && printf '%s %s\n' "$dep_e" "$dep_s"
                    done
                done | sort -u)
    for dep_e1 in $2; do
        for dep_e2 in $2; do
            [ "$dep_e1" != "$dep_e2" ] || continue
            for dep_a in $3; do
                printf '%s\n' "$dep_reach" | grep -qx "$dep_e1 $dep_a" || continue
                for dep_b in $4; do
                    [ "$dep_b" != "$dep_a" ] || continue
                    if printf '%s\n' "$dep_reach" | grep -qx "$dep_e2 $dep_b"; then
                        printf '%s %s %s %s\n' "$dep_e1" "$dep_e2" "$dep_a" "$dep_b"
                        return 0
                    fi
                done
            done
        done
    done
    return 1
}

# dual_etr_select <sysfs-root> <etr-names> <stm-name|""> <cpu-source-names>
# Choose the routed source pair for a two-ETR capture: the STM and a CPU
# ETM/ETE when an STM is usable, else two CPU sources (dual_etr_pick). Print
# "<etr-a> <etr-b> <src-a> <src-b> <stm-cpu|cpu-cpu>". With no pair, print the
# reason with the ETRs and sources seen, and return 1.
dual_etr_select() {
    if [ -n "$3" ] && des_p=$(dual_etr_pick "$1" "$2" "$3" "$4"); then
        printf '%s stm-cpu\n' "$des_p"
        return 0
    fi
    if des_p=$(dual_etr_pick "$1" "$2" "$4" "$4"); then
        printf '%s cpu-cpu\n' "$des_p"
        return 0
    fi
    des_busy=""
    for des_f in "$1"/*/enable_sink; do
        [ "$(cat "$des_f" 2>/dev/null)" = 1 ] || continue
        des_d=${des_f%/enable_sink}
        des_busy="$des_busy ${des_d##*/}"
    done
    printf 'No two trace sources reach different ETRs, each with only its own ETR activated (ETRs: %s; STM: %s; CPU sources: %s; sinks already activated:%s)\n' "$2" "${3:-none}" "${4:-none}" "${des_busy:- none}"
    return 1
}

# dual_etr_routed_capture <sysfs-root> <dev-root> <outdir> <etr-a> <etr-b> <src-a> <src-b> <buffer-size> <restore-file> <workload> <stm-messages> <tpdm-writes>
# Set both ETR buffers to <buffer-size> (the original values recorded in
# <restore-file> for coresight_etr_restore_buffers), trace <src-a> into
# <etr-a> and <src-b> into <etr-b> at the same time with routed
# coresight_multi_capture entries, and judge the two captures with
# dual_etr_check. Logs stdout, the capture log is also in <outdir>/capture.log.
# <outdir>/verdicts.txt receives "PASS|FAIL|SKIP <message>" lines: the
# dual_etr_check verdicts, or one SKIP when a component was busy (return 4)
# or one FAIL when the capture failed (return 1). Return 0 when judged.
dual_etr_routed_capture() {
    drc_dir=$3
    mkdir -p "$drc_dir" || { echo "Cannot create $drc_dir"; return 1; }
    : >"$drc_dir/verdicts.txt" || return 1
    for drc_e in "$4" "$5"; do
        if ! coresight_etr_set_buffer "$1/$drc_e" "$8" "$9"; then
            printf 'FAIL %s rejected buffer_size=%s (reads %s)\n' "$drc_e" "$8" "$(cat "$1/$drc_e/buffer_size" 2>/dev/null)" >"$drc_dir/verdicts.txt"
            cat "$drc_dir/verdicts.txt"
            return 1
        fi
    done
    drc_cap=$(coresight_sink_capacity "$1/$4") || drc_cap=0
    echo "$6 -> $4 and $7 -> $5 concurrently, workload ${10}, stm-messages ${11}, buffer $drc_cap bytes"
    coresight_multi_capture "$1" "$2" "$drc_dir" "$1/$4 $1/$5" "$6=$4 $7=$5" "${10}" "${11}" "${12}" >"$drc_dir/capture.log" 2>&1
    drc_rc=$?
    cat "$drc_dir/capture.log"
    case "$drc_rc" in
        0) ;;
        4)
            printf 'SKIP capture did not run: %s\n' "$(tail -n 1 "$drc_dir/capture.log")" >"$drc_dir/verdicts.txt"
            return 4
            ;;
        *)
            printf 'FAIL concurrent capture of %s into %s and %s into %s failed: %s, see %s\n' "$6" "$4" "$7" "$5" "$(tail -n 1 "$drc_dir/capture.log")" "$drc_dir" >"$drc_dir/verdicts.txt"
            return 1
            ;;
    esac
    dual_etr_check "$drc_dir" "$4" "$5" "$6" "$7" "$drc_cap"
    return 0
}

# dual_etr_record_verdicts <label> <outdir> <description>
# Record every "PASS|FAIL|SKIP <message>" line of <outdir>/verdicts.txt, left
# by dual_etr_routed_capture, as "[<label>] <message>" with
# test_result_record. A missing or empty file is recorded as a FAIL naming
# <description>. Return 0 when the capture was judged, 4 when it did not run
# (a SKIP line), 1 when no verdict was left.
dual_etr_record_verdicts() {
    if [ ! -s "$2/verdicts.txt" ]; then
        test_result_record FAIL "[$1] the routed capture of $3 left no verdicts in $2"
        return 1
    fi
    while read -r drv_st drv_msg; do
        test_result_record "$drv_st" "[$1] $drv_msg"
    done <"$2/verdicts.txt"
    if grep -q '^SKIP' "$2/verdicts.txt"; then
        return 4
    fi
    return 0
}

# time_budget_fits <start-s> <budget-s> <longest-step-s>
# Run-time guard for loops that must publish a verdict before an external
# timeout. Print the seconds used since <start-s> (a get_monotonic_seconds
# reading) and return 0 when another step as long as <longest-step-s> still
# ends before <budget-s> seconds of run time, 1 when it could not.
time_budget_fits() {
    tbf_used=$(($(get_monotonic_seconds) - $1))
    printf '%s\n' "$tbf_used"
    [ $((tbf_used + $3)) -lt "$2" ]
}

# dual_etr_toggle_worker <sink-dir> <iterations> <go-file> <result-file> <other-sink-dir>
# Write enable_sink 1 then 0 <iterations> times with a readback after each
# write, once <go-file> exists. <result-file> receives "ok <n> overlap <m>"
# (m counts iterations that saw the other sink enabled at the same time) or
# "fail <iteration> <step> <readback>".
dual_etr_toggle_worker() {
    detw_i=0
    detw_ov=0
    detw_wait=0
    while [ ! -e "$3" ] && [ "$detw_wait" -lt 200000 ]; do
        detw_wait=$((detw_wait + 1))
    done
    while [ "$detw_i" -lt "$2" ]; do
        detw_i=$((detw_i + 1))
        if ! printf '1\n' >"$1/enable_sink" 2>/dev/null; then
            printf 'fail %s write-1 rejected\n' "$detw_i" >"$4"
            return 1
        fi
        detw_rb=$(cat "$1/enable_sink" 2>/dev/null)
        if [ "$detw_rb" != 1 ]; then
            printf 'fail %s readback-after-1 %s\n' "$detw_i" "${detw_rb:-unreadable}" >"$4"
            return 1
        fi
        [ "$(cat "$5/enable_sink" 2>/dev/null)" != 1 ] || detw_ov=$((detw_ov + 1))
        if ! printf '0\n' >"$1/enable_sink" 2>/dev/null; then
            printf 'fail %s write-0 rejected\n' "$detw_i" >"$4"
            return 1
        fi
        detw_rb=$(cat "$1/enable_sink" 2>/dev/null)
        if [ "$detw_rb" != 0 ]; then
            printf 'fail %s readback-after-0 %s\n' "$detw_i" "${detw_rb:-unreadable}" >"$4"
            return 1
        fi
    done
    printf 'ok %s overlap %s\n' "$detw_i" "$detw_ov" >"$4"
}

# dual_etr_toggle <etr-dir-0> <etr-dir-1> <iterations> <outdir>
# Toggle both ETR sinks from two workers that start together. Return 0 when
# both finished every iteration with correct readbacks and both end disabled,
# 1 on a failure (details on stdout, including a "toggle overlap total: N"
# line counting iterations that saw the other sink enabled), 4 when a sink is already enabled.
dual_etr_toggle() {
    dt_a=$1
    dt_b=$2
    for dt_s in "$dt_a" "$dt_b"; do
        if [ "$(cat "$dt_s/enable_sink" 2>/dev/null)" != 0 ]; then
            echo "Sink ${dt_s##*/} is not idle, leave existing tracing untouched"
            return 4
        fi
    done
    rm -f "$4/go" "$4/toggle-a.txt" "$4/toggle-b.txt"
    dual_etr_toggle_worker "$dt_a" "$3" "$4/go" "$4/toggle-a.txt" "$dt_b" &
    dt_pa=$!
    dual_etr_toggle_worker "$dt_b" "$3" "$4/go" "$4/toggle-b.txt" "$dt_a" &
    dt_pb=$!
    : >"$4/go"
    dt_rc=0
    if ! wait_pids_bounded 120 "$4/toggle-workers.txt" "$dt_pa" "$dt_pb"; then
        echo "A toggle worker did not finish within 120 s, see $4/toggle-workers.txt"
        dt_rc=1
    fi
    for dt_r in a b; do
        if [ "$dt_r" = a ]; then dt_n=${dt_a##*/}; else dt_n=${dt_b##*/}; fi
        echo "toggle $dt_n: $(cat "$4/toggle-$dt_r.txt" 2>/dev/null || printf 'no result')"
        case "$(cat "$4/toggle-$dt_r.txt" 2>/dev/null)" in
            "ok $3 "*) ;;
            *) dt_rc=1 ;;
        esac
    done
    dt_ov=0
    for dt_r in a b; do
        dt_o=$(sed -n 's/^ok [0-9]* overlap \([0-9]*\)$/\1/p' "$4/toggle-$dt_r.txt" 2>/dev/null)
        dt_ov=$((dt_ov + ${dt_o:-0}))
    done
    echo "toggle overlap total: $dt_ov"
    for dt_s in "$dt_a" "$dt_b"; do
        if [ "$(cat "$dt_s/enable_sink" 2>/dev/null)" != 0 ]; then
            echo "Sink ${dt_s##*/} reads $(cat "$dt_s/enable_sink" 2>/dev/null) after the toggling"
            printf '0\n' >"$dt_s/enable_sink" 2>/dev/null || true
            dt_rc=1
        fi
    done
    return "$dt_rc"
}

# dual_etr_check <outdir> <etr-a> <etr-b> <src-a> <src-b> <capacity>
# Judge one coresight_multi_capture that routed <src-a> to <etr-a> and <src-b>
# to <etr-b>. Each CPU source's ID must carry data with an alignment sync
# packet in its own ETR, an STM at least the bytes written (any data when its
# ETR wrapped), a TPDM any data in its ETR, and no source's ID, nor the main
# ID of a TPDM ETR, may carry bytes in the other ETR. Prints the per-ID tables
# to stdout and writes "PASS|FAIL <message>" verdict lines to
# <outdir>/verdicts.txt. Return 1 when any check failed.
dual_etr_check() {
    dc_out=$1
    dc_cap=${6:-0}
    dc_rc=0
    : >"$dc_out/verdicts.txt"
    coresight_frame_id_summary "$dc_out/$2.bin" >"$dc_out/$2-ids.txt"
    coresight_frame_id_summary "$dc_out/$3.bin" >"$dc_out/$3-ids.txt"
    log_info "[sources] columns: source trace_id cpu"
    log_file_with_label sources "$dc_out/sources.txt" 40
    for dc_e in "$2" "$3"; do
        log_info "[ids-$dc_e] $(wc -c <"$dc_out/$dc_e.bin" | tr -d ' ') bytes captured (buffer $dc_cap), columns: trace_id bytes async"
        log_file_with_label "ids-$dc_e" "$dc_out/$dc_e-ids.txt" 40
    done
    dc_dup=$(awk '$2 != "-" { print $2 }' "$dc_out/sources.txt" | sort | uniq -d | tr '\n' ' ')
    if [ -n "$dc_dup" ]; then
        printf 'FAIL Sources share trace IDs %s, their data cannot be told apart: %s\n' "$dc_dup" "$(tr '\n' ';' <"$dc_out/sources.txt")" >>"$dc_out/verdicts.txt"
        dc_rc=1
    fi
    for dc_pair in "$4 $2 $3" "$5 $3 $2"; do
        # shellcheck disable=SC2086 # Source, own ETR, other ETR.
        set -- $dc_pair
        dc_src=$1
        dc_own=$2
        dc_oth=$3
        dc_id=$(awk -v n="$dc_src" '$1 == n { print $2 }' "$dc_out/sources.txt")
        dc_cpu=$(awk -v n="$dc_src" '$1 == n { print $3 }' "$dc_out/sources.txt")
        dc_obytes=$(wc -c <"$dc_out/$dc_own.bin" | tr -d ' ')
        case "$dc_src" in
            tpdm*)
                dc_main=$(awk '$2 > m { m = $2; id = $1 } END { print id }' "$dc_out/$dc_own-ids.txt")
                if [ -z "$dc_main" ]; then
                    printf 'FAIL %s (TPDM) left no trace data in %s (%s bytes captured), expected integration_test data\n' "$dc_src" "$dc_own" "$dc_obytes" >>"$dc_out/verdicts.txt"
                    dc_rc=1
                    continue
                fi
                dc_leak=$(coresight_id_bytes "$dc_out/$dc_oth-ids.txt" "$dc_main")
                if [ "$dc_leak" -gt 0 ]; then
                    printf 'FAIL %s (TPDM) main trace ID %s of %s also has %s bytes in %s\n' "$dc_src" "$dc_main" "$dc_own" "$dc_leak" "$dc_oth" >>"$dc_out/verdicts.txt"
                    dc_rc=1
                else
                    printf 'PASS %s (TPDM) data in %s under trace ID %s (%s bytes), none of that ID in %s\n' "$dc_src" "$dc_own" "$dc_main" "$(coresight_id_bytes "$dc_out/$dc_own-ids.txt" "$dc_main")" "$dc_oth" >>"$dc_out/verdicts.txt"
                fi
                continue
                ;;
        esac
        if [ -z "$dc_id" ] || [ "$dc_id" = - ]; then
            printf 'FAIL %s reported no trace ID while enabled, its data in %s cannot be identified\n' "$dc_src" "$dc_own" >>"$dc_out/verdicts.txt"
            dc_rc=1
            continue
        fi
        dc_line=$(awk -v id="$dc_id" '$1 == id' "$dc_out/$dc_own-ids.txt")
        dc_bytes=$(printf '%s\n' "$dc_line" | awk '{ print $2 + 0 }')
        dc_async=$(printf '%s\n' "$dc_line" | awk '{ print $3 + 0 }')
        if [ "$dc_cpu" != - ]; then
            if [ "$dc_bytes" -gt 0 ] && [ "$dc_async" -eq 1 ]; then
                printf 'PASS %s (CPU %s, trace ID %s) has %s bytes with a synchronization packet in %s\n' "$dc_src" "$dc_cpu" "$dc_id" "$dc_bytes" "$dc_own" >>"$dc_out/verdicts.txt"
            else
                printf 'FAIL %s (CPU %s, trace ID %s) has %s bytes with async=%s in %s (%s bytes captured), expected data and a synchronization packet\n' "$dc_src" "$dc_cpu" "$dc_id" "$dc_bytes" "$dc_async" "$dc_own" "$dc_obytes" >>"$dc_out/verdicts.txt"
                dc_rc=1
            fi
        else
            dc_written=$(head -n 1 "$dc_out/stm-written.txt" 2>/dev/null)
            case "$dc_written" in
                ''|*[!0-9]*) dc_written=0 ;;
            esac
            if [ "$dc_written" -gt 0 ] && [ "$dc_bytes" -ge "$dc_written" ]; then
                printf 'PASS %s (trace ID %s) has %s bytes in %s for %s bytes written\n' "$dc_src" "$dc_id" "$dc_bytes" "$dc_own" "$dc_written" >>"$dc_out/verdicts.txt"
            elif [ "$dc_written" -gt 0 ] && [ "$dc_cap" -gt 0 ] && [ "$dc_obytes" -ge "$dc_cap" ] && [ "$dc_bytes" -gt 0 ]; then
                printf 'PASS %s (trace ID %s) has %s bytes in %s, which filled its %s-byte buffer and wrapped, so fewer than the %s bytes written can remain\n' "$dc_src" "$dc_id" "$dc_bytes" "$dc_own" "$dc_cap" "$dc_written" >>"$dc_out/verdicts.txt"
            else
                printf 'FAIL %s (trace ID %s) has %s bytes in %s for %s bytes written, STM data was lost with two ETRs active\n' "$dc_src" "$dc_id" "$dc_bytes" "$dc_own" "$dc_written" >>"$dc_out/verdicts.txt"
                dc_rc=1
            fi
        fi
        dc_leak=$(coresight_id_bytes "$dc_out/$dc_oth-ids.txt" "$dc_id")
        if [ "$dc_leak" -gt 0 ]; then
            printf 'FAIL %s trace ID %s also has %s bytes in %s, the ETRs are not isolated\n' "$dc_src" "$dc_id" "$dc_leak" "$dc_oth" >>"$dc_out/verdicts.txt"
            dc_rc=1
        else
            printf 'PASS %s trace ID %s has no data in %s\n' "$dc_src" "$dc_id" "$dc_oth" >>"$dc_out/verdicts.txt"
        fi
    done
    return "$dc_rc"
}
