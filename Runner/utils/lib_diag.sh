#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Shared helpers for DIAG userspace functional validation.

# Expected globals provided by the caller:
# DIAG_RESULT_TABLE
# DIAG_RUN_DIR
# DIAG_MDLOG_HELP_FILE
# DIAG_DURATION_SECS
# DIAG_NRT_DURATION_SECS
# DIAG_STARTUP_TIMEOUT_SECS
# DIAG_STOP_TIMEOUT_SECS
# DIAG_FILE_SIZE
# DIAG_FILE_COUNT
# DIAG_MASK_FILE
# DIAG_MASK_LIST
# DIAG_PERIPHERAL_MASK
# DIAG_PROCESSOR_MASK
# DIAG_USERPD_MASK
# DIAG_QDSS_MASK
# DIAG_TX_MODE
# DIAG_BUFFER_PERIPHERAL_MASK
# DIAG_ETR_BUFFER_SIZE
# DIAG_QMDL2_V2

DIAG_OWNED_PIDS=""
DIAG_MDLOG_PATH=""
DIAG_EXPLICIT_MASK=0
DIAG_SESSION_VALIDATED=0
DIAG_SESSION_CONFLICT=0
DIAG_LAST_PID=""
DIAG_LAST_LOG=""
DIAG_LAST_OUTPUT_ROOT=""
DIAG_LAST_OUTPUT_DIR=""
DIAG_ROUTER_PID=""
DIAG_ROUTER_LOG=""
DIAG_ROUTER_OWNED=0

diag_has_validated_session() {
    [ "${DIAG_SESSION_VALIDATED:-0}" -eq 1 ]
}

diag_has_session_conflict() {
    [ "${DIAG_SESSION_CONFLICT:-0}" -eq 1 ]
}

# Convert arbitrary command output to one safe summary-table field.
diag_sanitize_text() {
    printf '%s' "${1:-}" \
        | tr '\n\r\t|' ' ' \
        | sed 's/[[:space:]][[:space:]]*/ /g; s/^ //; s/ $//'
}

diag_record_result() {
    diag_rr_check="$(diag_sanitize_text "${1:-unknown}")"
    diag_rr_result="${2:-SKIP}"
    diag_rr_details="$(diag_sanitize_text "${3:-}")"

    case "$diag_rr_result" in
        PASS|FAIL|SKIP) ;;
        *) diag_rr_result="FAIL" ;;
    esac

    printf '%s|%s|%s\n' \
        "$diag_rr_check" \
        "$diag_rr_result" \
        "$diag_rr_details" >>"$DIAG_RESULT_TABLE"

    case "$diag_rr_result" in
        PASS)
            log_pass "$diag_rr_check: $diag_rr_details"
            ;;
        FAIL)
            log_fail "$diag_rr_check: $diag_rr_details"
            ;;
        SKIP)
            log_skip "$diag_rr_check: $diag_rr_details"
            ;;
    esac
}

diag_result_count() {
    diag_rc_wanted="${1:-}"

    awk -F '|' -v wanted="$diag_rc_wanted" '
        $2 == wanted {
            count++
        }
        END {
            print count + 0
        }
    ' "$DIAG_RESULT_TABLE" 2>/dev/null
}

diag_print_summary() {
    diag_ps_passed="$(diag_result_count PASS)"
    diag_ps_failed="$(diag_result_count FAIL)"
    diag_ps_skipped="$(diag_result_count SKIP)"

    log_info "DIAG Validation Summary"
    printf '%s\n' "--------------------------------------------------------------------------------"
    printf '%-34s %-7s %s\n' "Check" "Result" "Details"
    printf '%s\n' "--------------------------------------------------------------------------------"

    while IFS='|' read -r diag_ps_check diag_ps_result diag_ps_details; do
        [ -n "$diag_ps_check" ] || continue

        printf '%-34s %-7s %s\n' \
            "$diag_ps_check" \
            "$diag_ps_result" \
            "$diag_ps_details"
    done <"$DIAG_RESULT_TABLE"

    printf '%s\n' "--------------------------------------------------------------------------------"
    printf 'Passed: %s Failed: %s Skipped: %s\n' \
        "$diag_ps_passed" \
        "$diag_ps_failed" \
        "$diag_ps_skipped"
}

diag_compute_overall_result() {
    diag_cor_core_status="${1:-SKIP}"
    diag_cor_failed="$(diag_result_count FAIL)"

    if [ "$diag_cor_failed" -gt 0 ]; then
        printf '%s\n' "FAIL"
    elif [ "$diag_cor_core_status" = "PASS" ]; then
        printf '%s\n' "PASS"
    else
        printf '%s\n' "SKIP"
    fi
}

diag_is_positive_integer() {
    case "${1:-}" in
        ''|*[!0-9]*)
            return 1
            ;;
        0)
            return 1
            ;;
        *)
            return 0
            ;;
    esac
}

diag_is_boolean() {
    case "${1:-}" in
        0|1)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

diag_shell_quote_arg() {
    diag_sqa_arg="${1:-}"

    case "$diag_sqa_arg" in
        "")
            printf "''"
            ;;
        *[!A-Za-z0-9_./:=,+%@#-]*)
            printf "'%s'" "$(printf '%s' "$diag_sqa_arg" | sed "s/'/'\\\\''/g")"
            ;;
        *)
            printf '%s' "$diag_sqa_arg"
            ;;
    esac
}

diag_log_command() {
    diag_lc_message=""

    for diag_lc_arg in "$@"; do
        diag_lc_quoted="$(diag_shell_quote_arg "$diag_lc_arg")"

        if [ -n "$diag_lc_message" ]; then
            diag_lc_message="$diag_lc_message $diag_lc_quoted"
        else
            diag_lc_message="$diag_lc_quoted"
        fi
    done

    log_info "RUN: $diag_lc_message"
}

# Execute a command with a portable watchdog. Returns 124 on timeout.
diag_run_with_timeout() {
    diag_rwt_timeout="${1:-5}"
    shift

    if ! diag_is_positive_integer "$diag_rwt_timeout"; then
        diag_rwt_timeout=5
    fi

    diag_rwt_tag="$(date +%s 2>/dev/null || echo 0)"
    diag_rwt_marker="${TMPDIR:-/tmp}/diag_timeout.$$.$diag_rwt_tag"
    rm -f "$diag_rwt_marker" 2>/dev/null || true

    "$@" &
    diag_rwt_pid=$!

    (
        sleep "$diag_rwt_timeout" 2>/dev/null || true

        if kill -0 "$diag_rwt_pid" 2>/dev/null; then
            echo 1 >"$diag_rwt_marker" 2>/dev/null || true
            kill -TERM "$diag_rwt_pid" 2>/dev/null || true
            sleep 1 2>/dev/null || true

            if kill -0 "$diag_rwt_pid" 2>/dev/null; then
                kill -KILL "$diag_rwt_pid" 2>/dev/null || true
            fi
        fi
    ) &
    diag_rwt_watchdog=$!

    wait "$diag_rwt_pid"
    diag_rwt_rc=$?

    kill "$diag_rwt_watchdog" 2>/dev/null || true
    wait "$diag_rwt_watchdog" 2>/dev/null || true

    if [ -f "$diag_rwt_marker" ]; then
        rm -f "$diag_rwt_marker" 2>/dev/null || true
        return 124
    fi

    rm -f "$diag_rwt_marker" 2>/dev/null || true
    return "$diag_rwt_rc"
}

diag_capture_help() {
    diag_ch_tool="${1:-}"
    diag_ch_file="${2:-}"

    [ -n "$diag_ch_tool" ] || return 1
    [ -n "$diag_ch_file" ] || return 1

    : >"$diag_ch_file"

    diag_run_with_timeout 5 "$diag_ch_tool" --help \
        >"$diag_ch_file" 2>&1 || true

    if [ ! -s "$diag_ch_file" ]; then
        diag_run_with_timeout 5 "$diag_ch_tool" -h \
            >"$diag_ch_file" 2>&1 || true
    fi

    [ -s "$diag_ch_file" ]
}

diag_help_supports_option() {
    diag_hso_file="${1:-}"
    diag_hso_option="${2:-}"

    [ -s "$diag_hso_file" ] || return 1
    [ -n "$diag_hso_option" ] || return 1

    grep -Eq -- \
        "(^|[[:space:],])${diag_hso_option}([[:space:],]|$)" \
        "$diag_hso_file"
}

diag_find_pids_by_name() {
    diag_fpn_name="${1:-}"
 
    [ -n "$diag_fpn_name" ] || return 0
 
    for diag_fpn_proc in /proc/[0-9]*; do
        [ -d "$diag_fpn_proc" ] || continue
 
        diag_fpn_pid="${diag_fpn_proc#/proc/}"
        diag_fpn_comm="$(cat "$diag_fpn_proc/comm" 2>/dev/null || true)"
 
        if [ "$diag_fpn_comm" = "$diag_fpn_name" ]; then
            printf '%s\n' "$diag_fpn_pid"
            continue
        fi
 
        diag_fpn_first="$(
            tr '\000' '\n' <"$diag_fpn_proc/cmdline" 2>/dev/null \
                | head -n 1
        )"
 
        [ -n "$diag_fpn_first" ] || continue
 
        # Do not use basename here. Process arguments may begin with '-',
        # which some basename implementations interpret as an option.
        diag_fpn_base="${diag_fpn_first##*/}"
 
        if [ "$diag_fpn_base" = "$diag_fpn_name" ]; then
            printf '%s\n' "$diag_fpn_pid"
        fi
    done
}

diag_pid_alive() {
    diag_pa_pid="${1:-}"

    [ -n "$diag_pa_pid" ] || return 1
    [ -r "/proc/$diag_pa_pid/status" ] || return 1

    diag_pa_state="$(
        awk '/^State:/ { print $2; exit }' \
            "/proc/$diag_pa_pid/status" 2>/dev/null || true
    )"

    [ "$diag_pa_state" = "Z" ] && return 1

    kill -0 "$diag_pa_pid" 2>/dev/null
}

diag_process_description() {
    diag_pd_pid="${1:-}"

    diag_pd_uid="$(
        awk '/^Uid:/ { print $2; exit }' \
            "/proc/$diag_pd_pid/status" 2>/dev/null || true
    )"

    diag_pd_cmd="$(
        tr '\000' ' ' \
            <"/proc/$diag_pd_pid/cmdline" 2>/dev/null || true
    )"

    printf 'pid=%s uid=%s cmd=%s\n' \
        "${diag_pd_pid:-unknown}" \
        "${diag_pd_uid:-unknown}" \
        "${diag_pd_cmd:-unknown}"
}

diag_get_process_option() {
    diag_gpo_pid="${1:-}"
    diag_gpo_option="${2:-}"
    diag_gpo_expect_value=0

    tr '\000' '\n' <"/proc/$diag_gpo_pid/cmdline" 2>/dev/null \
        | while IFS= read -r diag_gpo_arg; do
            if [ "$diag_gpo_expect_value" -eq 1 ]; then
                printf '%s\n' "$diag_gpo_arg"
                break
            fi

            if [ "$diag_gpo_arg" = "$diag_gpo_option" ]; then
                diag_gpo_expect_value=1
            fi
        done
}

diag_register_owned_pid() {
    diag_rop_pid="${1:-}"

    [ -n "$diag_rop_pid" ] || return 0

    case " $DIAG_OWNED_PIDS " in
        *" $diag_rop_pid "*)
            ;;
        *)
            DIAG_OWNED_PIDS="$DIAG_OWNED_PIDS $diag_rop_pid"
            ;;
    esac
}

