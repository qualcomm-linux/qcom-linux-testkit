#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Helpers for the read-only tracefs walk suites (Tracefs-Node-Access*).
# The caller sets TESTNAME, OUT_DIR, TRACEFS, READ_TIMEOUT and, for the
# concurrent suites, READERS. Reader command: TRACEFS_READ_CMD, default cat.

MOUNTED_BY_US=""
RD_PIDS=""
RD_ROOT=""
RD_GATE=""
RR_OVERLAP=1
MAX_READERS=8
READ_CMD="${TRACEFS_READ_CMD:-cat}"

# tfs_init: create the reader evidence directory below OUT_DIR.
tfs_init() {
    RD_ROOT="$OUT_DIR/readers"
    mkdir -p "$RD_ROOT" || test_result_finish FAIL "Cannot create $RD_ROOT"
}

stop_readers() {
    for sr_pid in $RD_PIDS; do
        kill -9 "$sr_pid" 2>/dev/null || true
    done
    for sr_cat in "$RD_ROOT"/*/catpid; do
        [ -f "$sr_cat" ] || continue
        sr_p=$(cat "$sr_cat" 2>/dev/null)
        [ -n "$sr_p" ] && kill -9 "$sr_p" 2>/dev/null
        rm -f "$sr_cat"
    done
    RD_PIDS=""
    return 0
}

cleanup() {
    stop_readers
    if [ -n "$MOUNTED_BY_US" ]; then
        umount "$MOUNTED_BY_US" 2>/dev/null || log_warn "umount $MOUNTED_BY_US failed"
        MOUNTED_BY_US=""
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.

# tfs_locate: set TRACEFS from the mount, or mount it; SKIP when impossible.
tfs_locate() {
    if [ -z "$TRACEFS" ]; then
        for tf_dir in /sys/kernel/tracing /sys/kernel/debug/tracing; do
            if [ -e "$tf_dir/tracing_on" ]; then
                TRACEFS=$tf_dir
                break
            fi
        done
    fi
    if [ -z "$TRACEFS" ] || [ ! -e "$TRACEFS/tracing_on" ]; then
        if ! grep -qw tracefs /proc/filesystems 2>/dev/null; then
            test_result_finish SKIP "tracefs is not registered in /proc/filesystems (CONFIG_TRACING/tracefs absent)"
        fi
        tf_mp=${TRACEFS:-/sys/kernel/tracing}
        [ -d "$tf_mp" ] || mkdir -p "$tf_mp" 2>/dev/null
        if mount -t tracefs nodev "$tf_mp" 2>"$OUT_DIR/mount.err" && [ -e "$tf_mp/tracing_on" ]; then
            TRACEFS=$tf_mp
            MOUNTED_BY_US=$tf_mp
            log_info "Mounted tracefs at $tf_mp"
        else
            test_result_finish SKIP "tracefs is not mounted and mounting it at $tf_mp failed: $(head -n 1 "$OUT_DIR/mount.err" 2>/dev/null)"
        fi
    fi
}

# tfs_default_readers: READERS defaults to min(nproc, MAX_READERS).
tfs_default_readers() {
    if [ -z "$READERS" ]; then
        READERS=$(nproc 2>/dev/null || echo 1)
        if [ "$READERS" -gt "$MAX_READERS" ]; then
            READERS=$MAX_READERS
        fi
    else
        td_cpus=$(nproc 2>/dev/null || echo 1)
        if [ "$READERS" -gt "$td_cpus" ]; then
            log_warn "READERS=$READERS exceeds nproc=$td_cpus, bounded to $td_cpus"
            READERS=$td_cpus
        fi
    fi
}

# tfs_make_list: LIST and NFILES, regular readable files, blocking pipes excluded.
tfs_make_list() {
    LIST="$OUT_DIR/files.txt"
    find "$TRACEFS" -type f 2>/dev/null | while IFS= read -r ff_path; do
        case "$ff_path" in
            */trace_pipe|*/trace_pipe_*|*/snapshot_raw|*_raw) continue ;;
        esac
        [ -r "$ff_path" ] && printf '%s\n' "$ff_path"
    done | sort >"$LIST"
    NFILES=$(wc -l <"$LIST" | tr -d ' ')
    if [ "$NFILES" -eq 0 ]; then
        test_result_finish SKIP "No readable regular file found below $TRACEFS"
    fi
    NOPT=$(grep -c '/options/' "$LIST")
    log_info "Selected $NFILES readable files ($NOPT options), blocking pipes excluded"
    if [ "$NFILES" -le 20 ]; then
        log_info "file list: $(tr '\n' ' ' <"$LIST")"
    else
        log_info "first 20 files (list truncated, full list in $LIST): $(head -n 20 "$LIST" | tr '\n' ' ')"
    fi
}

