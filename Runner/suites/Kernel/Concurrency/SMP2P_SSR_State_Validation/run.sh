#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
INIT_ENV=""
SEARCH="$SCRIPT_DIR"

while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH")
done

if [ -z "$INIT_ENV" ]; then
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    exit 1
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_qrtr.sh"

SMP2P_PROCESSORS=""
SMP2P_ROUNDS=3
SMP2P_LOAD_CPUS=auto
SMP2P_TIMEOUT=60
SMP2P_RES_SUFFIX=""
LOOKUP_TIMEOUT=5

# usage
# Print the CLI contract to stdout.
usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --processors LIST    Comma-separated remoteproc names, default: every running processor except modem" \
        "  --rounds N           Stop/start cycles per processor, 1-50, default: $SMP2P_ROUNDS" \
        "  --load-cpus N|auto   CPUs kept busy during the cycles, auto (or 0) for every online CPU, default: $SMP2P_LOAD_CPUS" \
        "  --timeout SECONDS    Deadline of each stop and start, 1-600, default: $SMP2P_TIMEOUT" \
        "  --res-suffix NAME    Appends _NAME to the result name, .res file and evidence directory" \
        "  -h, --help"
}

# parse_args <arguments...>
# Apply the CLI options. Returns 2 for a missing value or an unknown option.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --processors|--rounds|--load-cpus|--timeout|--res-suffix)
                [ "$#" -ge 2 ] || return 2
                case "$1" in
                    --processors) SMP2P_PROCESSORS=$2 ;;
                    --rounds) SMP2P_ROUNDS=$2 ;;
                    --load-cpus) SMP2P_LOAD_CPUS=$2 ;;
                    --timeout) SMP2P_TIMEOUT=$2 ;;
                    --res-suffix) SMP2P_RES_SUFFIX=$2 ;;
                esac
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                log_error "Unknown argument: $1"
                return 2
                ;;
        esac
    done
}

parse_args "$@" || {
    usage >&2
    exit 2
}

TESTNAME="SMP2P_SSR_State_Validation"
suffix_valid=1
case "$SMP2P_RES_SUFFIX" in
    *[!A-Za-z0-9_-]*) suffix_valid=0 ;;
    ?*) TESTNAME="${TESTNAME}_$SMP2P_RES_SUFFIX" ;;
esac
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
[ "$suffix_valid" -eq 1 ] || test_result_finish FAIL "--res-suffix accepts letters, digits, _ and - only"
# Seed the wall clock once before the first step (RTC, then the kernel build
# time) and give NTP a bounded chance, so log timestamps and the evidence directory
# name are meaningful; every duration stays on the monotonic clock, which an NTP step
# does not move.
ensure_reasonable_clock || log_warn "The system clock could not be brought to a reasonable date; log timestamps may be wrong"
wait_for_time_sync || log_info "No time synchronization yet; durations stay on the monotonic clock"
RESULT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory"

OWNED_PATH=""
TRACE_DIR=""
LOAD_STOP=""
LOAD_PIDS=""
# cleanup
# Stop the background load, remove the trace instance and start the processor
# this run left stopped. Returns 1 when either could not be restored.
cleanup() {
    # A state write still blocked in the kernel is stopped before restoring.
    bounded_timeout_cancel || true
    cleanup_rc=0
    cpu_load_stop
    if [ -n "$LOAD_PIDS" ]; then
        : >"$LOAD_STOP"
        # shellcheck disable=SC2086 # Space-separated pid list.
        wait_pids_bounded $((LOOKUP_TIMEOUT + 30)) "$RESULT_DIR/cleanup_load.status" $LOAD_PIDS || true
        LOAD_PIDS=""
    fi
    if [ -n "$TRACE_DIR" ]; then
        if tracefs_instance_remove "$TRACE_DIR"; then
            TRACE_DIR=""
        else
            log_fail "Could not remove the trace instance $TRACE_DIR"
            cleanup_rc=1
        fi
    fi
    if [ -n "$OWNED_PATH" ]; then
        log_info "[SMP2P-SSR-CLEANUP] starting $OWNED_PATH again, state=$(get_remoteproc_state "$OWNED_PATH")"
        if remoteproc_restore_running "$OWNED_PATH" "$SMP2P_TIMEOUT" 1; then
            OWNED_PATH=""
        else
            log_fail "Could not return $OWNED_PATH to running, state=$(get_remoteproc_state "$OWNED_PATH")"
            cleanup_rc=1
        fi
    fi
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
# auto, the default, and 0 load every online CPU the DUT reports.
case "$SMP2P_LOAD_CPUS" in
    auto) SMP2P_LOAD_CPUS=0 ;;
