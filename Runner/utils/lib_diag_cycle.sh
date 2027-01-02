#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Shared diag_mdlog start/stop cycle helpers for the DIAG_Mdlog_* suites.
#
# Requires functestlib.sh and lib_diag.sh to be sourced first and the globals
# of lib_diag.sh (DIAG_RUN_DIR, DIAG_RESULT_TABLE, DIAG_FILE_SIZE, ...) to be
# set by the caller. Functions use the diag_cycle_ prefix and the DC_ globals.

# shellcheck disable=SC2034 # DC_ and DIAG_ globals are consumed by the runners and lib_diag.sh.

DC_CS_DEVICES="${DC_CS_DEVICES:-/sys/bus/coresight/devices}"
DC_FAULT_MODULES='diag|qdss|coresight|tmc|ctcu|etr|etf|replicator|funnel|tpda|tpdm|noc'
DC_FAULT_ERE='qhs_qdss_cfg|SError Interrupt|[Nn]o[Cc].*[Ee]rror|NoC.*ERR'
DC_QDSS_MASK="${DC_QDSS_MASK:-1}"
DC_QDSS_MASK_SRC="default"
DC_ETR_SIZE="${DC_ETR_SIZE:-}"
DC_DWELL_SECS="${DC_DWELL_SECS:-3}"
DC_START_TIMEOUT_SECS="${DC_START_TIMEOUT_SECS:-15}"
DC_HOLDERS_BASE=""
DC_KMARK=0
DC_KMARK_LINE=""
DC_TERM_STOPS=0
DC_POLL="1"
DC_SKIP_REASON=""
DC_MEMORY_OK=0
DC_QDSS_OK=0
DC_QDSS_REASON=""
DC_FAULTS_TOTAL=0
# First counted kernel line of the last diag_cycle_klog_faults window.
DC_FAULT_FIRST=""
# Per-cycle outputs of diag_cycle_once.
DC_WHY=""
DC_START_MS=""
DC_STOP_MS=""
DC_BYTES=0
DC_FILES=0

# diag_cycle_cs_names <dir>: print the entry names below <dir>.
diag_cycle_cs_names() {
    for dcc_e in "$1"/*; do
        [ -e "$dcc_e" ] || continue
        printf '%s\n' "${dcc_e##*/}"
    done
}

# diag_cycle_live_mdlog: pids of running (not zombie) diag_mdlog processes.
diag_cycle_live_mdlog() {
    for dlm_pid in $(diag_find_pids_by_name diag_mdlog); do
        if diag_pid_alive "$dlm_pid"; then
            printf '%s\n' "$dlm_pid"
        fi
    done
}

# diag_cycle_setup <testname>
# Common prerequisites. Returns 0 when the cycle can run, 1 with
# DC_SKIP_REASON set when the suite must SKIP.
diag_cycle_setup() {
    dcs_name="$1"

    if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed grep find wc tail tr sort sleep uname readlink; then
        DC_SKIP_REASON="missing base runtime dependencies (see check_dependencies output above)"
        return 1
    fi
    if ! dmesg >/dev/null 2>&1; then
        DC_SKIP_REASON="kernel log is not readable (dmesg failed), the fault check cannot run"
        return 1
    fi
    if sleep 0.1 >/dev/null 2>&1; then
        DC_POLL="0.1"
    fi
    log_info "Poll interval for first-data detection: ${DC_POLL}s (clock resolution 10 ms from /proc/uptime)"

    ensure_reasonable_clock || true
    wait_for_time_sync || log_warn "time sync not confirmed; durations use the monotonic clock"

    mkdir -p "$DIAG_ARTIFACT_DIR" || {
        DC_SKIP_REASON="unable to create artifact directory $DIAG_ARTIFACT_DIR"
        return 1
    }
    DIAG_ARTIFACT_DIR="$(cd "$DIAG_ARTIFACT_DIR" && pwd)"
    DIAG_RUN_DIR="$DIAG_ARTIFACT_DIR/run_$$"
    mkdir -p "$DIAG_RUN_DIR" || {
        DC_SKIP_REASON="unable to create run directory $DIAG_RUN_DIR"
        return 1
    }
    chmod 0777 "$DIAG_ARTIFACT_DIR" "$DIAG_RUN_DIR" 2>/dev/null || true
    DIAG_RESULT_TABLE="$DIAG_RUN_DIR/results.tsv"
    : >"$DIAG_RESULT_TABLE"
    log_info "$dcs_name artifacts: $DIAG_RUN_DIR"

    if ! diag_inventory_tools; then
        DC_SKIP_REASON="diag_mdlog is not installed (libdiag-bin ships in the Config 2/overlay image)"
        return 1
    fi
    log_info "diag_mdlog: $DIAG_MDLOG_PATH help=$DIAG_MDLOG_HELP_FILE"

    dcs_existing="$(diag_cycle_live_mdlog | tr '\n' ' ')"
    if [ -n "$dcs_existing" ]; then
        DC_SKIP_REASON="diag_mdlog session already running (pid $dcs_existing) and owned by someone else; a start/stop cycle would conflict"
        return 1
    fi

    if ! diag_validate_router_socket; then
        DC_SKIP_REASON="diag-router is not usable: $(tail -n 1 "$DIAG_RESULT_TABLE" 2>/dev/null)"
        return 1
    fi
    DC_HOLDERS_BASE="$(diag_cycle_holders | tr '\n' ' ')"
    log_info "Baseline /dev/diag* holders: '${DC_HOLDERS_BASE}' diag nodes: $(diag_cycle_cs_names /dev | grep '^diag' | tr '\n' ' ')"
    return 0
}