# reader <dir>: read every listed file once, classify the outcome.
reader() {
    rd_dir=$1
    rd_n=0
    : >"$rd_dir/tol"
    : >"$rd_dir/bad"
    if [ -n "$RD_GATE" ]; then
        # Start gate: announce readiness, spin until the parent opens the gate.
        : >"$rd_dir/ready"
        rd_spin=0
        while [ ! -f "$RD_GATE" ] && [ "$rd_spin" -lt 5000000 ]; do
            rd_spin=$((rd_spin + 1))
        done
    fi
    tfs_ticks >"$rd_dir/t_start"
    while IFS= read -r rd_f; do
        rd_n=$((rd_n + 1))
        printf '%s\n' "$rd_f" >"$rd_dir/cur"
        printf '%s\n' "$rd_n" >"$rd_dir/prog"
        case "$rd_f" in
            */options/*) rd_out="$rd_dir/val" ;;
            *) rd_out=/dev/null ;;
        esac
        # shellcheck disable=SC2086 # READ_CMD may carry an interpreter word.
        LC_ALL=C $READ_CMD "$rd_f" >"$rd_out" 2>"$rd_dir/err" &
        rd_cp=$!
        printf '%s\n' "$rd_cp" >"$rd_dir/catpid"
        wait "$rd_cp"
        rd_rc=$?
        rm -f "$rd_dir/catpid"
        rd_msg=$(head -n 1 "$rd_dir/err" 2>/dev/null)
        if [ "$rd_rc" -eq 0 ]; then
            case "$rd_f" in
                */options/*)
                    rd_val=$(tr -d ' \n' <"$rd_dir/val" 2>/dev/null)
                    case "$rd_val" in
                        0|1) ;;
                        *) printf '%s|option value "%s" is not 0 or 1\n' "$rd_f" "$rd_val" >>"$rd_dir/bad" ;;
                    esac
                    ;;
            esac
            continue
        fi
        case "$rd_msg" in
            *"Invalid argument"*) rd_name=EINVAL ;;
            *"No such device"*) rd_name=ENODEV ;;
            *"Operation not permitted"*) rd_name=EPERM ;;
            *"Device or resource busy"*) rd_name=EBUSY ;;
            *"No such file"*)
                # Dynamic node (instance or event removed meanwhile): a race
                # only when the path is really gone, otherwise unexpected.
                if [ -e "$rd_f" ]; then
                    rd_name=""
                else
                    rd_name=ENOENT-removed
                    log_info "reader ${rd_dir##*/}: $rd_f vanished during the walk (tolerated race)"
                fi
                ;;
            *) rd_name="" ;;
        esac
        if [ -n "$rd_name" ]; then
            printf '%s|%s\n' "$rd_f" "$rd_name" >>"$rd_dir/tol"
        else
            printf '%s|rc=%s msg="%s"\n' "$rd_f" "$rd_rc" "$rd_msg" >>"$rd_dir/bad"
        fi
    done <"$LIST"
    tfs_ticks >"$rd_dir/t_end"
    printf '%s\n' "$rd_n" >"$rd_dir/done"
}

