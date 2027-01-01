#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# shellcheck disable=SC2034 # FDK_* results are consumed by the sourcing suites.

# FastRPC domain daemon helpers: SIGKILL a domain daemon (adsprpcd, cdsprpcd,
# ...) and measure its systemd respawn, endpoint reattach and FastRPC recovery.
# Needs functestlib.sh, lib_fastrpc.sh and lib_diag.sh. The caller sets:
# DOMAIN_NAME UNIT FRPC_DOMAIN EP_LABEL BIN_DIR TIMEOUT KILL_TO RESPAWN_TO
# RECOVERY_TO BOOT_TO RESPAWN_POLICY POLL_I OUT_DIR.

# fdk_unit_prop NAME
# Print one systemd property value of $UNIT. Returns the systemctl status.
fdk_unit_prop() {
    systemctl show -p "$1" --value "$UNIT" 2>/dev/null
}

# fdk_unit_running
# Returns: 0 when $UNIT is active/running, 1 otherwise.
fdk_unit_running() {
    [ "$(fdk_unit_prop ActiveState)" = active ] && [ "$(fdk_unit_prop SubState)" = running ]
}

# fdk_pid_alive PID
# Returns: 0 while PID exists and is not a zombie, 1 otherwise.
fdk_pid_alive() {
    [ -d "/proc/$1" ] || return 1
    case "$(awk '/^State:/ {print $2}' "/proc/$1/status" 2>/dev/null)" in
        Z|X|'')
            return 1
            ;;
    esac
    return 0
}