diag_unregister_owned_pid() {
    diag_uop_target="${1:-}"
    diag_uop_remaining=""

    [ -n "$diag_uop_target" ] || return 0

    for diag_uop_pid in $DIAG_OWNED_PIDS; do
        [ "$diag_uop_pid" = "$diag_uop_target" ] && continue
        diag_uop_remaining="$diag_uop_remaining $diag_uop_pid"
    done

    DIAG_OWNED_PIDS="$diag_uop_remaining"
}

# diag_wait_for_pid_exit <pid> [timeout-s]
# Wait up to [timeout-s] seconds (default 5) on the monotonic clock for
# <pid> to exit, polling every 100 ms (1 s when sleep takes whole seconds
# only), and reap it. Returns 0 when it exited, 1 at the timeout.
diag_wait_for_pid_exit() {
    diag_wpe_pid="${1:-}"
    diag_wpe_timeout="${2:-5}"
    monotonic_ms_now
    diag_wpe_t0=$MONOTONIC_MS

    while diag_pid_alive "$diag_wpe_pid"; do
        monotonic_ms_now
        if [ $((MONOTONIC_MS - diag_wpe_t0)) -ge $((diag_wpe_timeout * 1000)) ]; then
            return 1
        fi

        sleep 0.1 2>/dev/null || sleep 1
    done

    wait "$diag_wpe_pid" >/dev/null 2>&1 || true
    return 0
}

# diag_stop_pid <pid> [timeout-s]
# Stop <pid> with SIGINT, then SIGTERM, then SIGKILL, waiting up to
# [timeout-s] seconds (default 10) after each. Returns 0 after SIGINT, 2
# after SIGTERM, 3 after SIGKILL and 1 when the pid survived. A pid that
# had already exited returns 0 without a signal. Sets DIAG_STOP_MS, the
# milliseconds from the SIGINT to the exit, only when SIGINT stopped it.
# shellcheck disable=SC2034 # DIAG_STOP_MS is read by callers.
diag_stop_pid() {
    diag_sp_pid="${1:-}"
    diag_sp_timeout="${2:-10}"
 
    if ! diag_is_positive_integer "$diag_sp_timeout"; then
        diag_sp_timeout=10
    fi
 
    if ! diag_pid_alive "$diag_sp_pid"; then
        wait "$diag_sp_pid" >/dev/null 2>&1 || true
        diag_unregister_owned_pid "$diag_sp_pid"
        return 0
    fi
 
    # Prefer SIGINT because diag_mdlog normally performs its orderly
    # deinitialization through the interactive Ctrl+C shutdown path.
    # DIAG_STOP_MS is the time from the SIGINT to the exit.
    monotonic_ms_now
    diag_sp_t0=$MONOTONIC_MS
    kill -INT "$diag_sp_pid" 2>/dev/null || true
 
    if diag_wait_for_pid_exit "$diag_sp_pid" "$diag_sp_timeout"; then
        monotonic_ms_now
        DIAG_STOP_MS=$((MONOTONIC_MS - diag_sp_t0))
        diag_unregister_owned_pid "$diag_sp_pid"
        return 0
    fi
 
    log_warn "PID $diag_sp_pid did not stop after INT; trying TERM"
    kill -TERM "$diag_sp_pid" 2>/dev/null || true
 
    if diag_wait_for_pid_exit "$diag_sp_pid" "$diag_sp_timeout"; then
        diag_unregister_owned_pid "$diag_sp_pid"
        return 2
    fi
 
    log_warn "PID $diag_sp_pid did not stop after TERM; using KILL"
    kill -KILL "$diag_sp_pid" 2>/dev/null || true
 
    if diag_wait_for_pid_exit "$diag_sp_pid" 2; then
        diag_unregister_owned_pid "$diag_sp_pid"
        return 3
    fi
 
    return 1
}

diag_stop_router_pid() {
    diag_srp_pid="${1:-}"
    diag_srp_timeout="${2:-5}"

    if ! diag_is_positive_integer "$diag_srp_timeout"; then
        diag_srp_timeout=5
    fi

    if ! diag_pid_alive "$diag_srp_pid"; then
        wait "$diag_srp_pid" >/dev/null 2>&1 || true
        diag_unregister_owned_pid "$diag_srp_pid"
        return 0
    fi

    kill -TERM "$diag_srp_pid" 2>/dev/null || true

    if diag_wait_for_pid_exit "$diag_srp_pid" "$diag_srp_timeout"; then
        diag_unregister_owned_pid "$diag_srp_pid"
        return 0
    fi

    log_warn "diag-router PID $diag_srp_pid did not stop after TERM; using KILL"
    kill -KILL "$diag_srp_pid" 2>/dev/null || true

    if diag_wait_for_pid_exit "$diag_srp_pid" 2; then
        diag_unregister_owned_pid "$diag_srp_pid"
        return 2
    fi

    return 1
}

diag_cleanup_owned_processes() {
    for diag_cop_pid in $DIAG_OWNED_PIDS; do
        diag_pid_alive "$diag_cop_pid" || continue
 
        if [ -n "${DIAG_ROUTER_PID:-}" ] && \
           [ "$diag_cop_pid" = "$DIAG_ROUTER_PID" ]; then
 
            log_info "Stopping owned diag-router PID $diag_cop_pid during cleanup"
 
            diag_stop_router_pid \
                "$diag_cop_pid" \
                "${DIAG_STOP_TIMEOUT_SECS:-5}" || true
        else
            log_info "Stopping owned DIAG process PID $diag_cop_pid during cleanup"
 
            diag_stop_pid \
                "$diag_cop_pid" \
                "${DIAG_STOP_TIMEOUT_SECS:-10}" || true
        fi
    done
}

diag_wait_for_log_pattern() {
    diag_wlp_file="${1:-}"
    diag_wlp_pattern="${2:-}"
    diag_wlp_timeout="${3:-10}"
    diag_wlp_elapsed=0

    while [ "$diag_wlp_elapsed" -lt "$diag_wlp_timeout" ]; do
        if [ -f "$diag_wlp_file" ] && \
           grep -Eq "$diag_wlp_pattern" "$diag_wlp_file" 2>/dev/null; then
            return 0
        fi

        sleep 1
        diag_wlp_elapsed=$((diag_wlp_elapsed + 1))
    done

    return 1
}

diag_wait_pid_duration() {
    diag_wpd_pid="${1:-}"
    diag_wpd_duration="${2:-1}"
    diag_wpd_elapsed=0

    while [ "$diag_wpd_elapsed" -lt "$diag_wpd_duration" ]; do
        diag_pid_alive "$diag_wpd_pid" || return 1
        sleep 1
        diag_wpd_elapsed=$((diag_wpd_elapsed + 1))
    done

    diag_pid_alive "$diag_wpd_pid"
}

diag_log_tail() {
    diag_lt_prefix="${1:-diag}"
    diag_lt_file="${2:-}"
    diag_lt_lines="${3:-60}"

    [ -f "$diag_lt_file" ] || return 0

    log_info "[DEBUG] Tail of $diag_lt_file:"

    tail -n "$diag_lt_lines" "$diag_lt_file" 2>/dev/null \
        | while IFS= read -r diag_lt_line; do
            [ -n "$diag_lt_line" ] && \
                log_info "[$diag_lt_prefix] $diag_lt_line"
        done
}

diag_nonempty_file_count() {
    diag_nfc_root="${1:-}"

    if [ ! -d "$diag_nfc_root" ]; then
        printf '%s\n' 0
        return 0
    fi

    find "$diag_nfc_root" -type f -size +0c 2>/dev/null \
        | wc -l \
        | awk '{ print $1 + 0 }'
}

# diag_output_bytes <dir>
# Print the total size in bytes of the regular files below <dir>, 0 when the
# directory is absent or empty. The diag_qsr4_guid_list*.xml files that
# diag_mdlog and libdiag write at start-up and when a peripheral registers
# are metadata, not logged packets, so every *.xml file is left out.
diag_output_bytes() {
    [ -d "${1:-}" ] || { printf '%s\n' 0; return 0; }
    find "$1" -type f ! -name '*.xml' -exec wc -c {} + 2>/dev/null |
        awk '$2 != "total" { s += $1 } END { printf "%d\n", s }'
}

# diag_wait_output_growth <dir> <bytes-before> <timeout-s> <pid>
# Wait up to <timeout-s> seconds on the monotonic clock for the logger <pid>
# to write more than <bytes-before> bytes below <dir>, polling every 100 ms
# (1 s when sleep takes whole seconds only). Sets DIAG_OUTPUT_BYTES to the
# last size, DIAG_GROWTH_WAIT_MS to the milliseconds waited and
# DIAG_GROWTH_WAIT_S to the whole seconds waited. Returns 0 when the output
# grew, 1 when it did not and 2 when <pid> exited first.
# shellcheck disable=SC2034 # DIAG_OUTPUT_BYTES and DIAG_GROWTH_WAIT_* are read by callers.
diag_wait_output_growth() {
    monotonic_ms_now
    dwog_t0=$MONOTONIC_MS
    DIAG_GROWTH_WAIT_MS=0
    DIAG_GROWTH_WAIT_S=0
    while :; do
        DIAG_OUTPUT_BYTES=$(diag_output_bytes "$1")
        monotonic_ms_now
        DIAG_GROWTH_WAIT_MS=$((MONOTONIC_MS - dwog_t0))
        DIAG_GROWTH_WAIT_S=$((DIAG_GROWTH_WAIT_MS / 1000))
        if [ "$DIAG_OUTPUT_BYTES" -gt "$2" ]; then
            diag_pid_alive "$4" || return 2
            return 0
        fi
        diag_pid_alive "$4" || return 2
        [ "$DIAG_GROWTH_WAIT_MS" -lt $(($3 * 1000)) ] || return 1
        sleep 0.1 2>/dev/null || sleep 1
    done
}

# diag_wait_output_quiet <dir> <quiet-s> <timeout-s> <pid>
# Wait on the monotonic clock until the output of the logger <pid> below
# <dir> has not grown for <quiet-s> seconds, polling every 500 ms. Growth
# after <timeout-s> ends the wait, so it lasts at most <timeout-s> plus
# <quiet-s> seconds. diag-router queues log packets that arrive faster
# than diag_mdlog writes them, and libdiag writes in 140 KB blocks, so a
# burst is still being written after its sender exits; a quiet period
# longer than one block's write time means the queue has drained. Sets
# DIAG_OUTPUT_BYTES to the last size and DIAG_QUIET_LAST_MS to the
# milliseconds from the call to the last growth (0 without growth).
# Returns 0 when quiet, 1 when it still grew after <timeout-s> and 2 when
# <pid> exited first.
# shellcheck disable=SC2034 # DIAG_OUTPUT_BYTES and DIAG_QUIET_LAST_MS are read by callers.
diag_wait_output_quiet() {
    monotonic_ms_now
    dwoq_t0=$MONOTONIC_MS
    dwoq_last=$dwoq_t0
    DIAG_QUIET_LAST_MS=0
    DIAG_OUTPUT_BYTES=$(diag_output_bytes "$1")
    dwoq_prev=$DIAG_OUTPUT_BYTES
    while :; do
        diag_pid_alive "$4" || return 2
        sleep 0.5 2>/dev/null || sleep 1
        DIAG_OUTPUT_BYTES=$(diag_output_bytes "$1")
        monotonic_ms_now
        if [ "$DIAG_OUTPUT_BYTES" -ne "$dwoq_prev" ]; then
            dwoq_prev=$DIAG_OUTPUT_BYTES
            dwoq_last=$MONOTONIC_MS
            DIAG_QUIET_LAST_MS=$((MONOTONIC_MS - dwoq_t0))
            [ $((MONOTONIC_MS - dwoq_t0)) -lt $(($3 * 1000)) ] || return 1
        fi
        [ $((MONOTONIC_MS - dwoq_last)) -lt $(($2 * 1000)) ] || return 0
    done
}

