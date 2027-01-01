#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Concurrent FastRPC session helpers: start several fastrpc_test processes at
# once, classify each one, and judge a round by the sessions, leaked file
# descriptors, the kernel log window and the DSP remoteproc state.
#
# Needs functestlib.sh, lib_fastrpc.sh and the result contract of the caller.
# Globals set by fcs_prereq: FCS_BIN_DIR (absolute), FCS_OUT (evidence dir).
# Globals read by fcs_round: FCS_TIMEOUT (seconds per session).

# Kernel fault attribution and the crash/recovery signatures of a DSP
# FastRPC driver and compute-cb devices plus the DSP remoteproc; unrelated SMMU
# faults (display, USB) are not attributed to the round.
FCS_MODULE_RE='fastrpc|remoteproc|qcom_q6v5|qcom.*pas'
FCS_CRASH_ERE='remoteproc[0-9]*.*(crash|fatal error|recovery|watchdog)|qcom_q6v5.*(fatal|watchdog)|subsystem restart'
# Only lines whose emitting device (the text before the first colon) is a
# fastrpc device; the matched lines are printed on a FAIL.
FCS_ERROR_ERE='^[^:]*fastrpc[^:]*: .*(error|failed)'

# fcs_now_cs
# Print the uptime in centiseconds. Returns: 0.
fcs_now_cs() {
    awk '{ printf "%d\n", $1 * 100 }' /proc/uptime 2>/dev/null
}

# fcs_prereq BIN_DIR OUT_DIR TIMEOUT
# Finish with SKIP unless root, the shell tools, fastrpc_test, its DSP skeleton
# set and a readable kernel log are available, then seed the wall clock once.
# Sets FCS_BIN_DIR, FCS_OUT, FCS_TIMEOUT, RUN_BIN.
fcs_prereq() {
    FCS_TIMEOUT=$3
    if [ "$(id -u 2>/dev/null)" != 0 ]; then
        test_result_finish SKIP "FastRPC sessions need root to open /dev/fastrpc-* and read the kernel log"
    fi
    if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sleep kill mkdir find tr readlink date cat; then
        test_result_finish SKIP "image lacks the shell tools the FastRPC session helpers need"
    fi
    if [ ! -x "$1/fastrpc_test" ]; then
        test_result_finish SKIP "fastrpc_test is unavailable, expected $1/fastrpc_test"
    fi
    FCS_BIN_DIR=$(cd "$1" && pwd) || test_result_finish SKIP "cannot enter --bin-dir $1"
    # shellcheck disable=SC2034 # Read by fastrpc_validate_runtime_artifacts.
    RUN_BIN="$FCS_BIN_DIR/fastrpc_test"
    fastrpc_setup_runtime_layout
    if ! fastrpc_validate_runtime_artifacts; then
        test_result_finish SKIP "FastRPC runtime set incomplete: $FASTRPC_ARTIFACT_ERROR"
    fi
    if ! kernel_log_mark >/dev/null; then
        test_result_finish SKIP "kernel log is not readable, kernel fault evidence is unavailable"
    fi
    FCS_OUT=$(test_create_run_directory "$2") ||
        test_result_finish FAIL "cannot create the evidence directory below $2"
    log_info "Evidence: $FCS_OUT"
    # Seed a sane wall clock and let NTP settle once before the first session,
    # so log timestamps are meaningful; durations use /proc/uptime (fcs_now_cs).
    ensure_reasonable_clock || log_warn "System clock is still before 2020, log timestamps may read 1970"
    wait_for_time_sync || log_info "Clock not synchronized (no time source or not yet synced), durations use the uptime clock"
}

# fcs_domain_runnable DOMAIN_ID
# Returns 0 when the domain endpoint exists and its remoteproc is running.
# When FASTRPC_HEALTHCHECK_TSV is present and non-empty and has a row for the
# domain, that row must say "online" (the shared discovery's verdict).
fcs_domain_runnable() {
    if [ -s "${FASTRPC_HEALTHCHECK_TSV:-/dev/null}" ]; then
        fdr_hc=$(fastrpc_healthcheck_record "$1")
        if [ -n "$fdr_hc" ]; then
            fdr_hs=$(printf '%s\n' "$fdr_hc" | awk -F '\t' '{print $2}')
            [ "$fdr_hs" = online ] || return 1
        fi
    fi
    fastrpc_domain_endpoint_available "$1" || return 1
    fdr_entry=$(fastrpc_remoteproc_domain_state "$1") || return 1
    [ "${fdr_entry%%|*}" = running ]
}