esac
log_info "[SMP2P-SSR-POLICY] processors=${SMP2P_PROCESSORS:-auto} rounds=$SMP2P_ROUNDS load_cpus=$SMP2P_LOAD_CPUS (0: every online CPU) timeout=${SMP2P_TIMEOUT}s evidence=$RESULT_DIR"

is_decimal_in_range "$SMP2P_ROUNDS" 1 50 || test_result_finish FAIL "--rounds must be an integer from 1 to 50"
is_decimal_in_range "$SMP2P_LOAD_CPUS" 0 1024 || test_result_finish FAIL "--load-cpus must be auto or an integer from 0 to 1024"
is_decimal_in_range "$SMP2P_TIMEOUT" 1 600 || test_result_finish FAIL "--timeout must be an integer from 1 to 600"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr wc readlink dmesg; then
    test_result_finish SKIP "$TESTNAME SKIP: SMP2P state checks need image-provided awk, grep, sed, sort, tr, wc, readlink and dmesg"
fi
isroot || test_result_finish SKIP "$TESTNAME SKIP: restarting a remote processor requires root"
smp2p_runtime_devices >"$RESULT_DIR/smp2p_devices.log" 2>/dev/null ||
    test_result_finish SKIP "$TESTNAME SKIP: no device is bound to the qcom_smp2p driver"
log_info "[SMP2P-SSR-DEVICES] $(tr '\n' ' ' <"$RESULT_DIR/smp2p_devices.log")"

list_remoteproc_instances "$RESULT_DIR/remoteproc_inventory.log" || true
log_file_with_label "SMP2P-SSR-REMOTEPROC" "$RESULT_DIR/remoteproc_inventory.log" 20
running=$(remoteproc_select_restartable "$SMP2P_PROCESSORS" "$RESULT_DIR/selectable.tsv" "$RESULT_DIR/not_selected.tsv")
select_rc=$?
[ "$select_rc" -eq 3 ] && test_result_finish FAIL "--processors accepts comma-separated remoteproc names only"
# A processor that Linux booted and that does not run is a failed boot or
# recovery of the image: it FAILs, and the run goes on with those that run.
remoteproc_record_boot_failures "$SMP2P_PROCESSORS" "$RESULT_DIR/boot_failures.tsv" || true
while IFS="$(printf '\t')" read -r rej_name rej_reason; do
    remoteproc_listed_in "$rej_name" "$RESULT_DIR/boot_failures.tsv" && continue
    rej_note=""
    remoteproc_listed_in "$rej_name" "$RESULT_DIR/boot_failures.tsv.undetermined" &&
        rej_note="; whether Linux booted it is undetermined, the kernel log no longer holds the boot"
    test_result_record SKIP "Requested processor $rej_name $rej_reason$rej_note"
done <"$RESULT_DIR/not_selected.tsv"
TARGETS="$RESULT_DIR/targets.tsv"
: >"$TARGETS"
while IFS="$(printf '\t')" read -r s_path s_name s_device; do
    # The q6v5 interrupts of a processor are SMP2P inbound entries of its
    # own SMP2P device, which tells its state bits apart from the others.
    if s_smp2p=$(remoteproc_smp2p_device "$s_path"); then
        printf '%s\t%s\t%s\t%s\n' "$s_path" "$s_name" "$s_device" "$s_smp2p" >>"$TARGETS"
        log_info "processor=$s_name device=$s_device smp2p=$s_smp2p"
    elif [ -n "$SMP2P_PROCESSORS" ]; then
        test_result_record SKIP "Requested processor $s_name has no single qcom_smp2p supplier device link, so its SMP2P state bits cannot be attributed"
    else
        log_info "processor=$s_name has no single qcom_smp2p supplier device link and is not checked"
    fi
done <"$RESULT_DIR/selectable.tsv"
[ -s "$TARGETS" ] ||
    test_result_finish_skip_unless_failed "$TESTNAME SKIP: no selected running processor has an attributable SMP2P device (running=${running:-0})$REMOTEPROC_BOOT_SCAN_NOTE"

