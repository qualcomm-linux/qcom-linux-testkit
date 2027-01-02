#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# CoreSight source x sink matrix helpers. Source this after functestlib.sh and
# coresight_common.sh.

# csm_sinks_for <source-dir> <dev-root>
# Print the name of every sink reachable from a source through the output
# connections, one per line, sorted and unique. A sink is a device with a
# readable enable_sink and a character device under <dev-root>. Traversal
# continues past a sink, so an ETR behind an ETF that is also a link is found.
csm_sinks_for() (
    css_dev=$(CDPATH='' cd "$1" && pwd -P) || exit 0
    css_devs=$2
    css_walk() (
        cw_node=$(CDPATH='' cd "$1" && pwd -P) || return 0
        case "|$2|" in
            *"|$cw_node|"*) return 0 ;;
        esac
        if [ "$cw_node" != "$css_dev" ] && [ -r "$cw_node/enable_sink" ] &&
           [ -c "$css_devs/${cw_node##*/}" ]; then
            printf '%s\n' "${cw_node##*/}"
        fi
        for cw_link in "$cw_node"/connections/out:* "$cw_node"/out:*; do
            [ -d "$cw_link" ] || continue
            css_walk "$cw_link" "$2|$cw_node"
        done
    )
    css_walk "$css_dev" "" | sort -u
)

# csm_enumerate <sysfs-root> <include-tpdm 0|1> [dev-root]
# Print "<name>|<kind>|<cpu>" for every trace source of the matrix: CPU trace
# sources on schedulable CPUs (kind etm, ETMv4 or ETE), STM sources with an STM
# class device (kind stm, cpu -) and, only when asked, TPDM sources (kind tpdm).
csm_enumerate() {
    coresight_cpu_sources "$1" | while read -r cse_name cse_cpu; do
        printf '%s|etm|%s\n' "$cse_name" "$cse_cpu"
    done
    for cse_dev in "$1"/stm*; do
        [ -r "$cse_dev/enable_source" ] || continue
        [ -c "${3:-/dev}/${cse_dev##*/}" ] || continue
        printf '%s|stm|-\n' "${cse_dev##*/}"
    done
    [ "${2:-0}" = 1 ] || return 0
    for cse_dev in "$1"/tpdm*; do
        [ -r "$cse_dev/enable_source" ] || continue
        printf '%s|tpdm|-\n' "${cse_dev##*/}"
    done
}

# csm_fail <dir> <message>
# Save the failure reason of a pair run and print it.
csm_fail() {
    printf '%s\n' "$2" >"$1/reason.txt"
    printf '  FAIL: %s\n' "$2"
}