diag_first_child_directory() {
    diag_fcd_root="${1:-}"

    [ -d "$diag_fcd_root" ] || return 1

    for diag_fcd_entry in "$diag_fcd_root"/*; do
        [ -d "$diag_fcd_entry" ] || continue
        printf '%s\n' "$diag_fcd_entry"
        return 0
    done

    return 1
}

diag_extract_output_dir_from_log() {
    diag_eod_file="${1:-}"

    [ -f "$diag_eod_file" ] || return 1

    sed -n \
        's/.*Output dirs \([^[:space:]]*\)[[:space:]].*/\1/p' \
        "$diag_eod_file" \
        | tail -n 1
}

diag_inventory_tools() {
    diag_it_help_dir="$DIAG_RUN_DIR/tool_help"
    mkdir -p "$diag_it_help_dir" || return 1

    DIAG_MDLOG_PATH="$(command -v diag_mdlog 2>/dev/null || true)"

    if [ -z "$DIAG_MDLOG_PATH" ]; then
        diag_record_result \
            "diag_mdlog binary" \
            "SKIP" \
            "diag_mdlog is not installed"
    else
        DIAG_MDLOG_HELP_FILE="$diag_it_help_dir/diag_mdlog_help.txt"

        if diag_capture_help "$DIAG_MDLOG_PATH" "$DIAG_MDLOG_HELP_FILE"; then
            diag_record_result \
                "diag_mdlog binary" \
                "PASS" \
                "path=$DIAG_MDLOG_PATH help=$DIAG_MDLOG_HELP_FILE"
        else
            diag_record_result \
                "diag_mdlog binary" \
                "PASS" \
                "path=$DIAG_MDLOG_PATH; help output unavailable"
        fi
    fi

    for diag_it_tool in \
        diag-router \
        diag_klog \
        diag_socket_log \
        diag_uart_log \
        diag_callback_sample \
        diag_dci_sample; do

        diag_it_path="$(command -v "$diag_it_tool" 2>/dev/null || true)"
        diag_it_help_file="$diag_it_help_dir/${diag_it_tool}_help.txt"

        if [ -z "$diag_it_path" ]; then
            diag_record_result \
                "$diag_it_tool capability" \
                "SKIP" \
                "binary not installed"
            continue
        fi

        if [ "${DIAG_PROBE_OPTIONAL_HELP:-0}" = "1" ]; then
            if diag_capture_help "$diag_it_path" "$diag_it_help_file"; then
                diag_record_result \
                    "$diag_it_tool capability" \
                    "PASS" \
                    "path=$diag_it_path help=$diag_it_help_file"
            else
                diag_record_result \
                    "$diag_it_tool capability" \
                    "PASS" \
                    "path=$diag_it_path; help output unavailable"
            fi
        else
            diag_record_result \
                "$diag_it_tool capability" \
                "PASS" \
                "path=$diag_it_path; optional help probe disabled"
        fi
    done

    [ -n "$DIAG_MDLOG_PATH" ]
}

diag_validate_router_socket() {
    diag_vrs_router_path="$(command -v diag-router 2>/dev/null || true)"
    diag_vrs_router_log="$DIAG_RUN_DIR/diag_router.log"
    diag_vrs_router_pid="$(diag_find_active_router_pid || true)"
    diag_vrs_router_ready=0
 
    if [ -n "$diag_vrs_router_pid" ]; then
        DIAG_ROUTER_PID="$diag_vrs_router_pid"
        DIAG_ROUTER_LOG=""
        DIAG_ROUTER_OWNED=0
        diag_vrs_router_ready=1
 
        diag_vrs_description="$(
            diag_process_description "$diag_vrs_router_pid"
        )"
 
        diag_record_result \
            "diag-router process" \
            "PASS" \
            "existing router: $diag_vrs_description"
    else
        if [ -z "$diag_vrs_router_path" ]; then
            diag_record_result \
                "diag-router process" \
                "FAIL" \
                "diag-router binary is not installed"
 
            diag_record_result \
                "DIAG transport readiness" \
                "FAIL" \
                "router is unavailable"
 
            return 1
        fi
 
        log_info "No existing diag-router process found"
 
        if diag_start_router_process \
            "initial DIAG validation" \
            "$diag_vrs_router_log"; then
 
            diag_vrs_router_ready=1
 
            diag_vrs_description="$(
                diag_process_description "$DIAG_ROUTER_PID"
            )"
 
            diag_record_result \
                "diag-router process" \
                "PASS" \
                "started owned router: $diag_vrs_description log=$DIAG_ROUTER_LOG"
        else
            diag_record_result \
                "diag-router process" \
                "FAIL" \
                "diag-router exited during startup; log=$diag_vrs_router_log"
 
            diag_log_tail \
                "diag-router" \
                "$diag_vrs_router_log" \
                80
 
            diag_record_result \
                "DIAG transport readiness" \
                "FAIL" \
                "router startup failed"
 
            return 1
        fi
    fi
 
    diag_vrs_socket=""
    diag_vrs_socket_waited=0
 
    while [ "$diag_vrs_socket_waited" -lt 5 ]; do
        if [ -r /proc/net/unix ]; then
            diag_vrs_socket="$(
                grep -i 'diag' /proc/net/unix 2>/dev/null \
                    | head -n 1
            )"
        fi
 
        [ -n "$diag_vrs_socket" ] && break
 
        if ! diag_pid_alive "$DIAG_ROUTER_PID"; then
            diag_vrs_router_ready=0
            break
        fi
 
        sleep 1
        diag_vrs_socket_waited=$((diag_vrs_socket_waited + 1))
    done
 
    if [ "$diag_vrs_router_ready" -ne 1 ]; then
        diag_record_result \
            "DIAG transport readiness" \
            "FAIL" \
            "diag-router terminated while transport readiness was being checked"
 
        diag_log_tail \
            "diag-router" \
            "$DIAG_ROUTER_LOG" \
            80
 
        return 1
    fi
 
    if [ -n "$diag_vrs_socket" ]; then
        diag_record_result \
            "DIAG transport readiness" \
            "PASS" \
            "named DIAG Unix socket found: $diag_vrs_socket"
    elif [ "$DIAG_ROUTER_OWNED" -eq 1 ]; then
        diag_record_result \
            "DIAG transport readiness" \
            "PASS" \
            "owned diag-router is active; this implementation does not expose a named socket in /proc/net/unix"
    else
        diag_record_result \
            "DIAG transport readiness" \
            "PASS" \
            "existing diag-router is active; this implementation does not expose a named socket in /proc/net/unix"
    fi
 
    return 0
}

diag_validate_requested_configuration() {
    DIAG_EXPLICIT_MASK=0
    diag_vrc_error=0
 
    if ! diag_is_positive_integer "$DIAG_DURATION_SECS"; then
        diag_record_result \
            "DIAG configuration" \
            "FAIL" \
            "DIAG_DURATION_SECS must be a positive integer"
        diag_vrc_error=1
    fi
 
    if ! diag_is_positive_integer "$DIAG_NRT_DURATION_SECS"; then
        diag_record_result \
            "DIAG configuration" \
            "FAIL" \
            "DIAG_NRT_DURATION_SECS must be a positive integer"
        diag_vrc_error=1
    fi
 
    if ! diag_is_positive_integer "$DIAG_STARTUP_TIMEOUT_SECS"; then
        diag_record_result \
            "DIAG configuration" \
            "FAIL" \
            "DIAG_STARTUP_TIMEOUT_SECS must be a positive integer"
        diag_vrc_error=1
    fi
 
    if ! diag_is_positive_integer "$DIAG_STOP_TIMEOUT_SECS"; then
        diag_record_result \
            "DIAG configuration" \
            "FAIL" \
            "DIAG_STOP_TIMEOUT_SECS must be a positive integer"
        diag_vrc_error=1
    fi
 
    if ! diag_is_positive_integer "$DIAG_FILE_SIZE"; then
        diag_record_result \
            "DIAG configuration" \
            "FAIL" \
            "DIAG_FILE_SIZE must be a positive integer"
        diag_vrc_error=1
    fi
 
    if ! diag_is_positive_integer "$DIAG_FILE_COUNT"; then
        diag_record_result \
            "DIAG configuration" \
            "FAIL" \
            "DIAG_FILE_COUNT must be a positive integer"
        diag_vrc_error=1
    fi
 
    if ! diag_is_boolean "$DIAG_TEST_NONREALTIME"; then
        diag_record_result \
            "DIAG configuration" \
            "FAIL" \
            "DIAG_TEST_NONREALTIME must be 0 or 1"
        diag_vrc_error=1
    fi
 
    if ! diag_is_boolean "$DIAG_KEEP_ARTIFACTS"; then
        diag_record_result \
            "DIAG configuration" \
            "FAIL" \
            "DIAG_KEEP_ARTIFACTS must be 0 or 1"
        diag_vrc_error=1
    fi
 
    if ! diag_is_boolean "$DIAG_PROBE_OPTIONAL_HELP"; then
        diag_record_result \
            "DIAG configuration" \
            "FAIL" \
            "DIAG_PROBE_OPTIONAL_HELP must be 0 or 1"
        diag_vrc_error=1
    fi
 
    if ! diag_is_boolean "$DIAG_QMDL2_V2"; then
        diag_record_result \
            "DIAG configuration" \
            "FAIL" \
            "DIAG_QMDL2_V2 must be 0 or 1"
        diag_vrc_error=1
    fi
 
    if [ -n "$DIAG_MASK_FILE" ] && [ -n "$DIAG_MASK_LIST" ]; then
        diag_record_result \
            "Mask configuration" \
            "FAIL" \
            "set only one of DIAG_MASK_FILE or DIAG_MASK_LIST"
        diag_vrc_error=1
    elif [ -n "$DIAG_MASK_FILE" ]; then
        DIAG_EXPLICIT_MASK=1
 
        if [ ! -r "$DIAG_MASK_FILE" ]; then
            diag_record_result \
                "Mask configuration" \
                "FAIL" \
                "mask file is not readable: $DIAG_MASK_FILE"
            diag_vrc_error=1
        elif ! diag_help_supports_option \
            "$DIAG_MDLOG_HELP_FILE" \
            "-f"; then
 
            diag_record_result \
                "Mask configuration" \
                "FAIL" \
                "diag_mdlog does not advertise -f support"
            diag_vrc_error=1
        else
            diag_record_result \
                "Mask configuration" \
                "PASS" \
                "using explicit mask file $DIAG_MASK_FILE"
        fi
    elif [ -n "$DIAG_MASK_LIST" ]; then
        DIAG_EXPLICIT_MASK=1
 
        if [ ! -r "$DIAG_MASK_LIST" ]; then
            diag_record_result \
                "Mask configuration" \
                "FAIL" \
                "mask list is not readable: $DIAG_MASK_LIST"
            diag_vrc_error=1
        elif ! diag_help_supports_option \
            "$DIAG_MDLOG_HELP_FILE" \
            "-l"; then
 
            diag_record_result \
                "Mask configuration" \
                "FAIL" \
                "diag_mdlog does not advertise -l support"
            diag_vrc_error=1
        else
            diag_record_result \
                "Mask configuration" \
                "PASS" \
                "using explicit mask list $DIAG_MASK_LIST"
        fi
    else
        diag_record_result \
            "Mask configuration" \
            "PASS" \
            "default or previously configured device masks selected"
    fi
 
    diag_vrc_requested=""
 
    for diag_vrc_pair in \
        "-p|$DIAG_PERIPHERAL_MASK" \
        "-j|$DIAG_PROCESSOR_MASK" \
        "-g|$DIAG_USERPD_MASK" \
        "-q|$DIAG_QDSS_MASK" \
        "-t|$DIAG_TX_MODE" \
        "-x|$DIAG_BUFFER_PERIPHERAL_MASK" \
        "-y|$DIAG_ETR_BUFFER_SIZE"; do
 
        diag_vrc_option="${diag_vrc_pair%%|*}"
        diag_vrc_value="${diag_vrc_pair#*|}"
 
        [ -n "$diag_vrc_value" ] || continue
 
        if ! diag_help_supports_option \
            "$DIAG_MDLOG_HELP_FILE" \
            "$diag_vrc_option"; then
 
            diag_record_result \
                "Requested mdlog options" \
                "FAIL" \
                "$diag_vrc_option was requested but is not advertised by diag_mdlog"
            diag_vrc_error=1
        else
            diag_vrc_requested="$diag_vrc_requested $diag_vrc_option=$diag_vrc_value"
        fi
    done
 
    if [ "$DIAG_QMDL2_V2" = "1" ]; then
        if ! diag_help_supports_option \
            "$DIAG_MDLOG_HELP_FILE" \
            "-u"; then
 
            diag_record_result \
                "Requested mdlog options" \
                "FAIL" \
                "-u was requested but is not advertised by diag_mdlog"
            diag_vrc_error=1
        else
            diag_vrc_requested="$diag_vrc_requested -u"
        fi
    fi
 
    if [ -n "$diag_vrc_requested" ]; then
        diag_record_result \
            "Requested mdlog options" \
            "PASS" \
            "$diag_vrc_requested"
    elif [ "$diag_vrc_error" -eq 0 ]; then
        diag_record_result \
            "Requested mdlog options" \
            "PASS" \
            "default diag_mdlog option set selected"
    fi
 
    [ "$diag_vrc_error" -eq 0 ]
}