# tfs_ticks: monotonic time in 1/100 s from /proc/uptime.
tfs_ticks() {
    read -r tt_up _ </proc/uptime
    printf '%s\n' "${tt_up%.*}${tt_up#*.}" | sed 's/^0*\([0-9]\)/\1/'
}

# tfs_check_overlap <tag> <count>: sets RR_OVERLAP=1 when every reader started
# before the first one ended (latest start <= earliest end), prints the table.
tfs_check_overlap() {
    co_tag=$1
    co_count=$2
    RR_OVERLAP=1
    co_smax=0
    co_emin=""
    co_i=1
    log_info "reader intervals (1/100 s of uptime) for $co_tag:"
    while [ "$co_i" -le "$co_count" ]; do
        co_d="$RD_ROOT/$co_tag-$co_i"
        co_i=$((co_i + 1))
        co_s=$(cat "$co_d/t_start" 2>/dev/null)
        co_e=$(cat "$co_d/t_end" 2>/dev/null)
        log_info "  ${co_d##*/}: start=${co_s:--} end=${co_e:--}"
        case "$co_s" in ''|*[!0-9]*) RR_OVERLAP=0; continue ;; esac
        case "$co_e" in ''|*[!0-9]*) RR_OVERLAP=0; continue ;; esac
        if [ "$co_s" -gt "$co_smax" ]; then
            co_smax=$co_s
        fi
        if [ -z "$co_emin" ] || [ "$co_e" -lt "$co_emin" ]; then
            co_emin=$co_e
        fi
    done
    if [ "$RR_OVERLAP" -eq 1 ] && [ "$co_smax" -gt "${co_emin:-0}" ]; then
        # RR_OVERLAP=2: no overlap, but the whole walk was shorter than
        # TFS_MIN_WALK ticks (1/100 s), so scheduling skew decides, not the
        # driver: callers log a warning instead of FAIL.
        co_first=""
        co_last=0
        co_i=1
        while [ "$co_i" -le "$co_count" ]; do
            co_s=$(cat "$RD_ROOT/$co_tag-$co_i/t_start" 2>/dev/null)
            co_e=$(cat "$RD_ROOT/$co_tag-$co_i/t_end" 2>/dev/null)
            co_i=$((co_i + 1))
            case "$co_s$co_e" in ''|*[!0-9]*) continue ;; esac
            if [ -z "$co_first" ] || [ "$co_s" -lt "$co_first" ]; then
                co_first=$co_s
            fi
            if [ "$co_e" -gt "$co_last" ]; then
                co_last=$co_e
            fi
        done
        if [ -n "$co_first" ] && [ $((co_last - co_first)) -lt "${TFS_MIN_WALK:-50}" ]; then
            RR_OVERLAP=2
        else
            RR_OVERLAP=0
        fi
    fi
    log_info "overlap $co_tag: latest_start=$co_smax earliest_end=${co_emin:--} overlapped=$RR_OVERLAP"
}

# reader_cpu <dir>: utime+stime ticks of the reader's current read process, or
# "-" when it is not running or /proc is unreadable. A read that is slow but
# still consuming CPU (seq_file formatting of a large trace buffer under
# contention) is progressing; a blocked one is not.
reader_cpu() {
    rc_p=$(cat "$1/catpid" 2>/dev/null)
    [ -n "$rc_p" ] || { echo "-"; return; }
    rc_v=$(sed 's/^.*) //' "/proc/$rc_p/stat" 2>/dev/null | awk '{print $12 + $13}')
    echo "${rc_v:--}"
}