# fcs_runnable_domains
# Print the runnable domain ids, space separated, CDSP first. A domain is
# runnable when its /dev/fastrpc-* endpoint exists and its remoteproc runs.
# Ids come from fastrpc_domain_table. Per domain the endpoint under /dev and the
# remoteproc state are checked directly (plus the healthcheck TSV when present):
# the shared discovery walks the whole device tree once per absent firmware with
# a process per node, which took longer than the 20 minute definition budget on
# a small board.
fcs_runnable_domains() {
    frd_all=""
    for frd_d in $(fastrpc_domain_table | awk -F '|' '{print $1}'); do
        if fcs_domain_runnable "$frd_d"; then
            frd_all=$(append_unique "$frd_all" "$frd_d")
        else
            log_info "[FCS-DISCOVERY] domain=$(domain_to_name "$frd_d") runnable=no" >&2
        fi
    done
    frd_first=""
    case " $frd_all " in
        *" 3 "*) frd_first="3" ;;
    esac
    frd_rest=""
    for frd_d in $frd_all; do
        [ "$frd_d" = "$frd_first" ] || frd_rest=$(append_unique "$frd_rest" "$frd_d")
    done
    printf '%s\n' "$(printf '%s %s' "$frd_first" "$frd_rest" | awk '{ $1 = $1; print }')"
}

# fcs_select_domain NAME
# Set FCS_DOMAIN to the domain called NAME, or to the first runnable one when
# NAME is empty. Finish with SKIP when it is not runnable, FAIL for a bad name.
fcs_select_domain() {
    if [ -n "$1" ]; then
        FCS_DOMAIN=$(name_to_domain "$1")
        if [ -z "$FCS_DOMAIN" ]; then
            test_result_finish FAIL "unknown --domain-name $1, use adsp, cdsp, cdsp1, gdsp0 or gdsp1"
        fi
        if ! fcs_domain_runnable "$FCS_DOMAIN"; then
            test_result_finish SKIP "domain $1 is not runnable: needs /dev/fastrpc-$(domain_to_endpoint_label "$FCS_DOMAIN")[-secure] and a running remoteproc"
        fi
    else
        fsd_list=$(fcs_runnable_domains)
        FCS_DOMAIN=${fsd_list%% *}
        if [ -z "$FCS_DOMAIN" ]; then
            test_result_finish SKIP "no runnable FastRPC domain: no endpoint with a running remoteproc"
        fi
    fi
    log_info "Domain: $(domain_to_name "$FCS_DOMAIN") id=$FCS_DOMAIN pd-modes=$(domain_supported_pds "$FCS_DOMAIN")"
}

# fcs_compute_cb_count DOMAIN_ID
# Print the number of enabled compute-cb nodes below the fastrpc node whose
# "label" is the domain. DT root: FCS_DT_ROOT, else the runtime device tree.
# Returns: 0, or 1 with "unknown" printed when no compute-cb of the domain is
# described.
fcs_compute_cb_count() {
    fcc_label=$(domain_to_endpoint_label "$1")
    fcc_root=${FCS_DT_ROOT:-}
    if [ -z "$fcc_root" ]; then
        for fcc_r in /proc/device-tree /sys/firmware/devicetree/base; do
            if [ -d "$fcc_r" ]; then
                fcc_root=$fcc_r
                break
            fi
        done
    fi
    if [ -z "$fcc_label" ] || [ ! -d "$fcc_root" ]; then
        printf 'unknown\n'
        return 1
    fi
    fcc_seen=0
    fcc_on=0
    # /proc/device-tree is a symlink: find does not descend into a symlink
    # operand without a trailing slash and listed no node (count "unknown").
    # shellcheck disable=SC2044 # Device-tree node names hold no blanks.
    for fcc_cb in $(find "${fcc_root%/}/" -type d -name 'compute-cb*' 2>/dev/null); do
        fcc_parent=$(dirname "$fcc_cb")
        [ -r "$fcc_parent/label" ] || continue
        fcc_plabel=$(tr -d '\000' <"$fcc_parent/label" 2>/dev/null)
        [ "$fcc_plabel" = "$fcc_label" ] || continue
        fcc_seen=$((fcc_seen + 1))
        fcc_ok=1
        for fcc_n in "$fcc_cb" "$fcc_parent"; do
            if [ -r "$fcc_n/status" ]; then
                case "$(tr -d '\000' <"$fcc_n/status" 2>/dev/null)" in
                    okay|ok) ;;
                    *) fcc_ok=0 ;;
                esac
            fi
        done
        fcc_on=$((fcc_on + fcc_ok))
    done
    if [ "$fcc_seen" -eq 0 ]; then
        printf 'unknown\n'
        return 1
    fi
    printf '%s\n' "$fcc_on"
}