diag_start_router_process() {
    diag_srp_context="${1:-DIAG}"
    diag_srp_log="${2:-$DIAG_RUN_DIR/diag_router.log}"
    diag_srp_path="$(command -v diag-router 2>/dev/null || true)"

    DIAG_ROUTER_PID=""
    DIAG_ROUTER_LOG="$diag_srp_log"
    DIAG_ROUTER_OWNED=0

    [ -n "$diag_srp_path" ] || return 1

    : >"$diag_srp_log" || return 1

    log_info "Starting owned diag-router for $diag_srp_context"
    diag_log_command "$diag_srp_path"

    "$diag_srp_path" >"$diag_srp_log" 2>&1 &
    diag_srp_pid=$!

    diag_register_owned_pid "$diag_srp_pid"

    diag_srp_waited=0

    while [ "$diag_srp_waited" -lt 5 ]; do
        if diag_pid_alive "$diag_srp_pid"; then
            DIAG_ROUTER_PID="$diag_srp_pid"
            DIAG_ROUTER_LOG="$diag_srp_log"
            DIAG_ROUTER_OWNED=1
            return 0
        fi

        sleep 1
        diag_srp_waited=$((diag_srp_waited + 1))
    done

    wait "$diag_srp_pid" >/dev/null 2>&1 || true
    diag_unregister_owned_pid "$diag_srp_pid"

    return 1
}

diag_find_active_router_pid() {
    diag_farp_pids="$(diag_find_pids_by_name diag-router)"

    for diag_farp_pid in $diag_farp_pids; do
        if diag_pid_alive "$diag_farp_pid"; then
            printf '%s\n' "$diag_farp_pid"
            return 0
        fi
    done

    return 1
}

# diag_router_acquire <log-file>
# Make sure a diag-router serves the DIAG clients: reuse a live one, else
# start an owned one with diag_start_router_process logging to <log-file>.
# Sets DIAG_ROUTER_PID and DIAG_ROUTER_OWNED (1 when started here, the caller
# stops it with diag_stop_router_pid). Returns 0 when a router is live, 1
# when the started router exited and 2 when diag-router is not installed.
diag_router_acquire() {
    DIAG_ROUTER_OWNED=0
    DIAG_ROUTER_PID=$(diag_find_active_router_pid || true)
    [ -n "$DIAG_ROUTER_PID" ] && return 0
    command -v diag-router >/dev/null 2>&1 || return 2
    diag_start_router_process "diag_router_acquire" "$1" || return 1
    return 0
}

diag_ensure_router_for_session() {
    diag_erfs_label="${1:-DIAG}"
    diag_erfs_active_pid="$(diag_find_active_router_pid || true)"

    if [ -n "$diag_erfs_active_pid" ]; then
        DIAG_ROUTER_PID="$diag_erfs_active_pid"
        return 0
    fi

    if [ -n "${DIAG_ROUTER_PID:-}" ]; then
        diag_record_result \
            "$diag_erfs_label router continuity" \
            "FAIL" \
            "diag-router PID $DIAG_ROUTER_PID terminated unexpectedly after the previous DIAG session"
    else
        diag_record_result \
            "$diag_erfs_label router continuity" \
            "FAIL" \
            "no active diag-router process was found"
    fi

    diag_erfs_log="$DIAG_RUN_DIR/diag_router_recovery.log"

    if diag_start_router_process \
        "$diag_erfs_label recovery" \
        "$diag_erfs_log"; then

        diag_record_result \
            "$diag_erfs_label router recovery" \
            "PASS" \
            "restarted owned diag-router pid=$DIAG_ROUTER_PID log=$diag_erfs_log"

        sleep 2
        return 0
    fi

    diag_record_result \
        "$diag_erfs_label router recovery" \
        "FAIL" \
        "unable to restart diag-router; log=$diag_erfs_log"

    diag_log_tail \
        "diag-router-recovery" \
        "$diag_erfs_log" \
        80

    return 1
}

# diag_start_mdlog_session <normal|nonrealtime> <output-root> <log-file> [extra-arg...]
# Start an owned diag_mdlog writing below <output-root>, its console output
# to <log-file>, with -s DIAG_FILE_SIZE, -n DIAG_FILE_COUNT and the optional
# mask and mode globals. [extra-arg...] come last on the command line, so a
# repeated option overrides the generated or global one (diag_mdlog keeps
# the last value). Sets DIAG_LAST_PID.
diag_start_mdlog_session() {
    diag_sms_mode="${1:-normal}"
    diag_sms_output_root="${2:-}"
    diag_sms_log_file="${3:-}"
    if [ "$#" -ge 3 ]; then
        shift 3
    else
        shift "$#"
    fi

    DIAG_LAST_PID=""
    DIAG_LAST_LOG="$diag_sms_log_file"
    DIAG_LAST_OUTPUT_ROOT="$diag_sms_output_root"
    DIAG_LAST_OUTPUT_DIR=""

    mkdir -p "$diag_sms_output_root" || return 1
    chmod 0777 "$diag_sms_output_root" 2>/dev/null || return 1
    # diag_mdlog drops privileges before it opens the output directory, so the
    # parent must be searchable by others: a mktemp -d run directory is mode
    # 0700 and diag_mdlog then fails with errno 13. Add search permission only;
    # a parent this user does not own (for example /tmp) is left as it is.
    diag_sms_parent=$(dirname "$diag_sms_output_root")
    chmod a+x "$diag_sms_parent" 2>/dev/null ||
        log_warn "Could not add search permission to $diag_sms_parent; diag_mdlog may fail to open $diag_sms_output_root (errno 13)"
    : >"$diag_sms_log_file" || return 1

    # The caller's extra arguments stay first while the generated command is
    # appended, then move to the end of the command line.
    diag_sms_extra=$#
    set -- "$@" "$DIAG_MDLOG_PATH" \
        -o "$diag_sms_output_root" \
        -s "$DIAG_FILE_SIZE" \
        -n "$DIAG_FILE_COUNT"

    if [ -n "$DIAG_MASK_FILE" ]; then
        set -- "$@" -f "$DIAG_MASK_FILE"
    elif [ -n "$DIAG_MASK_LIST" ]; then
        set -- "$@" -l "$DIAG_MASK_LIST"
    fi

    if [ -n "$DIAG_PERIPHERAL_MASK" ]; then
        set -- "$@" -p "$DIAG_PERIPHERAL_MASK"
    fi

    if [ -n "$DIAG_PROCESSOR_MASK" ]; then
        set -- "$@" -j "$DIAG_PROCESSOR_MASK"
    fi

    if [ -n "$DIAG_USERPD_MASK" ]; then
        set -- "$@" -g "$DIAG_USERPD_MASK"
    fi

    if [ -n "$DIAG_QDSS_MASK" ]; then
        set -- "$@" -q "$DIAG_QDSS_MASK"
    fi

    if [ -n "$DIAG_TX_MODE" ]; then
        set -- "$@" -t "$DIAG_TX_MODE"
    fi

    if [ -n "$DIAG_BUFFER_PERIPHERAL_MASK" ]; then
        set -- "$@" -x "$DIAG_BUFFER_PERIPHERAL_MASK"
    fi

    if [ -n "$DIAG_ETR_BUFFER_SIZE" ]; then
        set -- "$@" -y "$DIAG_ETR_BUFFER_SIZE"
    fi

    if [ "$DIAG_QMDL2_V2" = "1" ]; then
        set -- "$@" -u
    fi

    if [ "$diag_sms_mode" = "nonrealtime" ]; then
        set -- "$@" -b
    fi

    while [ "$diag_sms_extra" -gt 0 ]; do
        diag_sms_arg=$1
        shift
        set -- "$@" "$diag_sms_arg"
        diag_sms_extra=$((diag_sms_extra - 1))
    done

    log_info "Starting owned diag_mdlog session: mode=$diag_sms_mode output=$diag_sms_output_root size=$DIAG_FILE_SIZE count=$DIAG_FILE_COUNT (extra arguments, shown in the command below, override these)"
    diag_log_command "$@"

    "$@" >"$diag_sms_log_file" 2>&1 &
    DIAG_LAST_PID=$!

    diag_register_owned_pid "$DIAG_LAST_PID"

    return 0
}