# fdk_holds_endpoint PID
# Returns: 0 when PID holds an open /dev/fastrpc-$EP_LABEL[-secure] node.
fdk_holds_endpoint() {
    for he_fd in /proc/"$1"/fd/*; do
        [ -L "$he_fd" ] || continue
        case "$(readlink "$he_fd" 2>/dev/null)" in
            /dev/fastrpc-"$EP_LABEL"|/dev/fastrpc-"$EP_LABEL"-secure)
                return 0
                ;;
        esac
    done
    return 1
}

# fdk_fd_count PID
# Print the number of open file descriptors of PID.
fdk_fd_count() {
    fc_n=0
    for fc_fd in /proc/"$1"/fd/*; do
        [ -L "$fc_fd" ] && fc_n=$((fc_n + 1))
    done
    printf '%s' "$fc_n"
}

# fdk_dump_fds PID
# Log the fd targets of PID, at most 30, for the console log.
fdk_dump_fds() {
    df_n=0
    for df_fd in /proc/"$1"/fd/*; do
        [ -L "$df_fd" ] || continue
        df_n=$((df_n + 1))
        [ "$df_n" -le 30 ] || break
        log_info "fd of pid $1: $(basename "$df_fd") -> $(readlink "$df_fd" 2>/dev/null)"
    done
}

# fdk_elapsed_ms START_MS
# Print the milliseconds since START_MS (get_monotonic_ms).
fdk_elapsed_ms() {
    printf '%s' $(($(get_monotonic_ms) - $1))
}

# fdk_transaction TIMEOUT LOG
# One signed-PD fastrpc_test run on the domain. Returns as fastrpc_run_transaction.
fdk_transaction() {
    fastrpc_run_transaction "$BIN_DIR" "$1" "$2" -d "$FRPC_DOMAIN" -t linux -U 0
}

# fdk_reset_start_limit
# Clear the failed state and start-limit counter of $UNIT.
fdk_reset_start_limit() {
    systemctl reset-failed "$UNIT" >/dev/null 2>&1 || true
}

# fdk_cleanup
# Leave $UNIT active/running. Returns: 0 on success, 1 when it cannot be started.
fdk_cleanup() {
    fdk_reset_start_limit
    if ! fdk_unit_running; then
        if systemctl start "$UNIT" >/dev/null 2>&1; then
            log_info "cleanup: started $UNIT"
        else
            log_fail "cleanup: could not restart $UNIT, it stays $(fdk_unit_prop ActiveState)/$(fdk_unit_prop SubState)"
            return 1
        fi
    fi
    return 0
}

# fdk_check_prerequisites
# SKIP (finish) for a proven absent provider, FAIL for a broken one. Sets
# FRPC_DOMAIN, EP_LABEL, rpath, inst_id, rstate and POLL_S. Requires OUT_DIR
# to exist afterwards.
fdk_check_prerequisites() {
    if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sleep basename mkdir mktemp date cat find tr readlink kill; then
        test_result_finish SKIP "FastRPC daemon kill recovery requires image-provided shell tools"
    fi
    if [ "$(id -u 2>/dev/null)" != "0" ]; then
        test_result_finish SKIP "root is required to kill $UNIT and read its file descriptors"
    fi
    if ! command -v systemctl >/dev/null 2>&1 || [ ! -d /run/systemd/system ]; then
        test_result_finish SKIP "systemd is not PID 1 on this image (no systemctl or /run/systemd/system), the daemon respawn policy cannot be tested"
    fi
    if [ ! -x "$BIN_DIR/fastrpc_test" ]; then
        test_result_finish SKIP "fastrpc_test is unavailable, expected $BIN_DIR/fastrpc_test"
    fi
    FRPC_DOMAIN=$(name_to_domain "$DOMAIN_NAME")
    if [ -z "$FRPC_DOMAIN" ]; then
        test_result_finish FAIL "Cannot map --domain-name $DOMAIN_NAME to a FastRPC domain ID, check that the image's tr and awk work"
    fi
    EP_LABEL=$(domain_to_endpoint_label "$FRPC_DOMAIN")

    fp_load=$(fdk_unit_prop LoadState)
    if [ "$fp_load" != "loaded" ]; then
        test_result_finish SKIP "$UNIT is not installed on this image (LoadState=${fp_load:-unknown})"
    fi

    fp_entry=$(fastrpc_remoteproc_domain_state "$FRPC_DOMAIN") || fp_entry=""
    if [ -z "$fp_entry" ]; then
        fastrpc_dt_has_domain_remoteproc "$FRPC_DOMAIN"
        case $? in
            1)
                test_result_finish SKIP "No $DOMAIN_NAME remoteproc found, and none is enabled in DT"
                ;;
            0)
                test_result_finish FAIL "$DOMAIN_NAME is enabled in DT but no remoteproc is registered"
                ;;
            *)
                test_result_finish FAIL "No $DOMAIN_NAME remoteproc found, and the runtime DT could not be scanned to tell whether one is enabled"
                ;;
        esac
    fi
    rstate=${fp_entry%%|*}
    rpath=$(printf '%s\n' "$fp_entry" | awk -F'|' '{print $2}')
    inst_id=$(basename "$rpath")
    log_info "$DOMAIN_NAME: $inst_id state=$rstate"
    if [ "$rstate" != "running" ]; then
        test_result_finish SKIP "$DOMAIN_NAME remoteproc $inst_id is $rstate, not runnable"
    fi

    fastrpc_setup_runtime_layout
    fastrpc_validate_runtime_artifacts
    if [ -n "${FASTRPC_ARTIFACT_ERROR:-}" ]; then
        test_result_finish SKIP "FastRPC test payload incomplete: $FASTRPC_ARTIFACT_ERROR"
    fi

    POLL_S=1
    if sleep 0.1 >/dev/null 2>&1; then
        POLL_S=0.1
    fi
}

# fdk_baseline
# Seed the clock, then check the DSP, the unit, the daemon, its endpoint fd,
# the restart policy and one transaction before any kill. Sets FDK_RESTART_POLICY, FDK_NRESTARTS0, main_pid.
fdk_baseline() {
    POLL_I="${POLL_I:-1}"
    # Seed the wall clock and let NTP settle once before the first timed
    # cycle; the cycle times themselves stay on the monotonic clock.
    ensure_reasonable_clock || log_warn "The wall clock could not be seeded, timestamps may be off (durations are monotonic)"
    wait_for_time_sync || log_info "No synchronized time source within the wait, continuing (durations are monotonic)"
    if ! wait_remoteproc_boot_ready "$rpath" "$BOOT_TO" "$POLL_I" "$OUT_DIR/boot" "$rstate"; then
        test_result_finish FAIL "$inst_id: not ready, or crashed earlier in this boot, see $OUT_DIR/boot"
    fi
    FDK_RESTART_POLICY=$(fdk_unit_prop Restart)
    FDK_NRESTARTS0=$(fdk_unit_prop NRestarts)
    log_info "[UNIT] $UNIT Restart=$FDK_RESTART_POLICY RestartUSec=$(fdk_unit_prop RestartUSec) StartLimitBurst=$(fdk_unit_prop StartLimitBurst) NRestarts=$FDK_NRESTARTS0"
    systemctl show -p Restart,RestartUSec,NRestarts,StartLimitBurst,StartLimitIntervalUSec,ExecStart "$UNIT" >"$OUT_DIR/unit.show" 2>&1
    if ! fdk_unit_running; then
        test_result_finish FAIL "Baseline: $UNIT is $(fdk_unit_prop ActiveState)/$(fdk_unit_prop SubState), expected active/running"
    fi
    main_pid=$(fdk_unit_prop MainPID)
    case "$main_pid" in
        ''|0|*[!0-9]*)
            test_result_finish FAIL "Baseline: $UNIT has no MainPID ($main_pid)"
            ;;
    esac
    bl_comm=$(cat "/proc/$main_pid/comm" 2>/dev/null)
    case "$bl_comm" in
        *rpcd*)
            ;;
        *)
            test_result_finish FAIL "Baseline: MainPID $main_pid of $UNIT is '$bl_comm', not a FastRPC daemon (*rpcd*)"
            ;;
    esac
    if ! fdk_holds_endpoint "$main_pid"; then
        fdk_dump_fds "$main_pid"
        test_result_finish FAIL "Baseline: daemon $bl_comm (pid $main_pid) holds no /dev/fastrpc-$EP_LABEL fd, its PD attach is missing"
    fi
    if [ "$RESPAWN_POLICY" = auto ]; then
        case "$FDK_RESTART_POLICY" in
            always|on-failure|on-abnormal|on-abort)
                ;;
            *)
                test_result_finish FAIL "$UNIT has Restart=$FDK_RESTART_POLICY, so systemd will not respawn the daemon after SIGKILL (use --respawn-policy manual to only check the reattach)"
                ;;
        esac
    fi
    if ! fdk_transaction "$TIMEOUT" "$OUT_DIR/baseline.log"; then
        log_file_with_label_escaped FASTRPC "$OUT_DIR/baseline.log" 200
        test_result_finish FAIL "Baseline FastRPC transaction on $DOMAIN_NAME failed, exit status $FASTRPC_TRANSACTION_RC, see $OUT_DIR/baseline.log"
    fi
    test_result_record PASS "Baseline: $UNIT active/running, pid $main_pid ($bl_comm) holds /dev/fastrpc-$EP_LABEL, transaction passed"
}

# fdk_kill_cycle CYCLE_DIR
# One SIGKILL of the daemon: old PID gone, new MainPID active/running, endpoint
# reopened, transaction within RECOVERY_TO of the kill. Sets FDK_OLD_PID,
# FDK_NEW_PID, FDK_GONE_MS, FDK_RESPAWN_MS, FDK_RECOVERY_MS, FDK_ATTEMPTS and,
# on failure, FDK_FAIL with the reason. Returns: 0 on success, 1 otherwise.
fdk_kill_cycle() {
    kc_dir="$1"
    mkdir -p "$kc_dir"
    FDK_FAIL=""
    FDK_NEW_PID=""
    FDK_ATTEMPTS=0
    fdk_reset_start_limit
    FDK_OLD_PID=$(fdk_unit_prop MainPID)
    FDK_NRESTARTS_BEFORE=$(fdk_unit_prop NRestarts)
    scan_dmesg_errors "$kc_dir/before" "remoteproc|qcom.*pas|qcom_q6v5|fastrpc" "not a crash|non-fatal" || true

    kc_t0=$(get_monotonic_ms)
    kill -KILL "$FDK_OLD_PID" 2>"$kc_dir/kill.err"
    kc_rc=$?
    log_info "kill -KILL $FDK_OLD_PID rc=$kc_rc"
    if [ "$kc_rc" -ne 0 ]; then
        FDK_FAIL="cannot kill pid $FDK_OLD_PID: $(cat "$kc_dir/kill.err")"
        return 1
    fi

    while fdk_pid_alive "$FDK_OLD_PID"; do
        [ "$(fdk_elapsed_ms "$kc_t0")" -gt $((KILL_TO * 1000)) ] && break
        sleep "$POLL_S"
    done
    FDK_GONE_MS=$(fdk_elapsed_ms "$kc_t0")
    if fdk_pid_alive "$FDK_OLD_PID"; then
        FDK_FAIL="pid $FDK_OLD_PID still alive ${FDK_GONE_MS}ms after SIGKILL (limit ${KILL_TO}s)"
        return 1
    fi

    if [ "$RESPAWN_POLICY" = manual ]; then
        systemctl start "$UNIT" >"$kc_dir/start.log" 2>&1
    fi
    while :; do
        if fdk_unit_running; then
            kc_pid=$(fdk_unit_prop MainPID)
            case "$kc_pid" in
                ''|0|*[!0-9]*|"$FDK_OLD_PID")
                    ;;
                *)
                    FDK_NEW_PID=$kc_pid
                    break
                    ;;
            esac
        fi
        [ "$(fdk_elapsed_ms "$kc_t0")" -gt $((RESPAWN_TO * 1000)) ] && break
        sleep "$POLL_S"
    done
    FDK_RESPAWN_MS=$(fdk_elapsed_ms "$kc_t0")
    if [ -z "$FDK_NEW_PID" ]; then
        systemctl status --no-pager "$UNIT" 2>&1 | head -20
        FDK_FAIL="no new $UNIT MainPID active/running within ${RESPAWN_TO}s of the kill (state $(fdk_unit_prop ActiveState)/$(fdk_unit_prop SubState), Restart=$FDK_RESTART_POLICY, Result=$(fdk_unit_prop Result), NRestarts=$(fdk_unit_prop NRestarts))"
        return 1
    fi

    while ! fdk_holds_endpoint "$FDK_NEW_PID"; do
        [ "$(fdk_elapsed_ms "$kc_t0")" -gt $((RESPAWN_TO * 1000)) ] && break
        sleep "$POLL_S"
    done
    if ! fdk_holds_endpoint "$FDK_NEW_PID"; then
        fdk_dump_fds "$FDK_NEW_PID"
        FDK_FAIL="new daemon pid $FDK_NEW_PID did not reopen /dev/fastrpc-$EP_LABEL within ${RESPAWN_TO}s of the kill"
        return 1
    fi

    kc_ok=0
    : >"$kc_dir/attempts.log"
    while :; do
        kc_left=$((RECOVERY_TO - $(fdk_elapsed_ms "$kc_t0") / 1000))
        [ "$kc_left" -le 0 ] && break
        kc_tmo=$TIMEOUT
        [ "$kc_left" -lt "$kc_tmo" ] && kc_tmo=$kc_left
        FDK_ATTEMPTS=$((FDK_ATTEMPTS + 1))
        if fdk_transaction "$kc_tmo" "$kc_dir/transaction$FDK_ATTEMPTS.log"; then
            kc_ok=1
            printf 'attempt=%s result=pass\n' "$FDK_ATTEMPTS" >>"$kc_dir/attempts.log"
            break
        fi
        printf 'attempt=%s result=fail exit=%s\n' "$FDK_ATTEMPTS" "$FASTRPC_TRANSACTION_RC" >>"$kc_dir/attempts.log"
        sleep "$POLL_I"
    done
    FDK_RECOVERY_MS=$(fdk_elapsed_ms "$kc_t0")
    if [ "$kc_ok" -ne 1 ] || [ "$FDK_RECOVERY_MS" -gt $((RECOVERY_TO * 1000)) ]; then
        log_file_with_label FASTRPC-ATTEMPTS "$kc_dir/attempts.log"
        if [ -r "$kc_dir/transaction$FDK_ATTEMPTS.log" ]; then
            log_file_with_label_escaped FASTRPC "$kc_dir/transaction$FDK_ATTEMPTS.log" 200
        fi
        FDK_FAIL="no signed-PD FastRPC transaction succeeded within ${RECOVERY_TO}s of the kill ($FDK_ATTEMPTS attempts, ${FDK_RECOVERY_MS}ms, last exit ${FASTRPC_TRANSACTION_RC:-?}), see $kc_dir"
        return 1
    fi
    return 0
}

# fdk_health_check CYCLE_DIR
# After a kill cycle: the DSP is running without a new crash and the kernel-log
# delta since fdk_kill_cycle has no fault. Sets FDK_FAIL. Returns: 0 or 1.
fdk_health_check() {
    hc_dir="$1"
    if ! wait_remoteproc_boot_ready "$rpath" "$RESPAWN_TO" "$POLL_I" "$hc_dir/rproc-health" running; then
        FDK_FAIL="$inst_id crashed or is not running after the daemon kill, see $hc_dir/rproc-health"
        (
            cd "$OUT_DIR" || exit 1
            dump_rproc_logs "$rpath" "daemon-kill-$(basename "$hc_dir")"
        )
        return 1
    fi
    scan_dmesg_errors "$hc_dir/after" "remoteproc|qcom.*pas|qcom_q6v5|fastrpc" "not a crash|non-fatal" || true
    kernel_fault_scan "$hc_dir/before/dmesg_snapshot.log" "$hc_dir/after/dmesg_snapshot.log" "$hc_dir/kernel_faults.log"
    case $? in
        0)
            log_file_with_label_escaped KERNEL-FAULT "$hc_dir/kernel_faults.log"
            FDK_FAIL="kernel faults after the daemon kill, see $hc_dir/kernel_faults.log"
            return 1
            ;;
        1)
            ;;
        *)
            FDK_FAIL="kernel fault scan unavailable, provide readable timestamped kernel logs, see $hc_dir"
            return 1
            ;;
    esac
    return 0
}

# fdk_stats FILE COLUMN
# Print "n min median max avg" of a numeric TSV column (header skipped).
fdk_stats() {
    tail -n +2 "$1" | awk -F'\t' -v c="$2" '{ print $c }' | sort -n | awk '
        { v[NR] = $1; s += $1 }
        END {
            if (NR == 0) { print "0 0 0 0 0"; exit }
            m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
            printf "%d %d %.0f %d %.0f\n", NR, v[1], m, v[NR], s / NR
        }'
}

# fdk_stats_load FILE COLUMN
# Set FDK_N, FDK_MIN, FDK_MEDIAN, FDK_MAX and FDK_AVG from fdk_stats.
fdk_stats_load() {
    fl_line=$(fdk_stats "$1" "$2")
    IFS=' ' read -r FDK_N FDK_MIN FDK_MEDIAN FDK_MAX FDK_AVG <<EOF
$fl_line
EOF
}