# csm_pair_run <sysfs-root> <dev-root> <source> <kind> <cpu> <sink> <dir> <workload> <stm-messages> [decode-bytes]
# One matrix pair: reset, enable the sink, enable the source, generate
# activity (a pinned CPU loop for etm, STM class device writes for stm, TPDM
# integration_test writes for tpdm), disable, read the sink and require
# enable readbacks and data that carries the source's trace ID. With
# [decode-bytes] above 0 only the first [decode-bytes] of the capture, in
# whole formatter frames, are decoded (coresight_frame_decode): a capture
# that did not fill its buffer starts with the source's first packets, so
# the trace ID and the alignment synchronization packet are checked in that
# window while a multi-megabyte ETR buffer no longer costs minutes per pair.
# Every command is printed as a "run:" line before it runs, and every step
# with its result after it. Restores the controls it owns on every exit. The
# failure reason is saved in <dir>/reason.txt and the summary in
# <dir>/summary.txt.
# Return 0 pair works, 1 failure, 4 a component is already active.
csm_pair_run() (
    cp_root=$1
    cp_devs=$2
    cp_name=$3
    cp_kind=$4
    cp_cpu=$5
    cp_sink=$6
    cp_dir=$7
    cp_work=$8
    cp_msgs=$9
    cp_decode_max=${10:-0}
    cp_src="$cp_root/$cp_name"
    cp_snk="$cp_root/$cp_sink"
    mkdir -p "$cp_dir" || exit 1
    rm -f "$cp_dir/reason.txt"
    for cp_flag in "$cp_src/enable_source" "$cp_snk/enable_sink"; do
        cp_val=$(cat "$cp_flag" 2>/dev/null) || cp_val=unreadable
        if [ "$cp_val" != 0 ]; then
            echo "  busy: $cp_flag=$cp_val, existing tracing is left untouched"
            exit 4
        fi
    done
    cp_src_on=0
    cp_snk_on=0
    cp_idle=""
    cp_rc=0
    trap 'cp_rc=$?
        trap - 0
        managed_timeout_cancel_bounded 2 || cp_rc=1
        [ "$cp_src_on" -ne 1 ] || { printf 0 >"$cp_src/enable_source" 2>/dev/null || cp_rc=1; }
        [ "$cp_snk_on" -ne 1 ] || { printf 0 >"$cp_snk/enable_sink" 2>/dev/null || cp_rc=1; }
        if [ -n "$cp_idle" ] && ! cpuidle_restore "$cp_idle"; then
            echo "  cpuidle restore failed, see $cp_idle" >&2
            cp_rc=1
        fi
        exit "$cp_rc"' 0
    trap 'exit 1' HUP INT TERM
    echo "  pair $cp_name ($cp_kind) -> $cp_sink"
    # 1. reset, then the pair must start with both controls off
    # shellcheck disable=SC2034 # Read by cs_global_reset.
    CS_BASE=$cp_root
    if [ -f "$CS_RESET_NODE" ]; then
        echo "  run: echo 1 > $CS_RESET_NODE"
    else
        echo "  run: echo 0 > enable_sink of tmc_etr0 and tmc_etf0 under $cp_root ($CS_RESET_NODE is absent)"
    fi
    cs_global_reset
    for cp_flag in "$cp_src/enable_source" "$cp_snk/enable_sink"; do
        cp_val=$(cat "$cp_flag" 2>/dev/null) || cp_val=unreadable
        if [ "$cp_val" != 0 ]; then
            csm_fail "$cp_dir" "reset left $cp_flag at '$cp_val'"
            exit 1
        fi
    done
    echo "  step reset: ok"
    cp_full=unknown
    if [ "$cp_kind" = tpdm ]; then
        echo "  run: coresight_tpdm_capture: echo 1 > $cp_snk/enable_sink, echo 1 > $cp_src/enable_source, 5 x echo 1 > $cp_src/integration_test, echo 0 > $cp_src/enable_source, cat $cp_devs/$cp_sink > $cp_dir/trace.bin (timeout 10 s)"
        coresight_tpdm_capture "$cp_root" "$cp_devs" "$cp_src" "$cp_snk" "$cp_dir" 5 >"$cp_dir/capture.log" 2>&1
        cp_crc=$?
        sed 's/^/  | /' "$cp_dir/capture.log"
        if [ "$cp_crc" -ne 0 ]; then
            csm_fail "$cp_dir" "$cp_name -> $cp_sink: TPDM enable, integration_test writes or sink read failed (rc=$cp_crc): $(tail -n 1 "$cp_dir/capture.log")"
            exit 1
        fi
        cp_id=$(cat "$cp_dir/traceid.txt" 2>/dev/null) || cp_id=""
    else
        # 2. sink
        cp_snk_on=1
        echo "  run: echo 1 > $cp_snk/enable_sink (then read back)"
        cp_back=$(sysfs_attr_write_verify "$cp_snk/enable_sink" 1 "$cp_dir/sink-enable.err" 0)
        cp_wrc=$?
        echo "  step enable_sink: rc=$cp_wrc readback=$cp_back err=$(tr '\n' ' ' <"$cp_dir/sink-enable.err")"
        if [ "$cp_wrc" -ne 0 ]; then
            csm_fail "$cp_dir" "enable_sink of $cp_sink failed: write rc=$cp_wrc readback '$cp_back' error '$(tr '\n' ' ' <"$cp_dir/sink-enable.err")'"
            exit 1
        fi
        if [ "$cp_kind" = etm ]; then
            cp_idle="$cp_dir/cpuidle-restore.txt"
            echo "  run: cpuidle_hold_shallow $cp_cpu (disable the power-down idle states of CPU $cp_cpu, restored on exit)"
            cpuidle_hold_shallow "$cp_cpu" "$cp_idle"
            case $? in
                0|2) ;;
                *)
                    csm_fail "$cp_dir" "could not hold CPU $cp_cpu out of power-down idle, see $cp_idle"
                    exit 1
                    ;;
            esac
        fi
        # 3. source
        cp_src_on=1
        echo "  run: echo 1 > $cp_src/enable_source (then read back)"
        cp_back=$(sysfs_attr_write_verify "$cp_src/enable_source" 1 "$cp_dir/source-enable.err" 0)
        cp_wrc=$?
        echo "  step enable_source: rc=$cp_wrc readback=$cp_back err=$(tr '\n' ' ' <"$cp_dir/source-enable.err")"
        if [ "$cp_wrc" -ne 0 ]; then
            csm_fail "$cp_dir" "enable_source of $cp_name with $cp_sink enabled failed: write rc=$cp_wrc readback '$cp_back' error '$(tr '\n' ' ' <"$cp_dir/source-enable.err")'"
            exit 1
        fi
        cp_id=$(coresight_source_traceid "$cp_src") || cp_id=""
        if [ -z "$cp_id" ]; then
            csm_fail "$cp_dir" "$cp_name reported no trace ID through mgmt/trctraceid or traceid while enabled"
            exit 1
        fi
        echo "  step trace id: $cp_id"
        # 4. activity
        cp_stm_bytes=0
        if [ "$cp_kind" = etm ]; then
            # shellcheck disable=SC2016 # Printed, then expanded by the pinned shell.
            echo '  run: taskset -c '"$cp_cpu"' sh -c '\''n=0; while [ "$n" -lt "$1" ]; do n=$((n + 1)); done'\'' sh '"$cp_work"' (timeout 60 s)'
            # shellcheck disable=SC2016 # Expanded by the pinned shell.
            run_with_managed_timeout 60 "$cp_dir" csm-workload taskset -c "$cp_cpu" sh -c 'n=0; while [ "$n" -lt "$1" ]; do n=$((n + 1)); done' sh "$cp_work" ||
                { csm_fail "$cp_dir" "pinned workload on CPU $cp_cpu failed or exceeded 60 s"; exit 1; }
            echo "  step workload: $cp_work loop iterations on CPU $cp_cpu"
        else
            cp_n=0
            cp_err=""
            printf '  run: printf %s N > %s for N = 1..%s (one open, 32 bytes per write)\n' "'testkit-stm-message-%011d\\n'" "$cp_devs/$cp_name" "$cp_msgs"
            {
                while [ "$cp_n" -lt "$cp_msgs" ]; do
                    cp_n=$((cp_n + 1))
                    if ! printf 'testkit-stm-message-%011d\n' "$cp_n" 2>"$cp_dir/stm-write.err" >&7; then
                        cp_err="write $cp_n to $cp_devs/$cp_name failed: $(tr '\n' ' ' <"$cp_dir/stm-write.err")"
                        break
                    fi
                    cp_stm_bytes=$((cp_stm_bytes + 32))
                done
            } 2>"$cp_dir/stm-open.err" 7>"$cp_devs/$cp_name" || cp_err="${cp_err:-cannot open $cp_devs/$cp_name for writing: $(tr '\n' ' ' <"$cp_dir/stm-open.err")}"
            if [ -n "$cp_err" ]; then
                csm_fail "$cp_dir" "$cp_name: $cp_err"
                exit 1
            fi
            echo "  step stm writes: $cp_msgs messages, $cp_stm_bytes bytes"
            cp_after=$(cat "$cp_src/enable_source" 2>/dev/null) || cp_after=unreadable
            if [ "$cp_after" != 1 ]; then
                echo "  note: closing $cp_devs/$cp_name left enable_source=$cp_after (stm_char_release unlinks the sysfs enable)"
            fi
        fi
        # 5. disable, readback 0
        echo "  run: echo 0 > $cp_src/enable_source (then read back)"
        cp_back=$(sysfs_attr_write_verify "$cp_src/enable_source" 0 "$cp_dir/source-disable.err" 0)
        cp_wrc=$?
        [ "$cp_wrc" -eq 0 ] && cp_src_on=0
        echo "  step disable_source: rc=$cp_wrc readback=$cp_back"
        if [ "$cp_wrc" -ne 0 ]; then
            csm_fail "$cp_dir" "disable of $cp_name did not read back 0 (rc=$cp_wrc readback '$cp_back')"
            exit 1
        fi
        # TMC status while the sink is still enabled. STS.Full (bit 0) is
        # set once the write pointer wrapped. The sysfs read length of an
        # ETB/ETF is the number of RRD words before the first 0xFFFFFFFF
        # (tmc_etb_dump_hw), so a short read alone does not prove that the
        # capture kept the start of the trace.
        if [ -r "$cp_snk/mgmt/sts" ]; then
            cp_ftc=0
            coresight_tmc_full "$cp_snk" || cp_ftc=$?
            case "$cp_ftc" in
                0) cp_full=1 ;;
                1) cp_full=0 ;;
            esac
            echo "  step sink status: sts=$(cat "$cp_snk/mgmt/sts" 2>/dev/null || printf unreadable) rrp=$(cat "$cp_snk/mgmt/rrp" 2>/dev/null || printf unreadable) rwp=$(cat "$cp_snk/mgmt/rwp" 2>/dev/null || printf unreadable) full=$cp_full"
        fi
        # 6. read the sink
        echo "  run: cat $cp_devs/$cp_sink > $cp_dir/trace.bin (timeout 30 s)"
        run_with_managed_timeout 30 "$cp_dir" csm-read cat "$cp_devs/$cp_sink" >"$cp_dir/trace.bin" ||
            { csm_fail "$cp_dir" "reading $cp_devs/$cp_sink failed or exceeded 30 s"; exit 1; }
        echo "  run: echo 0 > $cp_snk/enable_sink (then read back)"
        cp_back=$(sysfs_attr_write_verify "$cp_snk/enable_sink" 0 "$cp_dir/sink-disable.err" 0)
        cp_wrc=$?
        [ "$cp_wrc" -eq 0 ] && cp_snk_on=0
        echo "  step disable_sink: rc=$cp_wrc readback=$cp_back"
        if [ "$cp_wrc" -ne 0 ]; then
            csm_fail "$cp_dir" "disable of $cp_sink did not read back 0 (rc=$cp_wrc readback '$cp_back')"
            exit 1
        fi
    fi
    # 7. data check by trace ID
    cp_got=$(wc -c <"$cp_dir/trace.bin" | tr -d ' ')
    if [ "$cp_got" -eq 0 ]; then
        csm_fail "$cp_dir" "$cp_sink returned no data for $cp_name"
        exit 1
    fi
    cp_cap=$(coresight_sink_capacity "$cp_snk") || cp_cap=0
    # Wrapped: the TMC reported Full, or the read returned the whole buffer.
    cp_wrapped=0
    [ "$cp_full" = 1 ] && cp_wrapped=1
    [ "$cp_cap" -gt 0 ] && [ "$cp_got" -ge "$cp_cap" ] && cp_wrapped=1
    cp_scope="whole capture"
    if [ "$cp_decode_max" -gt 0 ] && [ "$cp_got" -gt "$cp_decode_max" ]; then
        cp_scope="first $((cp_decode_max / 16 * 16)) of $cp_got bytes"
    fi
    coresight_frame_decode "$cp_dir/trace.bin" summary "" "$cp_decode_max" >"$cp_dir/trace-ids.txt"
    case "$cp_id" in
        0x[0-9a-fA-F]*|[0-9]*) cp_idn=$((cp_id)) ;;
        *) csm_fail "$cp_dir" "$cp_name trace ID '$cp_id' is not a number"; exit 1 ;;
    esac
    cp_line=$(awk -v id="$cp_idn" '$1 == id' "$cp_dir/trace-ids.txt")
    cp_bytes=$(printf '%s\n' "$cp_line" | awk '{ print $2 + 0 }')
    cp_async=$(printf '%s\n' "$cp_line" | awk '{ print $3 + 0 }')
    cp_ids=$(tr '\n' ';' <"$cp_dir/trace-ids.txt")
    echo "  data: $cp_got bytes read (buffer $cp_cap, full=$cp_full, wrapped=$cp_wrapped), decoded $cp_scope: trace ID $cp_idn has $cp_bytes bytes async=$cp_async; IDs in the decoded window (id bytes async): ${cp_ids:-none}"
    printf '%s %s %s %s %s %s\n' "$cp_name" "$cp_sink" "$cp_idn" "$cp_got" "$cp_bytes" "$cp_async" >"$cp_dir/summary.txt"
    if [ "$cp_bytes" -eq 0 ]; then
        # The capture file stays on the target: print its layout first.
        coresight_capture_layout "$cp_dir/trace.bin"
        if [ "$cp_full" = 1 ] && [ "$cp_cap" -gt 0 ] && [ "$cp_got" -lt "$cp_cap" ]; then
            # An ETF reads out (RRP - RWP) mod size bytes; a short read
            # after Full is too small to judge the trace ID, still a FAIL.
            csm_fail "$cp_dir" "$cp_sink reported Full but the sysfs read returned $cp_got of $cp_cap bytes (RRP-RWP offset left by HW FIFO use); $cp_got bytes cannot show the trace ID $cp_idn of $cp_name (IDs found: ${cp_ids:-none})"
        else
            csm_fail "$cp_dir" "$cp_sink holds $cp_got bytes but none carry the trace ID $cp_idn of $cp_name in the $cp_scope decoded (IDs found: ${cp_ids:-none})"
        fi
        exit 1
    fi
    case "$cp_kind" in
        etm)
            # A circular sink that wrapped keeps only the newest window, which
            # need not contain a sync packet: the trace ID bytes above are the
            # proof then and the sync packet is a note.
            if [ "$cp_async" -ne 1 ]; then
                if [ "$cp_wrapped" -eq 1 ]; then
                    echo "  note: no alignment synchronization packet in the retained window of $cp_sink (read $cp_got bytes, buffer $cp_cap, full=$cp_full, wrapped=1), not required for a wrapped capture"
                else
                    csm_fail "$cp_dir" "$cp_name trace ID $cp_idn has $cp_bytes bytes in $cp_sink but no alignment synchronization packet (read $cp_got bytes, buffer $cp_cap, full=$cp_full, wrapped=$cp_wrapped)"
                    exit 1
                fi
            fi
            ;;
        stm)
            # Only a whole decoded capture can show lost STM data.
            if [ "$cp_wrapped" -eq 0 ] && [ "$cp_scope" = "whole capture" ] && [ "$cp_bytes" -lt "$cp_stm_bytes" ]; then
                csm_fail "$cp_dir" "$cp_name trace ID $cp_idn has $cp_bytes bytes in $cp_sink for $cp_stm_bytes bytes written to $cp_devs/$cp_name, data was lost"
                exit 1
            fi
            ;;
    esac
    exit 0
)