diag_validate_started_session() {
    diag_vss_label="${1:-Normal}"
    diag_vss_duration="${2:-5}"
    diag_vss_require_data="${3:-1}"
    diag_vss_pid="$DIAG_LAST_PID"
    diag_vss_log="$DIAG_LAST_LOG"
    diag_vss_output_root="$DIAG_LAST_OUTPUT_ROOT"
    diag_vss_prefix="$(printf '%s' "$diag_vss_label" | tr ' ' '-')"
 
    sleep 1
 
    if ! diag_pid_alive "$diag_vss_pid"; then
        if grep -qiE \
            'Session for peripheral mask .* is active with PID' \
            "$diag_vss_log" 2>/dev/null; then
 
            diag_vss_conflict="$(
                grep -iE \
                    'Session for peripheral mask .* is active with PID' \
                    "$diag_vss_log" 2>/dev/null \
                    | tail -n 1
            )"
 
            diag_record_result \
                "$diag_vss_label logging startup" \
                "SKIP" \
                "session conflict: $diag_vss_conflict"
 
            DIAG_SESSION_CONFLICT=1
 
            diag_log_tail \
                "$diag_vss_prefix" \
                "$diag_vss_log" \
                60
 
            return 2
        fi
 
        diag_record_result \
            "$diag_vss_label logging startup" \
            "FAIL" \
            "diag_mdlog exited during startup; log=$diag_vss_log"
 
        diag_log_tail \
            "$diag_vss_prefix" \
            "$diag_vss_log" \
            80
 
        return 1
    fi
 
    if grep -qiE \
        'Diag_LSM_Init.*(fail|error)|failed to connect to socket|unable to connect to socket|segmentation fault|fatal error' \
        "$diag_vss_log" 2>/dev/null; then
 
        diag_record_result \
            "$diag_vss_label logging startup" \
            "FAIL" \
            "fatal DIAG startup error detected; log=$diag_vss_log"
 
        diag_log_tail \
            "$diag_vss_prefix" \
            "$diag_vss_log" \
            80
 
        diag_stop_pid \
            "$diag_vss_pid" \
            "$DIAG_STOP_TIMEOUT_SECS" || true
 
        return 1
    fi
 
    if ! diag_wait_pid_duration \
        "$diag_vss_pid" \
        "$diag_vss_duration"; then
 
        diag_record_result \
            "$diag_vss_label logging startup" \
            "FAIL" \
            "PID $diag_vss_pid exited before ${diag_vss_duration}s"
 
        diag_log_tail \
            "$diag_vss_prefix" \
            "$diag_vss_log" \
            80
 
        diag_stop_pid \
            "$diag_vss_pid" \
            "$DIAG_STOP_TIMEOUT_SECS" || true
 
        return 1
    fi
 
    DIAG_SESSION_VALIDATED=1
 
    # Stop the process before evaluating its complete log. diag_mdlog may
    # buffer stdout while running and flush initialization messages at exit.
    diag_stop_pid \
        "$diag_vss_pid" \
        "$DIAG_STOP_TIMEOUT_SECS"
 
    diag_vss_stop_rc=$?
 
    case "$diag_vss_stop_rc" in
        0)
            diag_record_result \
                "$diag_vss_label clean shutdown" \
                "PASS" \
                "owned PID $diag_vss_pid stopped through the orderly INT path"
            ;;
        2)
            diag_record_result \
                "$diag_vss_label clean shutdown" \
                "PASS" \
                "owned PID $diag_vss_pid stopped after TERM fallback"
            ;;
        3)
            diag_record_result \
                "$diag_vss_label clean shutdown" \
                "FAIL" \
                "owned PID $diag_vss_pid required KILL"
            ;;
        *)
            diag_record_result \
                "$diag_vss_label clean shutdown" \
                "FAIL" \
                "unable to stop owned PID $diag_vss_pid"
            ;;
    esac
 
    # Allow redirected output to be fully flushed.
    sleep 1
 
    if grep -qiE \
        'Diag_LSM_Init.*(fail|error)|failed to connect to socket|unable to connect to socket|segmentation fault|fatal error' \
        "$diag_vss_log" 2>/dev/null; then
 
        diag_record_result \
            "$diag_vss_label logging startup" \
            "FAIL" \
            "fatal DIAG error detected in the final process log"
 
        diag_log_tail \
            "$diag_vss_prefix" \
            "$diag_vss_log" \
            80
 
        return 1
    fi
 
    DIAG_LAST_OUTPUT_DIR="$(
        diag_extract_output_dir_from_log "$diag_vss_log" || true
    )"
 
    if [ -n "$DIAG_LAST_OUTPUT_DIR" ] && \
       [ -d "$DIAG_LAST_OUTPUT_DIR" ]; then
 
        diag_record_result \
            "$diag_vss_label output directory" \
            "PASS" \
            "$DIAG_LAST_OUTPUT_DIR"
    else
        DIAG_LAST_OUTPUT_DIR="$(
            diag_first_child_directory "$diag_vss_output_root" || true
        )"
 
        if [ -n "$DIAG_LAST_OUTPUT_DIR" ] && \
           [ -d "$DIAG_LAST_OUTPUT_DIR" ]; then
 
            diag_record_result \
                "$diag_vss_label output directory" \
                "PASS" \
                "$DIAG_LAST_OUTPUT_DIR"
        elif find "$diag_vss_output_root" -type f 2>/dev/null \
            | grep -q .; then
 
            diag_record_result \
                "$diag_vss_label output directory" \
                "PASS" \
                "diag_mdlog wrote directly under $diag_vss_output_root"
        elif [ -d "$diag_vss_output_root" ]; then
            diag_record_result \
                "$diag_vss_label output directory" \
                "SKIP" \
                "output root exists, but no DIAG output was detected"
        else
            diag_record_result \
                "$diag_vss_label output directory" \
                "FAIL" \
                "output directory was not created"
        fi
    fi
 
    diag_vss_nonempty="$(
        diag_nonempty_file_count "$diag_vss_output_root"
    )"
 
    if [ "$diag_vss_nonempty" -gt 0 ]; then
        diag_record_result \
            "$diag_vss_label log data" \
            "PASS" \
            "$diag_vss_nonempty non-empty file(s) created"
    elif [ "$DIAG_EXPLICIT_MASK" -eq 1 ] && \
         [ "$diag_vss_require_data" -eq 1 ]; then
 
        diag_record_result \
            "$diag_vss_label log data" \
            "FAIL" \
            "explicit mask was supplied but no non-empty log file was created"
    else
        diag_record_result \
            "$diag_vss_label log data" \
            "SKIP" \
            "no non-empty DIAG log file was observed"
    fi
 
    # LSM initialization evidence.
    if grep -qiE \
        'Diag_LSM_Init succeeded|Diag_LSM_Init: done' \
        "$diag_vss_log" 2>/dev/null; then
 
        diag_record_result \
            "$diag_vss_label LSM initialization" \
            "PASS" \
            "DIAG LSM initialization confirmed in process log"
    elif [ "$diag_vss_nonempty" -gt 0 ]; then
        diag_record_result \
            "$diag_vss_label LSM initialization" \
            "PASS" \
            "validated indirectly by a stable session and non-empty DIAG output"
    else
        diag_record_result \
            "$diag_vss_label LSM initialization" \
            "SKIP" \
            "LSM initialization could not be confirmed"
    fi
 
    # Socket or DIAG transport connection evidence.
    if grep -qiE \
        'successfully connected to socket' \
        "$diag_vss_log" 2>/dev/null; then
 
        diag_record_result \
            "$diag_vss_label socket connection" \
            "PASS" \
            "diag_mdlog connected to the DIAG socket"
    elif [ -r /proc/net/unix ] && \
         grep -qi 'diag' /proc/net/unix 2>/dev/null; then
 
        diag_record_result \
            "$diag_vss_label socket connection" \
            "PASS" \
            "named DIAG Unix socket is visible"
    elif [ "$diag_vss_nonempty" -gt 0 ]; then
        diag_record_result \
            "$diag_vss_label socket connection" \
            "PASS" \
            "DIAG transport validated indirectly by non-empty logging output"
    else
        diag_record_result \
            "$diag_vss_label socket connection" \
            "SKIP" \
            "DIAG transport connection could not be confirmed"
    fi
 
    # Logging-switch evidence.
    if grep -qiE \
        'logging switched' \
        "$diag_vss_log" 2>/dev/null; then
 
        diag_record_result \
            "$diag_vss_label logging switch" \
            "PASS" \
            "peripheral logging switch confirmed in process log"
    elif [ "$diag_vss_nonempty" -gt 0 ]; then
        diag_record_result \
            "$diag_vss_label logging switch" \
            "PASS" \
            "validated indirectly because DIAG data was captured"
    else
        diag_record_result \
            "$diag_vss_label logging switch" \
            "SKIP" \
            "logging-switch operation could not be confirmed"
    fi
 
    diag_record_result \
        "$diag_vss_label logging startup" \
        "PASS" \
        "PID $diag_vss_pid remained active for ${diag_vss_duration}s"
 
    # Mask validation.
    if [ "$DIAG_EXPLICIT_MASK" -eq 1 ] && \
       grep -qiE \
           "can't open mask file|Error reading mask file|No mask files have been successfully read" \
           "$diag_vss_log" 2>/dev/null; then
 
        diag_record_result \
            "$diag_vss_label mask application" \
            "FAIL" \
            "explicit mask could not be read; see $diag_vss_log"
    elif [ "$DIAG_EXPLICIT_MASK" -eq 1 ]; then
        diag_record_result \
            "$diag_vss_label mask application" \
            "PASS" \
            "explicit mask was accepted without a mask-read error"
    elif [ "$diag_vss_nonempty" -gt 0 ]; then
        diag_record_result \
            "$diag_vss_label mask application" \
            "PASS" \
            "default or previously configured masks produced non-empty DIAG data"
    else
        diag_record_result \
            "$diag_vss_label mask application" \
            "SKIP" \
            "no explicit mask supplied and no DIAG data was observed"
    fi
 
    return 0
}

diag_validate_existing_mdlog_session() {
    diag_vems_pids="$(diag_find_pids_by_name diag_mdlog)"

    [ -n "$diag_vems_pids" ] || return 1

    diag_vems_details=""
    diag_vems_first_pid=""

    for diag_vems_pid in $diag_vems_pids; do
        diag_pid_alive "$diag_vems_pid" || continue

        if [ -z "$diag_vems_first_pid" ]; then
            diag_vems_first_pid="$diag_vems_pid"
        fi

        diag_vems_desc="$(diag_process_description "$diag_vems_pid")"

        if [ -n "$diag_vems_details" ]; then
            diag_vems_details="$diag_vems_details; $diag_vems_desc"
        else
            diag_vems_details="$diag_vems_desc"
        fi
    done

    [ -n "$diag_vems_first_pid" ] || return 1

    diag_record_result \
        "Existing mdlog session" \
        "PASS" \
        "$diag_vems_details"

    diag_record_result \
        "Owned normal session" \
        "SKIP" \
        "not started because an existing diag_mdlog session is active"

    diag_record_result \
        "Non-real-time session" \
        "SKIP" \
        "not started because an existing diag_mdlog session is active"

    diag_vems_output="$(
        diag_get_process_option "$diag_vems_first_pid" -o \
            | head -n 1
    )"

    if [ -n "$diag_vems_output" ] && \
       [ -d "$diag_vems_output" ]; then

        diag_vems_count="$(
            diag_nonempty_file_count "$diag_vems_output"
        )"

        if [ "$diag_vems_count" -gt 0 ]; then
            diag_record_result \
                "Existing session output" \
                "PASS" \
                "$diag_vems_count non-empty file(s) under $diag_vems_output"
        else
            diag_record_result \
                "Existing session output" \
                "SKIP" \
                "output path exists but no non-empty file was observed: $diag_vems_output"
        fi
    else
        diag_record_result \
            "Existing session output" \
            "SKIP" \
            "existing process output path could not be determined"
    fi

    DIAG_SESSION_VALIDATED=1
    return 0
}

diag_validate_normal_session() {
    diag_vns_output="$DIAG_RUN_DIR/normal_output"
    diag_vns_log="$DIAG_RUN_DIR/normal_diag_mdlog.log"

    if ! diag_start_mdlog_session \
        normal \
        "$diag_vns_output" \
        "$diag_vns_log"; then

        diag_record_result \
            "Normal logging startup" \
            "FAIL" \
            "unable to prepare or start diag_mdlog"
        return 1
    fi

    diag_validate_started_session \
        "Normal" \
        "$DIAG_DURATION_SECS" \
        1
}