# diag_cycle_probe_modes <modes auto|memory|qdss>
# Decide which modes run and print the evidence. Sets DC_MEMORY_OK, DC_QDSS_OK
# and DC_QDSS_REASON (why QDSS cannot run).
diag_cycle_probe_modes() {
    dpm_req="$1"
    DC_MEMORY_OK=0
    DC_QDSS_OK=0
    DC_QDSS_REASON=""

    case "$dpm_req" in
        auto | memory | qdss) ;;
        *)
            DC_SKIP_REASON="invalid mode '$dpm_req' (auto, memory or qdss)"
            return 1
            ;;
    esac

    if diag_help_supports_option "$DIAG_MDLOG_HELP_FILE" "-q"; then
        dpm_qline="$(grep -E -- '(^|[[:space:],])-q([[:space:],]|$)' "$DIAG_MDLOG_HELP_FILE" | head -n 1)"
        log_info "diag_mdlog help advertises -q: $dpm_qline"
        dpm_help_q=1
    else
        log_info "diag_mdlog help does not advertise -q (help file $DIAG_MDLOG_HELP_FILE)"
        DC_QDSS_REASON="diag_mdlog on this image does not advertise the -q QDSS option"
        dpm_help_q=0
    fi
    if diag_help_supports_option "$DIAG_MDLOG_HELP_FILE" "-y"; then
        log_info "diag_mdlog help advertises -y (ETR buffer size)"
    else
        log_info "diag_mdlog help does not advertise -y"
        if [ -n "$DC_ETR_SIZE" ]; then
            DC_QDSS_REASON="-y requested (ETR size $DC_ETR_SIZE) but not advertised by diag_mdlog"
            dpm_help_q=0
        fi
    fi

    dpm_sinks="$(diag_cycle_cs_names "$DC_CS_DEVICES" | grep -E 'tmc|etr|etf' | tr '\n' ' ')"
    dpm_ctcu="$(diag_cycle_cs_names "$DC_CS_DEVICES" | grep -i ctcu | tr '\n' ' ')"
    log_info "CoreSight sinks in $DC_CS_DEVICES: '${dpm_sinks}' ctcu: '${dpm_ctcu:-none}'"
    if [ -z "$dpm_sinks" ] && [ -z "$DC_QDSS_REASON" ]; then
        DC_QDSS_REASON="no CoreSight TMC sink under $DC_CS_DEVICES (QDSS needs a CoreSight sink on the Config 2/overlay image)"
    fi
    if [ "$dpm_help_q" -eq 1 ] && [ -n "$dpm_sinks" ]; then
        DC_QDSS_OK=1
    fi

    case "$dpm_req" in
        auto)
            DC_MEMORY_OK=1
            ;;
        memory)
            DC_MEMORY_OK=1
            ;;
        qdss)
            if [ "$DC_QDSS_OK" -ne 1 ]; then
                DC_SKIP_REASON="QDSS mode requested but unavailable: $DC_QDSS_REASON"
                return 1
            fi
            ;;
    esac
    log_info "Mode selection: requested=$dpm_req memory=$DC_MEMORY_OK qdss=$DC_QDSS_OK qdss_mask=$DC_QDSS_MASK (${DC_QDSS_MASK_SRC}) reason='${DC_QDSS_REASON}'"
    return 0
}