# csm_build_matrix <sysfs-root> <dev-root> <include-tpdm> <sources> <sinks> <output-file>
# Write "<source>|<kind>|<cpu>|<sink>" for every source x reachable sink pair
# to <output-file>. <sources> and <sinks> are optional space-separated name
# lists restricting the matrix. Print the per-source reach summary on stdout.
# Return 0 when the matrix has at least one pair, 4 otherwise.
csm_build_matrix() {
    cbm_out=$6
    : >"$cbm_out" || return 1
    cbm_srcs=$(csm_enumerate "$1" "$3" "$2")
    printf '%s\n' "$cbm_srcs" | while IFS='|' read -r cbm_name cbm_kind cbm_cpu; do
        [ -n "$cbm_name" ] || continue
        if [ -n "$4" ]; then
            case " $4 " in
                *" $cbm_name "*) ;;
                *) continue ;;
            esac
        fi
        cbm_reach=""
        for cbm_sink in $(csm_sinks_for "$1/$cbm_name" "$2"); do
            if [ -n "$5" ]; then
                case " $5 " in
                    *" $cbm_sink "*) ;;
                    *) continue ;;
                esac
            fi
            printf '%s|%s|%s|%s\n' "$cbm_name" "$cbm_kind" "$cbm_cpu" "$cbm_sink" >>"$cbm_out"
            cbm_reach="$cbm_reach $cbm_sink"
        done
        printf '  source %s (%s, cpu %s) reaches:%s\n' "$cbm_name" "$cbm_kind" "$cbm_cpu" "${cbm_reach:- nothing}"
    done
    [ -s "$cbm_out" ] || return 4
}