diag_validate_nonrealtime_session() {
    if [ "${DIAG_TEST_NONREALTIME:-1}" != "1" ]; then
        diag_record_result \
            "Non-real-time session" \
            "SKIP" \
            "disabled by DIAG_TEST_NONREALTIME"

        return 0
    fi

    if ! diag_help_supports_option \
        "$DIAG_MDLOG_HELP_FILE" \
        "-b"; then

        diag_record_result \
            "Non-real-time session" \
            "SKIP" \
            "diag_mdlog does not advertise -b support"

        return 0
    fi

    diag_vnrs_existing="$(diag_find_pids_by_name diag_mdlog)"

    if [ -n "$diag_vnrs_existing" ]; then
        diag_record_result \
            "Non-real-time session" \
            "SKIP" \
            "another diag_mdlog session is active: $diag_vnrs_existing"

        return 0
    fi

    if ! diag_ensure_router_for_session "Non-real-time"; then
        diag_record_result \
            "Non-real-time logging startup" \
            "FAIL" \
            "diag-router is unavailable and recovery failed"

        return 1
    fi

    diag_vnrs_output="$DIAG_RUN_DIR/nonrealtime_output"
    diag_vnrs_log="$DIAG_RUN_DIR/nonrealtime_diag_mdlog.log"

    if ! diag_start_mdlog_session \
        nonrealtime \
        "$diag_vnrs_output" \
        "$diag_vnrs_log"; then

        diag_record_result \
            "Non-real-time logging startup" \
            "FAIL" \
            "unable to prepare or start diag_mdlog -b"

        return 1
    fi

    diag_validate_started_session \
        "Non-real-time" \
        "$DIAG_NRT_DURATION_SECS" \
        0
}

# diag_write_mask_file <path> <all|nolog|empty|unframed>
# Write a diag_mdlog -f mask file. libdiag reads a mask file as DIAG request
# packets, each HDLC encoded (0x7D escapes, CRC-16/X.25 little endian) and
# ended by a 0x7E flag, and sends them before logging starts.
#   all:      DIAG_CMD_EXTENDED_MESSAGE_CONFIGURATION (0x7D) set-all-masks
#             (operation 5) with the real-time mask 0x1F (every message
#             level for every SSID), DIAG_CMD_EVENT_REPORT_CONTROL (0x60)
#             on, then DIAG_CMD_LOGGING_CONFIGURATION (0x73) set-log-mask
#             (operation 3) for equipment 1 with 352 items and only item
#             0x15F set: LOG_DIAG_STRESS_TEST_C (0x115F), the 524-byte
#             log record (12-byte header and 512 bytes) test_diag -s 2
#             sends. These are the request layouts the DIAG router handles
#             (linux-msm/diag router/common_cmds.c). libdiag writes its output in 140 KB
#             blocks, so the log packets are what fills a block within
#             seconds; F3 messages and events alone take minutes.
#   nolog:    only the set-log-mask request, with no item set, so the
#             router stops forwarding equipment 1 log packets. The router
#             keeps masks across sessions, so this is the negative control.
#   empty:    a zero-length file, no request to read.
#   unframed: text with no 0x7E flag, so no complete request.
# The file is made world-readable, because diag_mdlog drops root before it
# reads the mask. Returns 1 when the file cannot be written and 3 for an
# unknown kind.
diag_write_mask_file() {
    case "${2:-}" in
        all)
            {
                printf '\175\135\005\000\037\000\000\000\254\326\176\140\001\233\173\176'
                printf '\163\000\000\000\003\000\000\000\001\000\000\000\140\001\000\000'
                dwmf_i=0
                while [ "$dwmf_i" -lt 43 ]; do
                    printf '\000'
                    dwmf_i=$((dwmf_i + 1))
                done
                printf '\200\010\135\176'
            } >"$1" 2>/dev/null || return 1
            ;;
        nolog)
            {
                printf '\163\000\000\000\003\000\000\000\001\000\000\000\140\001\000\000'
                dwmf_i=0
                while [ "$dwmf_i" -lt 44 ]; do
                    printf '\000'
                    dwmf_i=$((dwmf_i + 1))
                done
                printf '\000\331\176'
            } >"$1" 2>/dev/null || return 1
            ;;
        empty)
            : >"$1" 2>/dev/null || return 1
            ;;
        unframed)
            printf '%s\n' "testkit diag mask text without a frame flag" \
                >"$1" 2>/dev/null || return 1
            ;;
        *)
            return 3
            ;;
    esac
    chmod 0644 "$1" 2>/dev/null || true
    return 0
}

# diag_traffic_generate <iterations> <log-file> [timeout-s] [type-mask] [nice]
# Run the image's test_diag self-generation once: test_diag -s <type-mask>
# (default 7: 0x1 events, 0x2 log packets, 0x4 F3 messages) -i
# <iterations>, each iteration one request of 256 packets per type and
# about 1 s per request (test_diag sleeps 1 s after each request),
# appending its output to <log-file>, at niceness [nice] when given and
# nice is installed (root may pass a negative value, so a CPU load does not
# starve the traffic). The packets reach a diag_mdlog session only for the
# masks it enabled. Bounded by [timeout-s] (default 60) through
# wait_pids_bounded.
# test_diag runs each request as a stress test that holds a test handle
# until its packets are sent; a request that finds no free handle is
# refused ("Unable to get test handle, i: <n>. Try after sometime"), sends
# nothing, and test_diag still exits 0. Back-to-back log requests (-s 2)
# are refused every second time this way, so the exit status says nothing
# about the traffic. The requests and refusals in this run's output are
# counted (diag_traffic_count_requests), and a run in which every log
# request was refused is repeated after a 3 s pause, up to
# DIAG_TRAFFIC_RETRIES (default 2) more times.
# Sets DIAG_TRAFFIC_RC (of the last run), DIAG_TRAFFIC_LOG_REQUESTS,
# DIAG_TRAFFIC_LOG_REFUSED and DIAG_TRAFFIC_REFUSED (over all runs),
# DIAG_TRAFFIC_LOG_SENT (accepted log requests x 256: the 0x115F packets
# sent) and DIAG_TRAFFIC_ATTEMPTS, and DIAG_TRAFFIC_PID while test_diag
# runs, so a cleanup trap that interrupts the wait can kill it. Each run
# appends a "diag_traffic attempt=..." line with its counts to <log-file>,
# and the console line is left out when DIAG_TRAFFIC_QUIET is 1.
# Returns 0 when test_diag exited 0, 1 when it failed or was stopped at the
# deadline (rc 124) and 2 when test_diag is not installed.
# shellcheck disable=SC2034 # DIAG_TRAFFIC_* are read by callers.
diag_traffic_generate() {
    DIAG_TRAFFIC_RC=-
    DIAG_TRAFFIC_PID=""
    DIAG_TRAFFIC_LOG_REQUESTS=0
    DIAG_TRAFFIC_LOG_REFUSED=0
    DIAG_TRAFFIC_REFUSED=0
    DIAG_TRAFFIC_LOG_SENT=0
    DIAG_TRAFFIC_ATTEMPTS=0
    dtg_tool=$(command -v test_diag 2>/dev/null) || return 2
    dtg_mask=${4:-7}
    dtg_retries=${DIAG_TRAFFIC_RETRIES:-2}
    while :; do
        DIAG_TRAFFIC_ATTEMPTS=$((DIAG_TRAFFIC_ATTEMPTS + 1))
        dtg_from=$(wc -c <"$2" 2>/dev/null | tr -d ' ')
        if [ -n "${5:-}" ] && command -v nice >/dev/null 2>&1; then
            nice -n "$5" "$dtg_tool" -s "$dtg_mask" -i "$1" >>"$2" 2>&1 &
        else
            "$dtg_tool" -s "$dtg_mask" -i "$1" >>"$2" 2>&1 &
        fi
        dtg_pid=$!
        DIAG_TRAFFIC_PID=$dtg_pid
        wait_pids_bounded "${3:-60}" "$2.status" "$dtg_pid" || true
        DIAG_TRAFFIC_PID=""
        DIAG_TRAFFIC_RC=$(awk 'NR == 1 { print $2 }' "$2.status" 2>/dev/null)
        rm -f "$2.status"
        diag_traffic_count_requests "$2" "${dtg_from:-0}" "$dtg_mask" "$1"
        DIAG_TRAFFIC_LOG_REQUESTS=$((DIAG_TRAFFIC_LOG_REQUESTS + DTC_LOG_REQUESTS))
        DIAG_TRAFFIC_LOG_REFUSED=$((DIAG_TRAFFIC_LOG_REFUSED + DTC_LOG_REFUSED))
        DIAG_TRAFFIC_REFUSED=$((DIAG_TRAFFIC_REFUSED + DTC_REFUSED))
        DIAG_TRAFFIC_LOG_SENT=$(((DIAG_TRAFFIC_LOG_REQUESTS - DIAG_TRAFFIC_LOG_REFUSED) * 256))
        printf 'diag_traffic attempt=%s rc=%s log_requests=%s log_refused=%s refused=%s\n' \
            "$DIAG_TRAFFIC_ATTEMPTS" "$DIAG_TRAFFIC_RC" "$DTC_LOG_REQUESTS" "$DTC_LOG_REFUSED" "$DTC_REFUSED" >>"$2"
        # Only a run whose every log request was refused is repeated; a
        # partly refused run keeps its count, and callers judge what was sent.
        if [ "${DIAG_TRAFFIC_RC:-1}" != 0 ] || [ "$DTC_LOG_REQUESTS" -eq 0 ] ||
           [ "$DTC_LOG_REFUSED" -lt "$DTC_LOG_REQUESTS" ] ||
           [ "$DIAG_TRAFFIC_ATTEMPTS" -gt "$dtg_retries" ]; then
            break
        fi
        sleep 3
    done
    if [ "$DIAG_TRAFFIC_REFUSED" -gt 0 ] && [ "${DIAG_TRAFFIC_QUIET:-0}" != 1 ]; then
        log_info "[DIAG-TRAFFIC] test_diag -s $dtg_mask -i $1: $DIAG_TRAFFIC_ATTEMPTS run(s), $DIAG_TRAFFIC_REFUSED request(s) refused ('Unable to get test handle'), $DIAG_TRAFFIC_LOG_REFUSED of $DIAG_TRAFFIC_LOG_REQUESTS log requests, so $DIAG_TRAFFIC_LOG_SENT stress-test log packets (0x115F) sent"
    fi
    [ "${DIAG_TRAFFIC_RC:-1}" = 0 ]
}