# run_readers <tag> <count>: start readers together, watch progress, summarize.
# Returns the number of hung or unexpected-result readers' findings in RR_BAD.
run_readers() {
    rr_tag=$1
    rr_count=$2
    RR_BAD=0
    RR_OVERLAP=1
    RD_PIDS=""
    RD_GATE="$RD_ROOT/$rr_tag.go"
    rm -f "$RD_GATE"
    rr_i=1
    while [ "$rr_i" -le "$rr_count" ]; do
        rr_d="$RD_ROOT/$rr_tag-$rr_i"
        mkdir -p "$rr_d"
        : >"$rr_d/prog"
        echo 0 >"$rr_d/stall"
        reader "$rr_d" &
        printf '%s\n' "$!" >"$rr_d/pid"
        RD_PIDS="$RD_PIDS $!"
        rr_i=$((rr_i + 1))
    done
    # Wait (bounded) until every reader is parked at the gate, then release.
    rr_w=0
    rr_ready=0
    while [ "$rr_ready" -lt "$rr_count" ] && [ "$rr_w" -lt 20 ]; do
        rr_ready=0
        rr_i=1
        while [ "$rr_i" -le "$rr_count" ]; do
            if [ -f "$RD_ROOT/$rr_tag-$rr_i/ready" ]; then
                rr_ready=$((rr_ready + 1))
            fi
            rr_i=$((rr_i + 1))
        done
        if [ "$rr_ready" -lt "$rr_count" ]; then
            sleep 1
            rr_w=$((rr_w + 1))
        fi
    done
    log_info "$rr_tag: $rr_ready/$rr_count readers ready at the start gate"
    : >"$RD_GATE"
    RD_GATE=""
    rr_alive=1
    while [ "$rr_alive" -eq 1 ]; do
        rr_alive=0
        rr_i=1
        while [ "$rr_i" -le "$rr_count" ]; do
            rr_d="$RD_ROOT/$rr_tag-$rr_i"
            rr_i=$((rr_i + 1))
            [ -f "$rr_d/done" ] && continue
            [ -f "$rr_d/hung" ] && continue
            rr_alive=1
            rr_prog="$(cat "$rr_d/prog" 2>/dev/null):$(reader_cpu "$rr_d")"
            rr_last=$(cat "$rr_d/last" 2>/dev/null)
            if [ "$rr_prog" = "$rr_last" ]; then
                rr_st=$(($(cat "$rr_d/stall") + 1))
            else
                rr_st=0
            fi
            echo "$rr_st" >"$rr_d/stall"
            printf '%s\n' "$rr_prog" >"$rr_d/last"
            if [ "$rr_st" -ge "$READ_TIMEOUT" ]; then
                cp -f "$rr_d/cur" "$rr_d/hung" 2>/dev/null || echo unknown >"$rr_d/hung"
                rr_cp=$(cat "$rr_d/catpid" 2>/dev/null)
                [ -n "$rr_cp" ] && kill -9 "$rr_cp" 2>/dev/null
                rm -f "$rr_d/catpid"
                kill -9 "$(cat "$rr_d/pid")" 2>/dev/null
            fi
        done
        [ "$rr_alive" -eq 1 ] && sleep 1
    done
    for rr_pid in $RD_PIDS; do
        wait "$rr_pid" 2>/dev/null
    done
    RD_PIDS=""
    if [ "$rr_count" -gt 1 ]; then
        tfs_check_overlap "$rr_tag" "$rr_count"
    fi
    rr_i=1
    while [ "$rr_i" -le "$rr_count" ]; do
        rr_d="$RD_ROOT/$rr_tag-$rr_i"
        rr_i=$((rr_i + 1))
        if [ -f "$rr_d/hung" ]; then
            RR_BAD=$((RR_BAD + 1))
            log_fail "reader ${rr_d##*/}: no read progress for ${READ_TIMEOUT}s on $(cat "$rr_d/hung")"
            continue
        fi
        rr_nb=$(wc -l <"$rr_d/bad" | tr -d ' ')
        rr_nt=$(wc -l <"$rr_d/tol" | tr -d ' ')
        rr_done=$(cat "$rr_d/done" 2>/dev/null)
        log_info "reader ${rr_d##*/}: files=$rr_done/$NFILES tolerated_errno=$rr_nt unexpected=$rr_nb"
        if [ "$rr_done" != "$NFILES" ]; then
            RR_BAD=$((RR_BAD + 1))
            log_fail "reader ${rr_d##*/}: read $rr_done of $NFILES files"
        fi
        if [ "$rr_nb" -gt 0 ]; then
            RR_BAD=$((RR_BAD + rr_nb))
            head -n 20 "$rr_d/bad" | while IFS= read -r rr_l; do
                log_fail "reader ${rr_d##*/}: $rr_l"
            done
            [ "$rr_nb" -gt 20 ] && log_info "(unexpected list truncated at 20 of $rr_nb, see $rr_d/bad)"
        fi
    done
    return 0
}