# fcs_specs DOMAIN_ID COUNT PD
# Print COUNT session specs "domain:pd", space separated.
fcs_specs() {
    fsp_out=""
    fsp_i=0
    while [ "$fsp_i" -lt "$2" ]; do
        fsp_out="$fsp_out $1:$3"
        fsp_i=$((fsp_i + 1))
    done
    printf '%s\n' "${fsp_out# }"
}

# fcs_session_worker BIN_DIR TIMEOUT DIR TAG DOMAIN PD
# Run one fastrpc_test session bounded by TIMEOUT seconds, in a subshell to be
# started with &. Writes DIR/TAG.log, TAG.rc, TAG.t (start and end, cs) and the
# marker TAG.timeout when the watchdog had to kill it. DIR must be absolute.
fcs_session_worker() {
    (
        fsw_t0=$(fcs_now_cs)
        if ! cd "$1"; then
            printf '127\n' >"$3/$4.rc"
            exit 0
        fi
        ./fastrpc_test -d "$5" -t linux -U "$6" >"$3/$4.log" 2>&1 &
        fsw_pid=$!
        printf '%s\n' "$fsw_pid" >"$3/$4.pid"
        (
            # Poll once a second so no long sleep outlives the session
            fsw_left=$2
            while [ "$fsw_left" -gt 0 ] && kill -0 "$fsw_pid" 2>/dev/null; do
                sleep 1
                fsw_left=$((fsw_left - 1))
            done
            if kill -0 "$fsw_pid" 2>/dev/null && [ "$(cat "/proc/$fsw_pid/comm" 2>/dev/null)" = fastrpc_test ]; then
                : >"$3/$4.timeout"
                kill -TERM "$fsw_pid" 2>/dev/null
                sleep 2
                if [ "$(cat "/proc/$fsw_pid/comm" 2>/dev/null)" = fastrpc_test ]; then
                    kill -KILL "$fsw_pid" 2>/dev/null
                fi
            fi
        ) >/dev/null 2>&1 &
        fsw_wd=$!
        printf '%s\n' "$fsw_wd" >>"$3/$4.pid"
        wait "$fsw_pid"
        fsw_rc=$?
        kill "$fsw_wd" 2>/dev/null
        wait "$fsw_wd" 2>/dev/null
        printf '%s %s\n' "$fsw_t0" "$(fcs_now_cs)" >"$3/$4.t"
        printf '%s\n' "$fsw_rc" >"$3/$4.rc"
    )
}

# fcs_session_result DIR TAG
# Print pass, fail or timeout for a finished session.
fcs_session_result() {
    if [ -e "$1/$2.timeout" ]; then
        printf 'timeout\n'
        return 0
    fi
    fsr_rc=$(cat "$1/$2.rc" 2>/dev/null)
    if [ "$fsr_rc" = 0 ] && fastrpc_log_reports_success "$1/$2.log"; then
        printf 'pass\n'
    else
        printf 'fail\n'
    fi
}