# diag_traffic_count_requests <log-file> <byte-offset> <type-mask> <iterations>
# Count, in the test_diag output appended to <log-file> after <byte-offset>,
# the log stress requests ("Sending log packets") and the refused requests
# ("Unable to get test handle"). A refusal is charged to the type of the
# last "Sending ... packets" line before it, and with a log-only mask (2)
# every refusal is a log one. When the output names no log request although
# <type-mask> has the log bit (0x2), <iterations> log requests are assumed.
# Sets DTC_LOG_REQUESTS, DTC_LOG_REFUSED and DTC_REFUSED.
diag_traffic_count_requests() {
    dtc_counts=$(tail -c +"$((${2:-0} + 1))" "$1" 2>/dev/null | awk -v mask="${3:-7}" '
        /Sending log packets/ { cur = "log"; lr++ }
        /Sending msg packets/ { cur = "msg" }
        /Sending event/ { cur = "event" }
        /Unable to get test handle/ {
            all++
            if (cur == "log" || mask + 0 == 2) lf++
        }
        END { printf "%d %d %d\n", lr, lf, all }')
    DTC_LOG_REQUESTS=${dtc_counts%% *}
    dtc_rest=${dtc_counts#* }
    DTC_LOG_REFUSED=${dtc_rest%% *}
    DTC_REFUSED=${dtc_rest#* }
    case "$DTC_LOG_REQUESTS$DTC_LOG_REFUSED$DTC_REFUSED" in
        ''|*[!0-9]*) DTC_LOG_REQUESTS=0; DTC_LOG_REFUSED=0; DTC_REFUSED=0 ;;
    esac
    if [ "$DTC_LOG_REQUESTS" -eq 0 ] && [ $((${3:-7} & 2)) -ne 0 ]; then
        DTC_LOG_REQUESTS=${4:-0}
    fi
    [ "$DTC_LOG_REFUSED" -le "$DTC_LOG_REQUESTS" ] || DTC_LOG_REFUSED=$DTC_LOG_REQUESTS
}

# diag_traffic_loop_start <log-file> <iterations-per-run> [type-mask] [pause-s] [nice]
# Start a background loop that repeats diag_traffic_generate (bound per
# run: 5 s per iteration plus 30 s) until diag_traffic_loop_stop, logging
# one "diag_traffic run=<n> ms=<run time> log_sent=<packets>
# log_refused=<requests> rc=<rc>" line per run to <log-file>; a run much
# longer than its iterations shows a starved test_diag. Every run is a new
# DIAG client registration, so the loop also churns diag-router clients.
# A loop run is not repeated when test_diag refuses its requests (the stop
# waits for one run's bound). [pause-s] (default 0) is a sleep after each
# successful run, so a long loop keeps the traffic rate bounded and the
# next run finds the previous stress test finished.
# [nice] is passed to diag_traffic_generate.
# Sets DIAG_TRAFFIC_LOOP_PID. Returns 2 when test_diag is not installed and
# 1 when the loop exited at once.
# shellcheck disable=SC2034 # DIAG_TRAFFIC_LOOP_PID is read by callers.
diag_traffic_loop_start() {
    DIAG_TRAFFIC_LOOP_PID=""
    DIAG_TRAFFIC_LOOP_BOUND=$(($2 * 5 + 30))
    command -v test_diag >/dev/null 2>&1 || return 2
    rm -f "$1.stop"
    : >>"$1" || return 1
    (
        dtl_run=0
        while [ ! -e "$1.stop" ]; do
            dtl_run=$((dtl_run + 1))
            monotonic_ms_now
            dtl_t0=$MONOTONIC_MS
            # No repeat inside a loop run (the stop waits for one run's
            # bound) and no console line per run: the run line below counts.
            DIAG_TRAFFIC_RETRIES=0 DIAG_TRAFFIC_QUIET=1 diag_traffic_generate "$2" "$1" "$DIAG_TRAFFIC_LOOP_BOUND" "${3:-7}" "${5:-}"
            monotonic_ms_now
            printf 'diag_traffic run=%s ms=%s log_sent=%s log_refused=%s rc=%s\n' "$dtl_run" "$((MONOTONIC_MS - dtl_t0))" \
                "$DIAG_TRAFFIC_LOG_SENT" "$DIAG_TRAFFIC_LOG_REFUSED" "$DIAG_TRAFFIC_RC" >>"$1"
            if [ "$DIAG_TRAFFIC_RC" = 0 ]; then
                [ "${4:-0}" -gt 0 ] && sleep "$4"
            else
                # A failing test_diag returns at once; do not spin on it.
                sleep 1
            fi
        done
    ) &
    DIAG_TRAFFIC_LOOP_PID=$!
    sleep 1
    kill -0 "$DIAG_TRAFFIC_LOOP_PID" 2>/dev/null || return 1
    return 0
}
# diag_traffic_loop_stop <log-file>
# Stop the loop diag_traffic_loop_start started for <log-file>: ask it to
# end after its current run, wait for that run's bound plus 10 s (so a hung
# run still ends on its bound and counts as failed), then TERM the loop and
# KILL it and the test_diag processes it started. Callers keep the
# iterations per run small, since the wait grows with them. Sets
# DIAG_TRAFFIC_RUNS and DIAG_TRAFFIC_FAILED (runs with rc other than 0).
# Returns 1 when the loop had to be killed.
# shellcheck disable=SC2034 # DIAG_TRAFFIC_* are read by callers.
diag_traffic_loop_stop() {
    dtls_rc=0
    : >"$1.stop" 2>/dev/null || true
    if [ -n "${DIAG_TRAFFIC_LOOP_PID:-}" ]; then
        if ! diag_wait_for_pid_exit "$DIAG_TRAFFIC_LOOP_PID" $((${DIAG_TRAFFIC_LOOP_BOUND:-60} + 10)); then
            # Only the loop's own test_diag and wait helpers, never another
            # test_diag on the system.
            dtls_kids=$(process_descendants "$DIAG_TRAFFIC_LOOP_PID") || dtls_kids=""
            kill -TERM "$DIAG_TRAFFIC_LOOP_PID" 2>/dev/null || true
            [ -n "$dtls_kids" ] && process_kill_saved KILL "$dtls_kids"
            kill -KILL "$DIAG_TRAFFIC_LOOP_PID" 2>/dev/null || true
            wait "$DIAG_TRAFFIC_LOOP_PID" 2>/dev/null || true
            dtls_rc=1
        fi
        DIAG_TRAFFIC_LOOP_PID=""
    fi
    DIAG_TRAFFIC_RUNS=$(grep -c '^diag_traffic run=' "$1" 2>/dev/null) || DIAG_TRAFFIC_RUNS=0
    DIAG_TRAFFIC_FAILED=$(grep '^diag_traffic run=' "$1" 2>/dev/null | grep -vc ' rc=0$') ||
        DIAG_TRAFFIC_FAILED=0
    rm -f "$1.stop"
    return "$dtls_rc"
}

# diag_output_file_rows <dir>
# Print "<bytes>\t<file-name>\t<path>" for every regular file below <dir>,
# sorted by path. diag_mdlog names its files diag_log_<time>.qmdl or .qmdl2,
# so the order is the creation order within one directory. Returns 1 when
# <dir> is absent.
diag_output_file_rows() {
    [ -d "${1:-}" ] || return 1
    find "$1" -type f 2>/dev/null | sort | while IFS= read -r dofr_path; do
        dofr_bytes=$(wc -c <"$dofr_path" 2>/dev/null | tr -d ' ')
        printf '%s\t%s\t%s\n' "${dofr_bytes:-0}" "${dofr_path##*/}" "$dofr_path"
    done
}

# diag_file_last_byte <file>
# Print the last byte of <file> as two lowercase hex digits. Every DIAG
# packet, HDLC encoded or in the non-HDLC frame (0x7E, version, length,
# payload, 0x7E), ends with the 0x7E flag, so a log file closed on a packet
# boundary ends with 7e. Returns 1 for a missing or empty file.
diag_file_last_byte() {
    [ -s "${1:-}" ] || return 1
    tail -c 1 "$1" 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n'
}

# diag_pid_socket_count <pid>
# Print the number of socket descriptors open in /proc/<pid>/fd. Returns 1
# when the process is gone.
diag_pid_socket_count() {
    [ -d "/proc/${1:-none}/fd" ] || return 1
    dpsc_n=0
    for dpsc_fd in "/proc/$1/fd/"*; do
        case "$(readlink "$dpsc_fd" 2>/dev/null)" in
            socket:*) dpsc_n=$((dpsc_n + 1)) ;;
        esac
    done
    printf '%s\n' "$dpsc_n"
}

# diag_crash_context <pid> <rc> <kernel-mark> <out-prefix>
# When <rc> is a signal exit (129-192) of the reaped process <pid>, print
# what is known about the crash: the core dump systemd-coredump recorded for
# <pid> in this boot (coredumpctl info; for a core-dumping signal retried
# for up to 10 s while the dump is still being written) and the kernel log since <kernel-mark> (from
# kernel_log_mark, may be empty), saved as <out-prefix>_coredump.txt and
# <out-prefix>_kernel.log and printed with LAVA markers escaped. Sets
# DIAG_CRASH_SIGNAL to the signal number, empty when <rc> is no signal exit.
# A wait status cannot tell exit(N) from signal N-128, so callers word the
# signal as likely.
# shellcheck disable=SC2034 # DIAG_CRASH_SIGNAL is read by callers.
diag_crash_context() {
    DIAG_CRASH_SIGNAL=""
    is_decimal_in_range "${2:-x}" 129 192 || return 0
    DIAG_CRASH_SIGNAL=$(($2 - 128))
    log_info "[DIAG-CRASH] pid $1 ended with rc $2 (signal $DIAG_CRASH_SIGNAL)"
    if command -v coredumpctl >/dev/null 2>&1; then
        # Journal match on this boot, so an older dump of a reused PID is
        # not shown.
        dcc_boot=$(tr -d '-' </proc/sys/kernel/random/boot_id 2>/dev/null)
        # QUIT ILL TRAP ABRT BUS FPE SEGV SYS dump a core; others never do.
        case "$DIAG_CRASH_SIGNAL" in
            3|4|5|6|7|8|11|31) dcc_tries=10 ;;
            *) dcc_tries=1 ;;
        esac
        dcc_try=0
        while :; do
            if [ -n "$dcc_boot" ]; then
                coredumpctl info --no-pager "COREDUMP_PID=$1" "_BOOT_ID=$dcc_boot" >"$4_coredump.txt" 2>&1 && break
            else
                coredumpctl info --no-pager "COREDUMP_PID=$1" >"$4_coredump.txt" 2>&1 && break
            fi
            dcc_try=$((dcc_try + 1))
            [ "$dcc_try" -lt "$dcc_tries" ] || break
            sleep 1
        done
        log_file_with_label_escaped "coredumpctl $1" "$4_coredump.txt" 80
    else
        log_info "[DIAG-CRASH] coredumpctl is not installed, no stack trace for pid $1"
    fi
    if [ -n "$3" ] && kernel_log_since "$3" "$4_kernel.log"; then
        tail -n 40 "$4_kernel.log" >"$4_kernel_tail.log" 2>/dev/null
        log_file_with_label_escaped "kernel log since the start of pid $1 ($KERNEL_LOG_SINCE_STATUS, last 40 lines)" "$4_kernel_tail.log"
    fi
    return 0
}

# diag_router_check_alive <pid> <owned> <router-log> <out-prefix> [kernel-mark]
# Check that the diag-router <pid> the DIAG clients use is still alive, so a
# client failure after a router death is not blamed on the client. Returns 0
# when it is alive or <pid> is empty. Otherwise, for a router this shell
# started (<owned> 1), reap it for its wait status and print the last 40
# lines of <router-log>; then print the crash context (diag_crash_context:
# core dump and kernel log since [kernel-mark]) to <out-prefix>_*, set
# DIAG_ROUTER_GONE to a sentence naming the pid and status for the FAIL
# reason and return 1. The caller records the FAIL and forgets the pid.
# shellcheck disable=SC2034 # DIAG_ROUTER_GONE is read by callers.
diag_router_check_alive() {
    DIAG_ROUTER_GONE=""
    [ -n "$1" ] || return 0
    diag_pid_alive "$1" && return 0
    drca_rc=""
    if [ "$2" = 1 ]; then
        wait "$1" 2>/dev/null
        drca_rc=$?
        # 127: not a child of this shell, so no status.
        [ "$drca_rc" -eq 127 ] && drca_rc=""
        diag_unregister_owned_pid "$1"
        tail -n 40 "$3" >"$4_output_tail.log" 2>/dev/null
        log_file_with_label_escaped "diag-router $1 output (last 40 lines)" "$4_output_tail.log"
    fi
    diag_crash_context "$1" "$drca_rc" "${5:-}" "$4"
    if [ -n "$DIAG_CRASH_SIGNAL" ]; then
        DIAG_ROUTER_GONE="diag-router pid $1 died (wait status $drca_rc, likely signal $DIAG_CRASH_SIGNAL)"
    elif [ -n "$drca_rc" ]; then
        DIAG_ROUTER_GONE="diag-router pid $1 exited (status $drca_rc)"
    else
        DIAG_ROUTER_GONE="diag-router pid $1 is gone (exit status unknown)"
    fi
    log_info "[DIAG-ROUTER] $DIAG_ROUTER_GONE"
    return 1
}