# diag_cycle_holders: print the pids holding a /dev/diag* node open.
diag_cycle_holders() {
    for dch_fd in /proc/[0-9]*/fd/*; do
        [ -L "$dch_fd" ] || continue
        dch_tgt="$(readlink "$dch_fd" 2>/dev/null)" || continue
        case "$dch_tgt" in
            /dev/diag | /dev/diag[0-9]* | /dev/diag_*)
                dch_pid="${dch_fd#/proc/}"
                printf '%s\n' "${dch_pid%%/*}"
                ;;
        esac
    done | sort -u
}

# diag_cycle_new_holders: holders that were not there at the baseline.
diag_cycle_new_holders() {
    dcn_out=""
    for dcn_pid in $(diag_cycle_holders); do
        case " $DC_HOLDERS_BASE " in
            *" $dcn_pid "*) ;;
            *) dcn_out="$dcn_out $dcn_pid" ;;
        esac
    done
    printf '%s\n' "$dcn_out"
}

# diag_cycle_dir_bytes <dir>: total size of every file below <dir>.
diag_cycle_dir_bytes() {
    [ -d "$1" ] || {
        printf '0\n'
        return 0
    }
    find "$1" -type f 2>/dev/null | while IFS= read -r dcb_file; do
        wc -c <"$dcb_file" 2>/dev/null || printf '0\n'
    done | awk '{ s += $1 } END { print s + 0 }'
}

# diag_cycle_klog_mark / diag_cycle_klog_faults <label> <dir>
diag_cycle_klog_mark() {
    DC_KMARK="$(dmesg 2>/dev/null | wc -l | awk '{ print $1 + 0 }')"
    # The last ring line is the cursor: a full ring keeps wc -l constant, but
    # the cursor line still locates where the window starts.
    DC_KMARK_LINE="$(dmesg 2>/dev/null | tail -n 1)"
}

# Returns 0 when the window is clean, 1 when counted faults were found.
diag_cycle_klog_faults() {
    dkf_label="$1"
    dkf_dir="$2"
    mkdir -p "$dkf_dir" || return 1
    dkf_total="$(dmesg 2>/dev/null | wc -l | awk '{ print $1 + 0 }')"
    dkf_from="$DC_KMARK"
    dkf_cur=0
    if [ -n "$DC_KMARK_LINE" ]; then
        dkf_cur="$(dmesg 2>/dev/null | awk -v m="$DC_KMARK_LINE" '$0 == m { n = NR } END { print n + 0 }')"
    fi
    if [ "${dkf_cur:-0}" -gt 0 ]; then
        dkf_from="$dkf_cur"
        log_info "$dkf_label: window starts after cursor line $dkf_cur (mark count $DC_KMARK, ring now $dkf_total)"
    elif [ "$dkf_total" -le "$dkf_from" ]; then
        log_warn "$dkf_label: cursor line not found and line count did not grow ($dkf_total <= mark $dkf_from): ring wrapped or full; scanning the whole ring"
        dkf_from=0
    fi
    DC_FAULT_FIRST=""
    log_info "$dkf_label kernel scan: source=dmesg, window=ring lines after $dkf_from of $dkf_total, bus-error ERE='$DC_FAULT_ERE', fault block module filter='$DC_FAULT_MODULES', benign filter=none (only fault blocks outside the module filter are set aside, printed as KERNEL-OTHER-FAULT)"
    dmesg 2>/dev/null | tail -n "+$((dkf_from + 1))" >"$dkf_dir/kernel-window.log"
    dkf_lines="$(wc -l <"$dkf_dir/kernel-window.log" | awk '{ print $1 + 0 }')"
    dkf_sig="$(grep -c -E "$DC_FAULT_ERE" "$dkf_dir/kernel-window.log" 2>/dev/null)" || dkf_sig=0
    dkf_attr=0
    if kernel_fault_report "$dkf_dir/kernel-window.log" "$DC_FAULT_MODULES" "$dkf_dir" "$dkf_label"; then
        dkf_attr=1
    fi
    if [ "$dkf_sig" -gt 0 ]; then
        dkf_shown=$dkf_sig
        [ "$dkf_shown" -gt 10 ] && dkf_shown=10
        grep -E "$DC_FAULT_ERE" "$dkf_dir/kernel-window.log" | head -n 10 | while IFS= read -r dkf_line; do
            log_info "KERNEL-EVIDENCE rule=bus-error ERE: $dkf_line"
        done
        log_info "$dkf_label bus-error signature lines: matched $dkf_sig, shown $dkf_shown (all in $dkf_dir/kernel-window.log)"
        DC_FAULT_FIRST="$(grep -m 1 -E "$DC_FAULT_ERE" "$dkf_dir/kernel-window.log" | cut -c1-200)"
    fi
    if [ -z "$DC_FAULT_FIRST" ] && [ "$dkf_attr" -eq 1 ]; then
        DC_FAULT_FIRST="$(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$dkf_dir/kernel-faults.log" 2>/dev/null | cut -c1-200)"
        [ -n "$DC_FAULT_FIRST" ] || DC_FAULT_FIRST="$(head -n 1 "$dkf_dir/kernel-faults.log" 2>/dev/null | cut -c1-200)"
        DC_FAULT_FIRST="rule=attributed fault block ($DC_FAULT_MODULES): $DC_FAULT_FIRST"
    elif [ -n "$DC_FAULT_FIRST" ]; then
        DC_FAULT_FIRST="rule=bus-error ERE: $DC_FAULT_FIRST"
    fi
    log_info "$dkf_label kernel window summary: collected=$dkf_lines lines, benign=0, counted bus-error signature lines=$dkf_sig, attributed fault block=$dkf_attr"
    if [ "$dkf_sig" -gt 0 ] || [ "$dkf_attr" -eq 1 ]; then
        DC_FAULTS_TOTAL=$((DC_FAULTS_TOTAL + 1))
        return 1
    fi
    return 0
}

# diag_cycle_sources_enabled: print each CoreSight device with enable_source=1.
diag_cycle_sources_enabled() {
    for dse_dev in "$DC_CS_DEVICES"/*; do
        [ -r "$dse_dev/enable_source" ] || continue
        dse_val="$(cat "$dse_dev/enable_source" 2>/dev/null)" || dse_val="?"
        if [ "$dse_val" != "0" ]; then
            printf '%s=%s\n' "${dse_dev##*/}" "$dse_val"
        fi
    done
}