# fcs_leaked_holders
# Print "pid fd-target" for every fastrpc_test process holding a /dev/fastrpc-*
# descriptor. Daemons such as adsprpcd legitimately hold them and are ignored.
fcs_leaked_holders() {
    for flh_fd in /proc/[0-9]*/fd/*; do
        flh_t=$(readlink "$flh_fd" 2>/dev/null) || continue
        case "$flh_t" in
            /dev/fastrpc-*) ;;
            *) continue ;;
        esac
        flh_p=${flh_fd#/proc/}
        flh_p=${flh_p%%/*}
        flh_c=$(cat "/proc/$flh_p/comm" 2>/dev/null)
        if [ "$flh_c" = fastrpc_test ]; then
            printf '%s %s\n' "$flh_p" "$flh_t"
        fi
    done
}

# fcs_journal_cursor
# Print the current journal cursor, or nothing when journalctl is absent.
fcs_journal_cursor() {
    command -v journalctl >/dev/null 2>&1 || return 0
    journalctl -n 0 --show-cursor --no-pager 2>/dev/null | sed -n 's/^-- cursor: //p' | tail -n 1
}

# fcs_session_journal DIR TAG CURSOR
# Print the journal lines of the failed session's fastrpc_test process (pid on
# line 1 of DIR/TAG.pid) logged after CURSOR. libadsprpc reports the failing
# step and the DSP loader error only to syslog. Returns: 0.
fcs_session_journal() {
    command -v journalctl >/dev/null 2>&1 || return 0
    fsj_pid=$(sed -n 1p "$1/$2.pid" 2>/dev/null)
    case "$fsj_pid" in
        ''|*[!0-9]*) return 0 ;;
    esac
    if [ -n "$3" ]; then
        journalctl -q --no-pager -o short-monotonic --after-cursor="$3" "_PID=$fsj_pid" >"$1/$2.journal" 2>/dev/null
    else
        journalctl -q --no-pager -o short-monotonic -b "_PID=$fsj_pid" >"$1/$2.journal" 2>/dev/null
    fi
    if [ -s "$1/$2.journal" ]; then
        log_file_with_label_escaped "JOURNAL-$2" "$1/$2.journal" 60
    else
        log_info "[FCS] $2 pid=$fsj_pid: no journal lines"
    fi
    return 0
}

# fcs_round LABEL "SPECS" MUST_PASS STRICT
# Start every session of SPECS at once, wait for each, then judge the round.
# MUST_PASS sessions have to pass, further ones may fail but never time out.
# STRICT=1 also fails on FastRPC error lines of the kernel log window (leave 0
# when sessions are expected to be refused).
# The remoteproc state is checked for the session domains, or for FCS_STATE_DOMAINS
# when set (sessions aimed at a domain that has no remoteproc).
# Sets FCS_ROUND_PASS/FAIL/TIMEOUT, FCS_ROUND_WALL_CS, FCS_ROUND_MAX_CS (the
# slowest session) and FCS_ROUND_REASON. Returns 0 when the round is good.
fcs_round() {
    fr_label=$1
    fr_specs=$2
    fr_must=$3
    fr_strict=${4:-0}
    FCS_ROUND_PASS=0
    FCS_ROUND_FAIL=0
    FCS_ROUND_TIMEOUT=0
    FCS_ROUND_WALL_CS=0
    FCS_ROUND_MAX_CS=0
    FCS_ROUND_REASON=""
    fr_bad=0
    fr_dir="$FCS_OUT/$fr_label"
    if ! mkdir -p "$fr_dir"; then
        FCS_ROUND_REASON="cannot create $fr_dir"
        return 1
    fi
    fr_mark=$(kernel_log_mark) || fr_mark=""
    fr_cursor=$(fcs_journal_cursor)
    fr_t0=$(fcs_now_cs)
    fr_n=0
    fr_pids=""
    fr_domains=""
    FCS_ACTIVE_DIR=$fr_dir
    for fr_spec in $fr_specs; do
        fr_n=$((fr_n + 1))
        fr_domains=$(append_unique "$fr_domains" "${fr_spec%%:*}")
        fcs_session_worker "$FCS_BIN_DIR" "$FCS_TIMEOUT" "$fr_dir" "s$fr_n" "${fr_spec%%:*}" "${fr_spec##*:}" &
        fr_pids="$fr_pids $!"
    done
    FCS_WORKER_PIDS=$fr_pids
    for fr_pid in $fr_pids; do
        wait "$fr_pid"
    done
    FCS_WORKER_PIDS=""
    FCS_ROUND_WALL_CS=$(($(fcs_now_cs) - fr_t0))

    fr_i=1
    while [ "$fr_i" -le "$fr_n" ]; do
        fr_res=$(fcs_session_result "$fr_dir" "s$fr_i")
        fr_spec=$(printf '%s\n' "$fr_specs" | awk -v n="$fr_i" '{ print $n }')
        fr_ts=$(cat "$fr_dir/s$fr_i.t" 2>/dev/null)
        fr_dur=0
        if [ -n "$fr_ts" ]; then
            # shellcheck disable=SC2086 # Two numeric words.
            set -- $fr_ts
            fr_dur=$(($2 - $1))
        fi
        if [ "$fr_dur" -gt "$FCS_ROUND_MAX_CS" ]; then
            FCS_ROUND_MAX_CS=$fr_dur
        fi
        log_info "[FCS] $fr_label session=$fr_i domain=${fr_spec%%:*} pd=${fr_spec##*:} rc=$(cat "$fr_dir/s$fr_i.rc" 2>/dev/null) result=$fr_res duration_ms=$((fr_dur * 10))"
        case "$fr_res" in
            pass) FCS_ROUND_PASS=$((FCS_ROUND_PASS + 1)) ;;
            timeout) FCS_ROUND_TIMEOUT=$((FCS_ROUND_TIMEOUT + 1)) ;;
            *) FCS_ROUND_FAIL=$((FCS_ROUND_FAIL + 1)) ;;
        esac
        if [ "$fr_res" != pass ]; then
            log_file_with_label_escaped "FASTRPC-s$fr_i" "$fr_dir/s$fr_i.log" 40
            fcs_session_journal "$fr_dir" "s$fr_i" "$fr_cursor"
        fi
        fr_i=$((fr_i + 1))
    done
    log_info "[FCS-ROUND] $fr_label sessions=$fr_n pass=$FCS_ROUND_PASS fail=$FCS_ROUND_FAIL timeout=$FCS_ROUND_TIMEOUT must_pass=$fr_must wall_ms=$((FCS_ROUND_WALL_CS * 10)) slowest_ms=$((FCS_ROUND_MAX_CS * 10))"

    if [ "$FCS_ROUND_TIMEOUT" -gt 0 ]; then
        FCS_ROUND_REASON="$FCS_ROUND_REASON; $FCS_ROUND_TIMEOUT session(s) hung past ${FCS_TIMEOUT}s"
        fr_bad=1
    fi
    if [ "$FCS_ROUND_PASS" -lt "$fr_must" ]; then
        FCS_ROUND_REASON="$FCS_ROUND_REASON; only $FCS_ROUND_PASS of $fr_must required session(s) passed"
        fr_bad=1
    fi

    # A session that outlives its worker still holds the endpoint
    fr_w=0
    fr_hold=$(fcs_leaked_holders)
    while [ -n "$fr_hold" ] && [ "$fr_w" -lt 5 ]; do
        sleep 1
        fr_w=$((fr_w + 1))
        fr_hold=$(fcs_leaked_holders)
    done
    if [ -n "$fr_hold" ]; then
        printf '%s\n' "$fr_hold" >"$fr_dir/leaked-fds.log"
        log_file_with_label_escaped LEAKED-FD "$fr_dir/leaked-fds.log" 20
        FCS_ROUND_REASON="$FCS_ROUND_REASON; fastrpc_test still holds /dev/fastrpc-* 5s after the round: $(printf '%s' "$fr_hold" | head -n 1)"
        fr_bad=1
    fi

    # Kernel log window: faults in the FastRPC paths, DSP crash or recovery
    if [ -z "$fr_mark" ] || ! kernel_log_since "$fr_mark" "$fr_dir/kernel.log"; then
        FCS_ROUND_REASON="$FCS_ROUND_REASON; kernel log window unavailable"
        fr_bad=1
    else
        # Attribute remoteproc messages to the tested domain(s) only, so another
        # DSP restarting meanwhile does not fail the round.
        fr_rp=""
        fr_rp_ok=1
        for fr_d in ${FCS_STATE_DOMAINS:-$fr_domains}; do
            fr_entry=$(fastrpc_remoteproc_domain_state "$fr_d") || fr_entry=""
            fr_rpp=${fr_entry#*|}
            fr_rpp=${fr_rpp%%|*}
            fr_rpn=${fr_rpp##*/}
            if [ -n "$fr_rpn" ] && [ "$fr_rpn" != "$fr_entry" ]; then
                fr_rp="${fr_rp:+$fr_rp|}$fr_rpn"
            else
                fr_rp_ok=0
            fi
        done
        fr_module_re=$FCS_MODULE_RE
        fr_crash_re=$FCS_CRASH_ERE
        if [ "$fr_rp_ok" -eq 1 ] && [ -n "$fr_rp" ]; then
            fr_module_re="fastrpc|($fr_rp)([^0-9]|\$)"
            fr_crash_re="($fr_rp)([^0-9]|\$).*(crash|fatal error|recovery|watchdog)"
        fi
        printf 'FastRPC round %s: remoteproc scope "%s" (crash regex: %s)\n' "$fr_label" "${fr_rp:-all remoteprocs}" "$fr_crash_re"
        kernel_fault_report "$fr_dir/kernel.log" "$fr_module_re" "$fr_dir" "FastRPC session round $fr_label"
        case $? in
            0)
                FCS_ROUND_REASON="$FCS_ROUND_REASON; kernel fault blocks in the FastRPC paths, see $fr_dir/kernel-faults.log"
                fr_bad=1
                ;;
            1) ;;
            *)
                FCS_ROUND_REASON="$FCS_ROUND_REASON; kernel fault scan unreadable"
                fr_bad=1
                ;;
        esac
        if grep -E -i "$fr_crash_re" "$fr_dir/kernel.log" >"$fr_dir/crash.log" 2>/dev/null && [ -s "$fr_dir/crash.log" ]; then
            log_file_with_label_escaped DSP-CRASH "$fr_dir/crash.log" 20
            FCS_ROUND_REASON="$FCS_ROUND_REASON; DSP crash or recovery logged during the round"
            fr_bad=1
        fi
        if [ "$fr_strict" -eq 1 ] &&
           grep -E -i "$FCS_ERROR_ERE" "$fr_dir/kernel.log" 2>/dev/null | grep -v -i -E 'non-fatal|deferred' >"$fr_dir/fastrpc-errors.log" &&
           [ -s "$fr_dir/fastrpc-errors.log" ]; then
            log_file_with_label_escaped FASTRPC-KERNEL-ERROR "$fr_dir/fastrpc-errors.log" 20
            FCS_ROUND_REASON="$FCS_ROUND_REASON; FastRPC driver errors logged although every session had to pass"
            fr_bad=1
        fi
    fi

    for fr_d in ${FCS_STATE_DOMAINS:-$fr_domains}; do
        fr_entry=$(fastrpc_remoteproc_domain_state "$fr_d") || fr_entry=""
        if [ "${fr_entry%%|*}" != running ]; then
            FCS_ROUND_REASON="$FCS_ROUND_REASON; $(domain_to_name "$fr_d") remoteproc state is '${fr_entry%%|*}' after the round"
            fr_bad=1
        fi
    done

    FCS_ROUND_REASON=${FCS_ROUND_REASON#; }
    [ "$fr_bad" -eq 0 ]
}