# csm_unmatched_names <pairs-file> <field> <names>
# Print every name of the space-separated <names> that is not field <field>
# (1 source, 4 sink) of any "<source>|<kind>|<cpu>|<sink>" line of
# <pairs-file>, one per line. Return 0 when every name is matched.
csm_unmatched_names() {
    cun_rc=0
    for cun_name in $3; do
        if ! awk -F'|' -v f="$2" -v n="$cun_name" '$f == n { found = 1; exit } END { exit !found }' "$1"; then
            printf '%s\n' "$cun_name"
            cun_rc=1
        fi
    done
    return "$cun_rc"
}

# csm_busy_components <sysfs-root>
# Print every CoreSight enable_source or enable_sink flag that is not 0, one
# per line. Return 0 when none is active.
csm_busy_components() {
    cbc_rc=0
    for cbc_flag in "$1"/*/enable_source "$1"/*/enable_sink; do
        [ -e "$cbc_flag" ] || continue
        cbc_val=$(cat "$cbc_flag" 2>/dev/null) || cbc_val=unreadable
        if [ "$cbc_val" != 0 ]; then
            printf '%s=%s\n' "$cbc_flag" "$cbc_val"
            cbc_rc=1
        fi
    done
    return "$cbc_rc"
}

# csm_print_matrix_summary <matrix-file> [max-rows]
# Print the matrix results compactly: one line per source -> sink pair with
# its PASS, FAIL and SKIP counts over all iterations, then every non-PASS row
# in full, at most [max-rows] (default 60) with the number left out. A long
# run then puts a few kB on the console instead of one row per pair run; the
# full table stays in <matrix-file>.
csm_print_matrix_summary() {
    [ -r "$1" ] || {
        log_warn "matrix results: $1 is not readable"
        return 0
    }
    awk -v max="${2:-60}" '
        NF >= 4 {
            key = $2 " " $3
            if (!(key in seen)) { seen[key] = 1; order[++n] = key }
            cnt[key, $4]++
            if ($4 != "PASS") {
                bad++
                if (bad <= max) rows[bad] = $0
            }
        }
        END {
            print "Matrix summary (source sink pass fail skip):"
            for (i = 1; i <= n; i++) {
                k = order[i]
                printf "%s %d %d %d\n", k, cnt[k, "PASS"], cnt[k, "FAIL"], cnt[k, "SKIP"]
            }
            if (!bad) {
                print "Matrix non-PASS rows: none"
                exit 0
            }
            print "Matrix non-PASS rows (iteration source sink status detail):"
            for (i = 1; i <= bad && i <= max; i++) print rows[i]
            if (bad > max) printf "... %d more non-PASS row(s), see the matrix file\n", bad - max
        }
    ' "$1"
}