# diag_cycle_read_mgmt <out-file>: read every TMC mgmt register under a
# watchdog. Returns 1 when a read failed or hung; prints each failure.
diag_cycle_read_mgmt() {
    drm_bad=0
    drm_n=0
    : >"$1"
    for drm_f in "$DC_CS_DEVICES"/*/mgmt/*; do
        [ -f "$drm_f" ] || continue
        drm_n=$((drm_n + 1))
        diag_run_with_timeout 5 cat "$drm_f" >>"$1" 2>"$1.err"
        drm_rc=$?
        if [ "$drm_rc" -ne 0 ]; then
            drm_bad=$((drm_bad + 1))
            log_info "mgmt read failed rc=$drm_rc: $drm_f $(head -n 1 "$1.err" 2>/dev/null)"
        fi
    done
    log_info "mgmt registers read: files=$drm_n failed=$drm_bad"
    [ "$drm_bad" -eq 0 ]
}

# diag_cycle_stats <file-of-numbers>: print "n min median max".
diag_cycle_stats() {
    sort -n "$1" | awk '
        { a[NR] = $1 }
        END {
            if (NR == 0) { print "0 0 0 0"; exit }
            if (NR % 2) m = a[(NR + 1) / 2]; else m = (a[NR / 2] + a[NR / 2 + 1]) / 2
            printf "%d %s %s %s\n", NR, a[1], m, a[NR]
        }'
}

diag_cycle_why() {
    if [ -n "$DC_WHY" ]; then
        DC_WHY="$DC_WHY; $1"
    else
        DC_WHY="$1"
    fi
}

# Report a diag-router that is gone after a cycle: FAIL reason, backtrace of the
# captured pid (directory created first) and the router log tail.
# Args: mode idx router_pid_at_start cycle_dir
diag_cycle_router_gone() {
    drg_mode="$1"; drg_idx="$2"; drg_pid="$3"; drg_dir="$4"
    drg_bt="$drg_dir.router"
    if [ -z "$drg_pid" ]; then
        diag_cycle_why "no diag-router was running at cycle start and none is running after the cycle [$drg_mode #$drg_idx]"
    else
        diag_cycle_why "diag-router (pid $drg_pid at cycle start) is gone after the cycle; it died during diag_mdlog $drg_mode logging (diag-router crash, see backtrace and router log tail)"
        log_info "[$drg_mode #$drg_idx] diag-router pid $drg_pid died during the cycle: printing its backtrace and log tail"
        if ! mkdir -p "$drg_bt" 2>/dev/null; then
            drg_bt="${DIAG_RUN_DIR:-.}"
            log_warn "[$drg_mode #$drg_idx] cannot create $drg_dir.router, backtrace goes to $drg_bt"
        fi
        if command -v coredump_log_backtrace >/dev/null 2>&1; then
            coredump_log_backtrace "$drg_pid" "diag-router-$drg_mode-$drg_idx" "$drg_bt" 10 || true
        fi
    fi
    diag_log_tail "diag-router-$drg_mode-$drg_idx" "${DIAG_ROUTER_LOG:-${DIAG_RUN_DIR:-.}/diag_router.log}" 40
}

# diag_cycle_once <memory|qdss> <index>
# One bounded start, dwell, stop cycle of diag_mdlog with every check. Sets
# DC_WHY (empty on success), DC_START_MS (first non-empty file, empty when
# not seen while running), DC_STOP_MS, DC_BYTES and DC_FILES.
diag_cycle_once() {
    dco_mode="$1"
    dco_idx="$2"
    DC_WHY=""
    DC_START_MS=""
    DC_STOP_MS=""
    DC_BYTES=0
    DC_FILES=0
    dco_dir="$DIAG_RUN_DIR/${dco_mode}_$dco_idx"
    dco_log="$dco_dir.log"

    if [ "$dco_mode" = "qdss" ]; then
        DIAG_QDSS_MASK="$DC_QDSS_MASK"
        DIAG_ETR_BUFFER_SIZE="$DC_ETR_SIZE"
    else
        DIAG_QDSS_MASK=""
        DIAG_ETR_BUFFER_SIZE=""
    fi

    dco_router0="$(diag_find_active_router_pid || true)"
    diag_cycle_klog_mark
    dco_t0="$(get_monotonic_ms)"
    log_info "[$dco_mode #$dco_idx] start timeout=${DC_START_TIMEOUT_SECS}s dwell=${DC_DWELL_SECS}s stop_timeout=${DIAG_STOP_TIMEOUT_SECS}s"
    if ! diag_start_mdlog_session normal "$dco_dir" "$dco_log"; then
        diag_cycle_why "diag_mdlog could not be launched (output dir $dco_dir)"
        return 1
    fi
    dco_pid="$DIAG_LAST_PID"
    dco_deadline=$((dco_t0 + DC_START_TIMEOUT_SECS * 1000))
    dco_died=0
    while :; do
        if ! diag_pid_alive "$dco_pid"; then
            dco_died=1
            break
        fi
        if [ "$(diag_nonempty_file_count "$dco_dir")" -gt 0 ]; then
            DC_START_MS=$(($(get_monotonic_ms) - dco_t0))
            break
        fi
        if [ "$(get_monotonic_ms)" -ge "$dco_deadline" ]; then
            break
        fi
        sleep "$DC_POLL"
    done

    if [ "$dco_died" -eq 0 ] && ! diag_wait_pid_duration "$dco_pid" "$DC_DWELL_SECS"; then
        dco_died=1
    fi
    if [ "$dco_died" -eq 1 ]; then
        diag_cycle_why "diag_mdlog pid $dco_pid exited by itself before the stop request"
        diag_log_tail "mdlog-$dco_mode-$dco_idx" "$dco_log" 40
    fi

    dco_s0="$(get_monotonic_ms)"
    diag_stop_pid "$dco_pid" "$DIAG_STOP_TIMEOUT_SECS"
    dco_rc=$?
    DC_STOP_MS=$(($(get_monotonic_ms) - dco_s0))
    if [ "$dco_rc" -eq 2 ]; then
        DC_TERM_STOPS=$((DC_TERM_STOPS + 1))
        log_warn "[$dco_mode #$dco_idx] SIGINT did not stop pid $dco_pid within ${DIAG_STOP_TIMEOUT_SECS}s, SIGTERM did (diag_stop_pid rc=2); SIGTERM stops so far $DC_TERM_STOPS, limit ${DIAG_MAX_TERM_STOPS:-unset (report only)}"
        # A shell-backgrounded child inherits SIGINT as ignored, so an unset
        # limit only reports; set DIAG_MAX_TERM_STOPS=0 to require SIGINT stops.
        if [ -n "${DIAG_MAX_TERM_STOPS:-}" ] && [ "$DC_TERM_STOPS" -gt "$DIAG_MAX_TERM_STOPS" ]; then
            diag_cycle_why "graceful stop failed: SIGINT ignored, SIGTERM needed (count $DC_TERM_STOPS > DIAG_MAX_TERM_STOPS=$DIAG_MAX_TERM_STOPS)"
        fi
    elif [ "$dco_rc" -ne 0 ] && [ "$dco_died" -eq 0 ]; then
        diag_cycle_why "stop was not clean (diag_stop_pid rc=$dco_rc: 3=needed KILL, 1=still alive after KILL)"
    fi
    if diag_pid_alive "$dco_pid"; then
        diag_cycle_why "diag_mdlog pid $dco_pid still alive after stop"
    fi
    dco_left="$(diag_cycle_live_mdlog | tr '\n' ' ')"
    if [ -n "$dco_left" ]; then
        diag_cycle_why "leftover diag_mdlog process(es): $dco_left"
    fi
    dco_new="$(diag_cycle_new_holders)"
    if [ -n "${dco_new# }" ]; then
        diag_cycle_why "/dev/diag* still held by new pid(s):$dco_new"
    fi
    if [ -z "$(diag_find_active_router_pid || true)" ]; then
        diag_cycle_router_gone "$dco_mode" "$dco_idx" "$dco_router0" "$dco_dir"
    fi

    DC_FILES="$(diag_nonempty_file_count "$dco_dir")"
    DC_BYTES="$(diag_cycle_dir_bytes "$dco_dir")"
    if [ "$dco_mode" = "qdss" ] && [ "$dco_died" -eq 1 ] && grep -q -E 'byte_cntr - block_size open fail|diag_qdss_init failed' "$dco_log" 2>/dev/null; then
        dco_evid="$(grep -m 1 -E 'byte_cntr - block_size open fail' "$dco_log" 2>/dev/null | cut -c1-200)"
        diag_cycle_why "diag_mdlog QDSS init failed, no TMC byte counter (block_size) node; CTCU byte counter missing in the kernel (qualcomm-linux/kernel#1796): ${dco_evid:-diag_qdss_init failed}"
    fi
    if [ "$DC_FILES" -eq 0 ]; then
        if [ "$dco_mode" = "qdss" ] && ! diag_cycle_cs_names "$DC_CS_DEVICES" | grep -qi ctcu; then
            diag_cycle_why "empty log file set in QDSS mode and no CTCU byte counter device under $DC_CS_DEVICES (qualcomm-linux/kernel#1796)"
        else
            diag_cycle_why "no non-empty log file under $dco_dir"
        fi
        diag_log_tail "mdlog-$dco_mode-$dco_idx" "$dco_log" 40
    fi

    if ! diag_cycle_klog_faults "[$dco_mode #$dco_idx]" "$dco_dir.kernel"; then
        diag_cycle_why "kernel fault/bus-error lines in the cycle window, first counted: ${DC_FAULT_FIRST:-unknown} ($dco_dir.kernel/kernel-window.log)"
    fi

    log_info "[$dco_mode #$dco_idx] pid=$dco_pid first_data_ms=${DC_START_MS:-not-seen} stop_ms=$DC_STOP_MS files=$DC_FILES bytes=$DC_BYTES result=${DC_WHY:-ok}"
    [ -z "$DC_WHY" ]
}