# fcs_median_min_max FILE
# Print "median min max" of the numbers in FILE, one per line. Returns 1 when empty.
fcs_median_min_max() {
    sort -n "$1" 2>/dev/null | awk '
        { v[NR] = $1 }
        END {
            if (NR == 0) exit 1
            m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
            printf "%.1f %s %s\n", m, v[1], v[NR]
        }'
}

# fcs_deadline_set SECONDS
# Start the suite time budget. Returns: 0.
fcs_deadline_set() {
    FCS_DEADLINE_START=$(get_monotonic_seconds)
    FCS_DEADLINE_SEC=$1
}

# fcs_deadline_hit
# Returns 0 when the budget set by fcs_deadline_set is used up, so the caller
# stops starting new rounds and still publishes its verdict inside the CI limit.
fcs_deadline_hit() {
    [ "${FCS_DEADLINE_SEC:-0}" -gt 0 ] || return 1
    [ $(($(get_monotonic_seconds) - FCS_DEADLINE_START)) -ge "$FCS_DEADLINE_SEC" ]
}

# fcs_check_count NAME VALUE MIN MAX
# Finish with FAIL unless VALUE is a decimal without leading zeros in MIN..MAX.
fcs_check_count() {
    case "$2" in
        ''|*[!0-9]*|0[0-9]*)
            test_result_finish FAIL "$1 requires a decimal count without leading zeros, got '$2'"
            ;;
    esac
    if [ "${#2}" -gt 6 ] || [ "$2" -lt "$3" ] || [ "$2" -gt "$4" ]; then
        test_result_finish FAIL "$1 must be between $3 and $4, got $2"
    fi
}