# diag_crash_evidence <output-file> [process-regex] [before-file]
# Write the kernel log and current-boot journal lines that report a crash
# of a DIAG process to <output-file> and print their count: the arm64
# "<comm>[<pid>]: unhandled" signal report, "segfault at" lines and the
# systemd-coredump "Process <pid> (<comm>) of user <uid> dumped core" or
# "terminated abnormally" lines. [process-regex] defaults to every libdiag
# and diag-router program (comm is cut to 15 characters by the kernel).
# With [before-file] (the output of an earlier call) the count covers only
# the lines that file lacks, so a report is still found when older kernel
# log lines have wrapped out of the ring buffer. Returns 1 when neither the
# kernel log nor the journal is readable.
diag_crash_evidence() {
    dce_re=${2:-'diag_mdlog|diag-router|diag_klog|diag_socket_log|diag_dci_sample|diag_callback_s|test_diag'}
    dce_read=1
    : >"$1" || return 1
    if dce_klog=$(dmesg 2>/dev/null); then
        dce_read=0
        printf '%s\n' "$dce_klog" |
            grep -E "($dce_re)\\[[0-9]+\\]: (unhandled|segfault)|($dce_re).*segfault at" >>"$1"
    fi
    if command -v journalctl >/dev/null 2>&1 &&
       dce_journal=$(journalctl -b --no-pager -q 2>/dev/null); then
        dce_read=0
        printf '%s\n' "$dce_journal" |
            grep -E "\\(($dce_re)\\) of user [0-9]+ (dumped core|terminated abnormally)" >>"$1"
    fi
    [ "$dce_read" -eq 0 ] || return 1
    if [ -n "${3:-}" ] && [ -f "$3" ]; then
        awk -v before="$3" 'BEGIN { while ((getline l < before) > 0) seen[l] = 1 }
            !($0 in seen) { n++ } END { print n + 0 }' "$1"
    else
        wc -l <"$1" | tr -d ' '
    fi
}

# diag_count_log_packets <dir> <log-code> <log-length>
# Count the DIAG log packets of <log-code> (hex, e.g. 115f) and record
# length <log-length> (bytes, header included) in the diag_mdlog output
# files below <dir>, taken in name order and leaving out *.xml. Each file
# is read as the HDLC stream libdiag writes: 0x7d escapes are undone, then
# every "10 00 <len> <len> <code>" header (DIAG_CMD_LOG 0x10, more 0, the
# packet and the log record length little endian, the code little endian)
# counts once. Prints the count. Returns 1 when od is missing.
diag_count_log_packets() {
    command -v od >/dev/null 2>&1 || return 1
    dclp_sig=$(awk -v c="$2" -v l="$3" 'BEGIN {
        h = "0123456789abcdef"; c = tolower(c)
        lo = l % 256; hi = int(l / 256) % 256
        len = substr(h, int(lo / 16) + 1, 1) substr(h, lo % 16 + 1, 1) substr(h, int(hi / 16) + 1, 1) substr(h, hi % 16 + 1, 1)
        printf "1000%s%s%s%s\n", len, len, substr(c, 3, 2), substr(c, 1, 2)
    }')
    find "$1" -type f ! -name '*.xml' 2>/dev/null | sort | while IFS= read -r dclp_f; do
        od -An -v -tx1 "$dclp_f"
        echo "--"
    done | awk -v sig="$dclp_sig" '
        $1 == "--" { w = ""; esc = 0; next }
        {
            for (i = 1; i <= NF; i++) {
                b = $i
                if (esc) {
                    esc = 0
                    if (b == "5e") b = "7e"; else if (b == "5d") b = "7d"
                } else if (b == "7d") {
                    esc = 1
                    continue
                }
                w = w b
                if (length(w) > 16) w = substr(w, 3)
                if (w == sig) n++
            }
        }
        END { print n + 0 }'
}

# diag_output_growth_windows <dir> <pid> <windows> <window-s> <out-tsv>
# Sample the output size below <dir> every 200 ms (1 s when sleep takes
# whole seconds only) over <windows> consecutive windows of <window-s>
# seconds on the monotonic clock while the logger <pid> runs. Writes one
# "<window>\t<start-ms>\t<end-ms>\t<bytes>\t<bytes-per-s>\t<longest-gap-ms>"
# row per window to <out-tsv>, the gap being the longest stretch without
# growth that ended or was still open in that window. Sets
# DIAG_LONGEST_GAP_MS over all windows, DIAG_STALL_WINDOWS to the windows
# with no growth and DIAG_WINDOWS_DONE. Returns 0 when every window ran, 2
# when <pid> exited.
# shellcheck disable=SC2034 # DIAG_* are read by callers.
diag_output_growth_windows() {
    printf 'window\tstart_ms\tend_ms\tbytes\tbytes_per_s\tlongest_gap_ms\n' >"$5"
    DIAG_LONGEST_GAP_MS=0
    DIAG_STALL_WINDOWS=0
    DIAG_WINDOWS_DONE=0
    dogw_prev=$(diag_output_bytes "$1")
    monotonic_ms_now
    dogw_last_growth=$MONOTONIC_MS
    dogw_w=1
    while [ "$dogw_w" -le "$3" ]; do
        monotonic_ms_now
        dogw_start=$MONOTONIC_MS
        dogw_end=$((dogw_start + $4 * 1000))
        dogw_delta=0
        dogw_gap=0
        dogw_now=$dogw_start
        while [ "$dogw_now" -lt "$dogw_end" ]; do
            sleep 0.2 2>/dev/null || sleep 1
            diag_pid_alive "$2" || return 2
            dogw_bytes=$(diag_output_bytes "$1")
            monotonic_ms_now
            dogw_now=$MONOTONIC_MS
            # Rotation deletes the oldest file, so the total can drop: only
            # increases count as bytes, and a window without one is a stall.
            if [ "$dogw_bytes" -gt "$dogw_prev" ]; then
                dogw_delta=$((dogw_delta + dogw_bytes - dogw_prev))
                dogw_open=$((dogw_now - dogw_last_growth))
                [ "$dogw_open" -gt "$dogw_gap" ] && dogw_gap=$dogw_open
                dogw_last_growth=$dogw_now
            fi
            dogw_prev=$dogw_bytes
        done
        dogw_open=$((dogw_now - dogw_last_growth))
        [ "$dogw_open" -gt "$dogw_gap" ] && dogw_gap=$dogw_open
        [ "$dogw_gap" -gt "$DIAG_LONGEST_GAP_MS" ] && DIAG_LONGEST_GAP_MS=$dogw_gap
        [ "$dogw_delta" -eq 0 ] && DIAG_STALL_WINDOWS=$((DIAG_STALL_WINDOWS + 1))
        dogw_ms=$((dogw_now - dogw_start))
        [ "$dogw_ms" -gt 0 ] || dogw_ms=1
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$dogw_w" "$dogw_start" "$dogw_now" "$dogw_delta" \
            "$((dogw_delta * 1000 / dogw_ms))" "$dogw_gap" >>"$5"
        DIAG_WINDOWS_DONE=$dogw_w
        dogw_w=$((dogw_w + 1))
    done
    return 0
}

# diag_mdlog_preflight [tool...]
# The checks every diag_mdlog suite makes before it starts a session, in
# order: diag_mdlog installed (on Yocto libdiag-bin, which only the overlay
# image qcom-multimedia-proprietary-image installs; on Debian, Ubuntu and
# RPM distros qcom-diag), root (diag_mdlog drops root to its own uid only
# when started as root), no live diag_mdlog of another owner holding the
# DIAG peripherals, and each [tool] installed. Both packages install every
# program of libdiag (usr/bin/*), so a [tool] missing next to diag_mdlog is
# a packaging defect.
# Sets DIAG_MDLOG_PATH and DIAG_PREFLIGHT_REASON, and clears the optional
# mask and mode globals of diag_start_mdlog_session so that a value from the
# environment cannot change the suite's sessions; a suite passes its options
# as extra arguments. Returns 0 when ready, 2 for a SKIP and 1 for a FAIL.
# shellcheck disable=SC2034 # DIAG_PREFLIGHT_REASON and the cleared globals are read elsewhere.
diag_mdlog_preflight() {
    DIAG_MASK_FILE=""
    DIAG_MASK_LIST=""
    DIAG_PERIPHERAL_MASK=""
    DIAG_PROCESSOR_MASK=""
    DIAG_USERPD_MASK=""
    DIAG_QDSS_MASK=""
    DIAG_TX_MODE=""
    DIAG_BUFFER_PERIPHERAL_MASK=""
    DIAG_ETR_BUFFER_SIZE=""
    DIAG_QMDL2_V2=""
    DIAG_PREFLIGHT_REASON=""
    DIAG_MDLOG_PATH=$(command -v diag_mdlog 2>/dev/null || true)
    # The package that ships diag_mdlog and the other libdiag tools.
    dmp_os=$(awk -F '=' '$1 == "ID" { gsub(/"/, "", $2); print $2 }' /etc/os-release 2>/dev/null)
    case "$dmp_os" in
        debian|ubuntu|centos|rhel|fedora)
            dmp_pkg="qcom-diag (qualcomm-linux pkg-libdiag, or pkg-rpm-libdiag on RPM distros)" ;;
        *)
            dmp_pkg="libdiag-bin" ;;
    esac
    if [ -z "$DIAG_MDLOG_PATH" ]; then
        case "$dmp_pkg" in
            libdiag-bin)
                DIAG_PREFLIGHT_REASON="diag_mdlog is not installed: libdiag-bin is installed only by the overlay image (qcom-multimedia-proprietary-image.bb CORE_IMAGE_BASE_INSTALL), PATH=$PATH" ;;
            *)
                DIAG_PREFLIGHT_REASON="diag_mdlog is not installed: on ${dmp_os:-this distro} it ships in $dmp_pkg with diag-router, which this image does not install, PATH=$PATH" ;;
        esac
        return 2
    fi
    if [ "$(id -u 2>/dev/null || echo 1)" -ne 0 ]; then
        DIAG_PREFLIGHT_REASON="diag_mdlog sessions need root, uid=$(id -u 2>/dev/null)"
        return 2
    fi
    dmp_live=""
    for dmp_pid in $(diag_find_pids_by_name diag_mdlog); do
        diag_pid_alive "$dmp_pid" && dmp_live="$dmp_live $dmp_pid"
    done
    if [ -n "$dmp_live" ]; then
        DIAG_PREFLIGHT_REASON="a diag_mdlog session of another owner is active, pids:$dmp_live; it holds the DIAG peripherals"
        return 2
    fi
    for dmp_tool in "$@"; do
        if ! command -v "$dmp_tool" >/dev/null 2>&1; then
            DIAG_PREFLIGHT_REASON="$dmp_tool is missing although diag_mdlog is installed at $DIAG_MDLOG_PATH; $dmp_pkg ships both"
            return 1
        fi
    done
    return 0
}