# csm_run_iteration <iteration> <pairs-file> <sysfs-root> <dev-root> <outdir> <workload> <stm-messages> [decode-bytes]
# Run every pair of the matrix once and record one test_result for each. Append
# "<iteration> <source> <sink> <PASS|FAIL|SKIP> <detail>" to <outdir>/matrix.txt.
# Set CSM_ITER_FAILS to the number of failed pairs. Return 0.
csm_run_iteration() {
    cri_fails=0
    while IFS='|' read -r cri_name cri_kind cri_cpu cri_sink; do
        [ -n "$cri_name" ] || continue
        cri_dir="$5/iter$1/$cri_name-$cri_sink"
        csm_pair_run "$3" "$4" "$cri_name" "$cri_kind" "$cri_cpu" "$cri_sink" "$cri_dir" "$6" "$7" "${8:-0}" </dev/null
        cri_rc=$?
        case "$cri_rc" in
            0)
                printf '%s|%s\n' "$cri_name" "$cri_sink" >>"$5/passed-pairs.txt"
                printf '%s %s %s PASS %s\n' "$1" "$cri_name" "$cri_sink" "$(cat "$cri_dir/summary.txt" 2>/dev/null)" >>"$5/matrix.txt"
                test_result_record PASS "iteration $1: $cri_name -> $cri_sink enabled, read back and produced data with its trace ID ($(cat "$cri_dir/summary.txt" 2>/dev/null))"
                ;;
            4)
                cri_busy=$(csm_busy_components "$3" 2>/dev/null | tr '\n' ' ')
                if grep -qxF "$cri_name|$cri_sink" "$5/passed-pairs.txt" 2>/dev/null; then
                    cri_fails=$((cri_fails + 1))
                    cri_why="pair passed in an earlier iteration but is now busy (leaked or foreign state), active components: ${cri_busy:-none readable}"
                    printf '%s %s %s FAIL %s\n' "$1" "$cri_name" "$cri_sink" "$cri_why" >>"$5/matrix.txt"
                    test_result_record FAIL "iteration $1: $cri_name -> $cri_sink: $cri_why"
                else
                    printf '%s %s %s SKIP active\n' "$1" "$cri_name" "$cri_sink" >>"$5/matrix.txt"
                    test_result_record SKIP "iteration $1: $cri_name -> $cri_sink not run, a component of the pair is already active: ${cri_busy:-none readable}"
                fi
                ;;
            *)
                cri_fails=$((cri_fails + 1))
                cri_why=$(cat "$cri_dir/reason.txt" 2>/dev/null) || cri_why="pair run failed with status $cri_rc and no reason, see $cri_dir"
                printf '%s %s %s FAIL %s\n' "$1" "$cri_name" "$cri_sink" "$cri_why" >>"$5/matrix.txt"
                test_result_record FAIL "iteration $1: $cri_name ($cri_kind) -> $cri_sink: $cri_why, see $cri_dir"
                ;;
        esac
    done <"$2"
    # shellcheck disable=SC2034 # Read by the sourcing runner.
    CSM_ITER_FAILS=$cri_fails
    return 0
}