# fcs_count_processes
# Print the number of running fastrpc_test processes.
fcs_count_processes() {
    fcp_n=0
    for fcp_c in /proc/[0-9]*/comm; do
        if [ "$(cat "$fcp_c" 2>/dev/null)" = fastrpc_test ]; then
            fcp_n=$((fcp_n + 1))
        fi
    done
    printf '%s\n' "$fcp_n"
}

# fcs_pid_is_ours PID
# Returns 0 when PID is a live fastrpc_test or sleep, never this shell or its
# parent, so a recycled pid is not signalled.
fcs_pid_is_ours() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$1" != "$$" ] || return 1
    [ "$1" != "${PPID:-0}" ] || return 1
    fpo_c=$(cat "/proc/$1/comm" 2>/dev/null) || return 1
    case "$fpo_c" in
        fastrpc_test|sleep) return 0 ;;
    esac
    return 1
}

# fcs_cleanup_children
# Terminate fastrpc_test sessions still running, for the interrupt and exit
# paths. Only pids recorded by this run whose process is still a fastrpc_test
# or its sleep are signalled, so a stale or recycled pid never takes down the
# caller before it publishes its result.
fcs_cleanup_children() {
    fcc_cnt=0
    for fcc_p in ${FCS_WORKER_PIDS:-}; do
        if kill -0 "$fcc_p" 2>/dev/null && [ "$fcc_p" != "$$" ]; then
            kill "$fcc_p" 2>/dev/null || true
        fi
    done
    if [ -n "${FCS_ACTIVE_DIR:-}" ]; then
        for fcc_f in "$FCS_ACTIVE_DIR"/*.pid; do
            [ -f "$fcc_f" ] || continue
            fcc_line=0
            while read -r fcc_q; do
                fcc_line=$((fcc_line + 1))
                if [ "$fcc_line" -eq 2 ]; then
                    # Second line: the watchdog subshell of this run, stop it first
                    kill "$fcc_q" 2>/dev/null || true
                elif fcs_pid_is_ours "$fcc_q"; then
                    kill -KILL "$fcc_q" 2>/dev/null || true
                    fcc_cnt=$((fcc_cnt + 1))
                fi
            done <"$fcc_f"
            rm -f "$fcc_f"
        done
    fi
    log_info "[FCS-CLEANUP] killed $fcc_cnt leftover session process(es)"
    return 0
}

# fcs_effective_sessions DOMAIN_ID WANTED [RESERVE]
# Print the session count of one round, and log how it was chosen. A number
# is capped by the enabled compute-cb nodes of the domain. "auto" is those
# nodes less RESERVE (default 0) banks left for other clients such as the
# domain's daemon, at most 64 (a generic bound); 2, the smallest overlap,
# when the device tree describes no compute-cb of the domain.
fcs_effective_sessions() {
    fes_cb=$(fcs_compute_cb_count "$1") || fes_cb=unknown
    fes_n=$2
    fes_how="requested"
    case "$fes_cb" in
        ''|*[!0-9]*|0)
            if [ "$fes_n" = auto ]; then
                fes_n=2
                fes_how="auto, no compute-cb node of the domain in the device tree, smallest overlap"
            fi
            ;;
        *)
            if [ "$fes_n" = auto ]; then
                fes_n=$((fes_cb - ${3:-0}))
                fes_how="auto, compute-cb nodes less ${3:-0} reserved"
                if [ "$fes_n" -gt 64 ]; then
                    fes_n=64
                    fes_how="$fes_how, capped at the generic bound 64"
                fi
            elif [ "$fes_cb" -lt "$fes_n" ]; then
                fes_n=$fes_cb
                fes_how="requested, capped by the compute-cb nodes"
            fi
            ;;
    esac
    log_info "compute-cb nodes of $(domain_to_name "$1"): $fes_cb, sessions requested=$2 used=$fes_n ($fes_how)" >&2
    printf '%s\n' "$fes_n"
}