tracer_state() {
    for ts_n in tracing_on current_tracer set_event; do
        printf '%s=%s\n' "$ts_n" "$(tr '\n' ',' <"$TRACEFS/$ts_n" 2>/dev/null)"
    done
}

# tracer_changed <before> <after>: names of the keys whose value differs.
tracer_changed() {
    tc_out=""
    for tc_k in tracing_on current_tracer set_event; do
        tc_a=$(printf '%s\n' "$1" | grep "^$tc_k=")
        tc_b=$(printf '%s\n' "$2" | grep "^$tc_k=")
        [ "$tc_a" = "$tc_b" ] || tc_out="$tc_out $tc_k"
    done
    printf '%s\n' "$tc_out"
}

# tfs_tracer_verdict <state0> <what>: compare with the current state; on a
# difference re-read once after 1 s. A value that returned to the baseline was
# an external transient (FF04), a persistent difference FAILs naming the keys.
tfs_tracer_verdict() {
    tv_s0=$1
    tv_s1=$(tracer_state)
    if [ "$tv_s0" = "$tv_s1" ]; then
        test_result_record PASS "Tracer state unchanged by $2"
        return 0
    fi
    sleep 1
    tv_s2=$(tracer_state)
    if [ "$tv_s0" = "$tv_s2" ]; then
        log_warn "Tracer state differed right after the run but returned to the baseline (external change, not a read effect)"
        test_result_record PASS "Tracer state unchanged by $2 (transient external change ignored)"
    else
        test_result_record FAIL "Tracer state changed (keys:$(tracer_changed "$tv_s0" "$tv_s2")) and stayed changed after a re-read: before [$(printf '%s' "$tv_s0" | tr '\n' ' ')] after [$(printf '%s' "$tv_s2" | tr '\n' ' ')]; reading does not write tracefs, nothing else may drive tracing during the run"
    fi
}

# fds_allocated: system-wide allocated file handles from /proc/sys/fs/file-nr.
fds_allocated() {
    awk '{print $1}' "${TFS_FILE_NR:-/proc/sys/fs/file-nr}" 2>/dev/null
}

# tfs_kernel_check: record the tracing-attributed kernel fault check for the
# window opened by kernel_log_mark, whose token is the first argument.
tfs_kernel_check() {
    if [ -n "$1" ] && kernel_log_since "$1" "$OUT_DIR/dmesg-window.log"; then
        : >"$OUT_DIR/kernel-faults.log"
        kernel_log_filter_faults "$OUT_DIR/dmesg-window.log" 'tracefs|eventfs|ftrace|ring_buffer|trace_event|tracing_|trace_seq|seq_read|kernfs' >"$OUT_DIR/kernel-faults.log" 2>/dev/null
        if [ -s "$OUT_DIR/kernel-faults.log" ]; then
            log_info "Kernel fault blocks attributed to tracing (first 60 lines):"
            head -n 60 "$OUT_DIR/kernel-faults.log"
            test_result_record FAIL "Kernel fault attributed to tracefs/ftrace during the read walk, see $OUT_DIR/kernel-faults.log"
        else
            test_result_record PASS "No tracefs/ftrace-attributed kernel fault in the test window"
        fi
    else
        log_warn "Kernel log window unavailable (dmesg unreadable), fault check not verified"
    fi

    # A caller whose run was cut short sets TFS_SKIP_REASON: SKIP unless a FAIL.
    if [ -n "${TFS_SKIP_REASON:-}" ]; then
        test_result_finish_skip_unless_failed "$TFS_SKIP_REASON"
    fi
    test_result_finish
}