# The qcom_smp2p trace events show each inbound state change, the restart
# acknowledgement and each outbound update. They are optional evidence: the
# q6v5 interrupt counts remain when tracefs is unavailable.
TRACE_SYSTEM=""
if TRACE_DIR=$(tracefs_instance_create "testkit_smp2p_$$"); then
    for t_system in qcom_smp2p smp2p; do
        if tracefs_instance_enable_events "$TRACE_DIR" "$t_system"; then
            TRACE_SYSTEM=$t_system
            break
        fi
    done
    if [ -z "$TRACE_SYSTEM" ]; then
        log_info "The qcom_smp2p trace events are not available in tracefs: only the q6v5 interrupt counts are checked"
        tracefs_instance_remove "$TRACE_DIR" && TRACE_DIR=""
    else
        log_info "Tracing $TRACE_SYSTEM events in the private instance $TRACE_DIR"
    fi
else
    TRACE_DIR=""
    log_info "tracefs instances are unavailable: only the q6v5 interrupt counts are checked"
fi

# Background load: busy CPUs and a QRTR name-service client in a loop, the
# IPC traffic that shares the GLINK and SMP2P edges with the restarts.
LOAD_STOP="$RESULT_DIR/stop-load"
rm -f "$LOAD_STOP"
get_online_cpus >"$RESULT_DIR/online_cpus.log" 2>/dev/null || printf '0\n' >"$RESULT_DIR/online_cpus.log"
if [ "$SMP2P_LOAD_CPUS" -gt 0 ]; then
    head -n "$SMP2P_LOAD_CPUS" "$RESULT_DIR/online_cpus.log" >"$RESULT_DIR/load_cpus.log"
else
    cp "$RESULT_DIR/online_cpus.log" "$RESULT_DIR/load_cpus.log"
fi
# shellcheck disable=SC2046 # One CPU number per line.
cpu_load_start $(cat "$RESULT_DIR/load_cpus.log") ||
    test_result_finish FAIL "$TESTNAME FAIL: the CPU load could not be started"
QRTR_LOAD=0
if qrtr_runtime_present && command -v python3 >/dev/null 2>&1; then
    : >"$RESULT_DIR/no_rows.log"
    : >"$RESULT_DIR/qrtr_load.log"
    qrtr_presence_loop "$RESULT_DIR/no_rows.log" "$LOAD_STOP" "$RESULT_DIR/qrtr_load.log" "$LOOKUP_TIMEOUT" &
    LOAD_PIDS=$!
    QRTR_LOAD=1
fi
log_info "Load: $(wc -l <"$RESULT_DIR/load_cpus.log" | tr -d ' ') busy CPUs, QRTR lookup loop=$QRTR_LOAD"

aborted=0
exec 3<"$TARGETS"
while [ "$aborted" -eq 0 ] && IFS="$(printf '\t')" read -r t_path t_name t_device t_smp2p <&3; do
    t_ack_rounds=0
    round=1
    while [ "$round" -le "$SMP2P_ROUNDS" ]; do
        r_dir="$RESULT_DIR/$t_name/round-$round"
        mkdir -p "$r_dir"
        r_label="processor=$t_name smp2p=$t_smp2p round=$round"
        remoteproc_q6v5_irq_snapshot "$t_path" "$r_dir/irq_before.log" || true
        [ -n "$TRACE_DIR" ] && : >"$TRACE_DIR/trace"
        r_load_before=0
        [ "$QRTR_LOAD" -eq 1 ] && r_load_before=$(wc -l <"$RESULT_DIR/qrtr_load.log" 2>/dev/null | tr -d ' ')
        r_rows=0
        [ "$QRTR_LOAD" -eq 1 ] && qrtr_capture_topology "$r_dir/qrtr_topology_before.log" "$LOOKUP_TIMEOUT" >/dev/null 2>&1 && r_rows=1
        r_mark=$(kernel_log_mark) || test_result_finish FAIL "$TESTNAME FAIL: the kernel log is unavailable"
        OWNED_PATH=$t_path
        remoteproc_restart "$t_path" stop-start "$SMP2P_TIMEOUT" "$r_dir" >"$r_dir/restart.log" 2>&1
        r_rc=$?
        [ -n "$TRACE_DIR" ] && cat "$TRACE_DIR/trace" >"$r_dir/smp2p_trace.log" 2>/dev/null
        kernel_log_since "$r_mark" "$r_dir/kernel.log" || : >"$r_dir/kernel.log"
        log_file_with_label_escaped "SMP2P-SSR-RESTART" "$r_dir/restart.log" 40
        if [ "$r_rc" -ne 0 ]; then
            kernel_log_select_lines "$r_dir/kernel.log" "remoteproc|$t_name|$t_device|$t_smp2p|q6v5" >"$r_dir/processor_kernel.log" || true
            log_file_with_label_escaped "SMP2P-SSR-KERNEL" "$r_dir/processor_kernel.log" 60
            test_result_record FAIL "$r_label: the stop/start under load failed at step ${REMOTEPROC_RESTART_STEP:-unknown}, state=$(get_remoteproc_state "$t_path") artifact=$r_dir"
            aborted=1
            break
        fi
        OWNED_PATH=""
        r_problems=""
        # The next cycle stops the processor only once all its servers are
        # registered again, SSCTL included, as a client would find them.
        if [ "$r_rows" -eq 1 ] &&
           ! qrtr_wait_rows_restored "$r_dir/qrtr_topology_before.log" "$r_dir/qrtr_topology_after.log" \
               "$r_dir/qrtr_missing_rows.log" "$SMP2P_TIMEOUT" "$LOOKUP_TIMEOUT"; then
            log_file_with_label "SMP2P-SSR-QRTR-NOT-BACK" "$r_dir/qrtr_missing_rows.log" 20
            r_problems="$r_problems qrtr-servers-not-back"
        fi
        remoteproc_restart_problems "$r_dir/kernel.log" "$t_name" stop-start "$r_dir/irq_before.log" ||
            r_problems="$r_problems $REMOTEPROC_RESTART_PROBLEMS"
        # qcom_smp2p errors of the processor's own SMP2P device (smp2p.c),
        # scanned and printed like the other rules of the restart window.
        r_smp2p_re="$t_smp2p: (Unable to acquire remote smp2p item|failed)"
        grep -E "$r_smp2p_re" "$r_dir/kernel.log" >"$r_dir/smp2p_errors.log" 2>/dev/null || true
        r_smp2p_n=$(awk 'END { print NR }' "$r_dir/smp2p_errors.log")
        log_info "[SMP2P-SSR-ERROR-SCAN] processor=$t_name source=$r_dir/kernel.log (kernel log of this restart, window=${KERNEL_LOG_SINCE_STATUS:-unknown}) lines=$(awk 'END { print NR }' "$r_dir/kernel.log") rule=smp2p-errors pattern='$r_smp2p_re'; benign rules: none"
        log_file_with_label_escaped "SMP2P-SSR-ERROR-SCAN counted rule=smp2p-errors" "$r_dir/smp2p_errors.log" 20
        log_info "[SMP2P-SSR-ERROR-SCAN] summary processor=$t_name counted=$r_smp2p_n benign=0"
        if [ "$r_smp2p_n" -gt 0 ]; then
            r_problems="$r_problems smp2p-errors"
            [ -n "$REMOTEPROC_RESTART_EVIDENCE" ] ||
                REMOTEPROC_RESTART_EVIDENCE="rule=smp2p-errors: $(sed -n '1{s/\r$//;s/<LAVA_/< LAVA_/g;p;}' "$r_dir/smp2p_errors.log")"
        fi

        # The interrupts of the processor's own SMP2P entries: ready on every
        # boot, and stop only when the shutdown was not acknowledged through
        # SSCTL, in which case qcom_q6v5_request_stop() raised the stop bit
        # and waits up to 5 s for the remote's stop-ack.
        r_irq=$REMOTEPROC_IRQ_DELTAS
        r_stop=$(system_resource_field "$r_irq" stop_delta)
        r_trace="trace=unavailable"
        if [ -n "$TRACE_DIR" ]; then
            r_trace=$(smp2p_trace_summary "$r_dir/smp2p_trace.log" "$t_smp2p")
            [ "$(system_resource_field "$r_trace" rising)" -ge 1 ] ||
                r_problems="$r_problems no-inbound-smp2p-bit-set-traced"
            r_out=$(system_resource_field "$r_trace" out_changed)
            if [ -n "$r_stop" ] && [ "$r_stop" -ge 1 ] && [ "${r_out:-0}" -lt 2 ]; then
                r_problems="$r_problems stop-acked-without-outbound-stop-bit-set-and-cleared"
            fi
            # The request side of the handshake: Linux raised and cleared the
            # stop bit, so the remote had to acknowledge it.
            if [ -n "$r_stop" ] && [ "$r_stop" -eq 0 ] && [ "${r_out:-0}" -ge 2 ]; then
                r_problems="$r_problems outbound-stop-bit-raised-without-stop-ack"
            fi
            # The SSR acknowledgement runs when the remote negotiated it, which
            # does not change between restarts.
            r_ack=$(system_resource_field "$r_trace" ssr_ack)
            [ "$r_ack" -ge 1 ] && t_ack_rounds=$((t_ack_rounds + 1))
        fi
        # The load client completes a listing every second or so: one more
        # listing within a lookup timeout shows it survived the restart.
        if [ "$QRTR_LOAD" -eq 1 ]; then
            file_wait_lines_above "$RESULT_DIR/qrtr_load.log" "$r_load_before" $((LOOKUP_TIMEOUT + 2)) >/dev/null ||
                r_problems="$r_problems qrtr-load-stalled"
        fi
        for l_pid in $CPU_LOAD_PIDS; do
            kill -0 "$l_pid" 2>/dev/null || r_problems="$r_problems cpu-load-$l_pid-died"
        done
        r_detail="restart_ms=$REMOTEPROC_RESTART_MS kernel_boot_ms=$REMOTEPROC_KERNEL_BOOT_MS $r_irq $r_trace"
        if [ -n "$r_problems" ]; then
            log_file_with_label_escaped "SMP2P-SSR-TRACE" "$r_dir/smp2p_trace.log" 40
            log_file_with_label_escaped "SMP2P-SSR-KERNEL" "$r_dir/kernel.log.processor" 40
            log_file_with_label_escaped "SMP2P-SSR-SYSMON" "$r_dir/kernel.log.sysmon" 20
            log_file_with_label_escaped "SMP2P-SSR-STOP" "$r_dir/kernel.log.stop" 20
            log_file_with_label_escaped "SMP2P-SSR-FAULT" "$r_dir/kernel.log.faults" 60
            test_result_record FAIL "$r_label:$r_problems, $r_detail${REMOTEPROC_RESTART_EVIDENCE:+ first evidence: $REMOTEPROC_RESTART_EVIDENCE} artifact=$r_dir"
            aborted=1
            break
        fi
        log_info "$r_label: $r_detail"
        round=$((round + 1))
    done
    [ "$aborted" -eq 0 ] || break
    if [ -n "$TRACE_DIR" ] && [ "$t_ack_rounds" -ne 0 ] && [ "$t_ack_rounds" -ne "$SMP2P_ROUNDS" ]; then
        test_result_record FAIL "processor=$t_name smp2p=$t_smp2p: the SMP2P restart acknowledgement was traced in $t_ack_rounds of $SMP2P_ROUNDS restarts, a negotiated feature must be acknowledged on every restart"
        continue
    fi
    if [ -n "$TRACE_DIR" ]; then
        test_result_record PASS "processor=$t_name smp2p=$t_smp2p: $SMP2P_ROUNDS stop/start cycles under load, each raised the q6v5 ready interrupt and a traced inbound SMP2P bit, no wdog or fatal interrupt, SSR acknowledgements in $t_ack_rounds rounds"
    else
        test_result_record PASS "processor=$t_name smp2p=$t_smp2p: $SMP2P_ROUNDS stop/start cycles under load, each raised the q6v5 ready interrupt on the processor's SMP2P device and no wdog or fatal interrupt (SMP2P trace events unavailable)"
    fi
done
exec 3<&-

if [ "$QRTR_LOAD" -eq 1 ]; then
    : >"$LOAD_STOP"
    # shellcheck disable=SC2086 # One pid.
    wait_pids_bounded $((LOOKUP_TIMEOUT + 30)) "$RESULT_DIR/load.status" $LOAD_PIDS || true
    LOAD_PIDS=""
    load_sum=$(qrtr_presence_log_check "$RESULT_DIR/qrtr_load.log" 0 999999999)
    case $? in
        0) log_info "QRTR load client: $load_sum" ;;
        *)
            log_file_with_label "SMP2P-SSR-QRTR-LOAD" "$RESULT_DIR/qrtr_load.log.failures" 20
            test_result_record FAIL "The QRTR name service did not answer every lookup of the load client: $load_sum"
            ;;
    esac
fi
cpu_load_stop
log_info "[SMP2P-SSR-FINAL] remoteproc states: $(remoteproc_state_summary)"
if [ "$aborted" -eq 1 ]; then
    log_info "Stopped at the first failed cycle, evidence=$RESULT_DIR"
    test_result_finish FAIL
fi
test_result_finish
