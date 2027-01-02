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
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_diag.sh"

PEER_TARGET=""
PEER_MODE=stop-start
PEER_ROUNDS=3
PEER_FASTRPC=0
PEER_LOOKUP_WORKERS=auto
PEER_TAIL=5
PEER_TIMEOUT=60
PEER_BIN_DIR=/usr/bin
PEER_RES_SUFFIX=""
LOOKUP_TIMEOUT=5

# usage
# Print the CLI contract to stdout.
usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --target NAME             Remoteproc to restart, default: adsp when it can be restarted, else the first that can" \
        "  --mode stop-start|crash   Restart through the state control (default) or a debugfs crash report" \
        "  --rounds N                Restarts of the target, 1-50, default: $PEER_ROUNDS" \
        "  --fastrpc 0|1             1 also runs a FastRPC client on every running peer DSP with a FastRPC device node, default: $PEER_FASTRPC" \
        "  --lookup-workers N|auto   Concurrent QRTR lookup clients, 1-8; auto: one per 4 online CPUs, at least 2, default: $PEER_LOOKUP_WORKERS" \
        "  --tail SECONDS            Time the clients keep running after the target recovered, 0-60, default: $PEER_TAIL" \
        "  --timeout SECONDS         Deadline of each restart and recovery step, 1-600, default: $PEER_TIMEOUT" \
        "  --bin-dir DIR             Directory of fastrpc_test, default: $PEER_BIN_DIR" \
        "  --res-suffix NAME         Appends _NAME to the result name, .res file and evidence directory" \
        "  -h, --help"
}

# parse_args <arguments...>
# Apply the CLI options. Returns 2 for a missing value or an unknown option.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --target|--mode|--rounds|--fastrpc|--lookup-workers|--tail|--timeout|--bin-dir|--res-suffix)
                [ "$#" -ge 2 ] || return 2
                case "$1" in
                    --target) PEER_TARGET=$2 ;;
                    --mode) PEER_MODE=$2 ;;
                    --rounds) PEER_ROUNDS=$2 ;;
                    --fastrpc) PEER_FASTRPC=$2 ;;
                    --lookup-workers) PEER_LOOKUP_WORKERS=$2 ;;
                    --tail) PEER_TAIL=$2 ;;
                    --timeout) PEER_TIMEOUT=$2 ;;
                    --bin-dir) PEER_BIN_DIR=$2 ;;
                    --res-suffix) PEER_RES_SUFFIX=$2 ;;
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

TESTNAME="Remoteproc_SSR_Peer_Isolation_Validation"
suffix_valid=1
case "$PEER_RES_SUFFIX" in
    *[!A-Za-z0-9_-]*) suffix_valid=0 ;;
    ?*) TESTNAME="${TESTNAME}_$PEER_RES_SUFFIX" ;;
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
CLIENT_PIDS=""
STOP_FILE=""
# cleanup
# Stop the peer clients and the QRTR watch, then start the target again if
# this run left it stopped. Returns 1 when the target could not be started.
cleanup() {
    # A state write still blocked in the kernel is stopped before restoring.
    bounded_timeout_cancel || true
    if [ -n "$CLIENT_PIDS" ]; then
        [ -n "$STOP_FILE" ] && : >"$STOP_FILE"
        # shellcheck disable=SC2086 # Space-separated pid list.
        wait_pids_bounded $((PEER_TIMEOUT + 30)) "$RESULT_DIR/cleanup_clients.status" $CLIENT_PIDS || true
        CLIENT_PIDS=""
    fi
    qrtr_watch_stop
    [ -n "$OWNED_PATH" ] || return 0
    log_info "[SSR-PEER-CLEANUP] starting $OWNED_PATH again, state=$(get_remoteproc_state "$OWNED_PATH")"
    if remoteproc_restore_running "$OWNED_PATH" "$PEER_TIMEOUT" 1; then
        OWNED_PATH=""
        return 0
    fi
    log_fail "Could not return $OWNED_PATH to running, state=$(get_remoteproc_state "$OWNED_PATH")"
    return 1
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
# The QRTR client count follows the DUT's online CPUs unless the operator set it.
PEER_LOOKUP_SOURCE=cli
if [ "$PEER_LOOKUP_WORKERS" = auto ]; then
    PEER_ONLINE_CPUS=$(online_cpu_count)
    PEER_LOOKUP_WORKERS=$((PEER_ONLINE_CPUS / 4))
    [ "$PEER_LOOKUP_WORKERS" -ge 2 ] || PEER_LOOKUP_WORKERS=2
    [ "$PEER_LOOKUP_WORKERS" -le 8 ] || PEER_LOOKUP_WORKERS=8
    PEER_LOOKUP_SOURCE="auto: $PEER_ONLINE_CPUS online CPUs / 4, bounded 2-8"
fi
log_info "[SSR-PEER-POLICY] target=${PEER_TARGET:-auto} mode=$PEER_MODE rounds=$PEER_ROUNDS fastrpc=$PEER_FASTRPC lookup_workers=$PEER_LOOKUP_WORKERS ($PEER_LOOKUP_SOURCE) tail=${PEER_TAIL}s timeout=${PEER_TIMEOUT}s evidence=$RESULT_DIR"

case "$PEER_MODE" in
    stop-start|crash) ;;
    *) test_result_finish FAIL "--mode must be stop-start or crash" ;;
esac
case "$PEER_FASTRPC" in
    0|1) ;;
    *) test_result_finish FAIL "--fastrpc must be 0 or 1" ;;
esac
case "$PEER_TARGET" in
    *[!A-Za-z0-9_-]*) test_result_finish FAIL "--target accepts one remoteproc name" ;;
esac
is_decimal_in_range "$PEER_ROUNDS" 1 50 || test_result_finish FAIL "--rounds must be an integer from 1 to 50"
is_decimal_in_range "$PEER_LOOKUP_WORKERS" 1 8 || test_result_finish FAIL "--lookup-workers must be auto or an integer from 1 to 8"
is_decimal_in_range "$PEER_TAIL" 0 60 || test_result_finish FAIL "--tail must be an integer from 0 to 60"
is_decimal_in_range "$PEER_TIMEOUT" 1 600 || test_result_finish FAIL "--timeout must be an integer from 1 to 600"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr wc cut cmp readlink dmesg; then
    test_result_finish SKIP "$TESTNAME SKIP: peer isolation checks need image-provided awk, grep, sed, sort, tr, wc, cut, cmp, readlink and dmesg"
fi
isroot || test_result_finish SKIP "$TESTNAME SKIP: restarting a remote processor requires root"
if ! qrtr_runtime_present || ! command -v python3 >/dev/null 2>&1; then
    test_result_finish SKIP "$TESTNAME SKIP: the QRTR clients and the server watch need python3 and AF_QIPCRTR, and this image lacks one of them"
fi

list_remoteproc_instances "$RESULT_DIR/remoteproc_inventory.log" || true
log_file_with_label "SSR-PEER-REMOTEPROC" "$RESULT_DIR/remoteproc_inventory.log" 20
running=$(remoteproc_select_restartable "$PEER_TARGET" "$RESULT_DIR/targets.tsv" "$RESULT_DIR/not_selected.tsv")
select_rc=$?
# Every processor but modem is the target or a peer here.
# A processor that Linux booted and that does not run is a failed boot or
# recovery of the image: it FAILs, and the run goes on with those that run.
remoteproc_record_boot_failures "" "$RESULT_DIR/boot_failures.tsv" || true
if [ "$select_rc" -ne 0 ]; then
    if [ -s "$RESULT_DIR/not_selected.tsv" ]; then
        test_result_finish_skip_unless_failed "$TESTNAME SKIP: target $(awk -F '\t' '{ print $1, $2; exit }' "$RESULT_DIR/not_selected.tsv")$REMOTEPROC_BOOT_SCAN_NOTE"
    fi
    test_result_finish_skip_unless_failed "$TESTNAME SKIP: no remote processor is running with a writable state control, running=${running:-0}$REMOTEPROC_BOOT_SCAN_NOTE"
fi
# The ADSP serves audio, sensors and pmic_glink, the peer most other clients
# notice, so it is the default target, then the other qualifying processors
# and, without --target, the modem last.
CANDIDATES="$RESULT_DIR/target_candidates.tsv"
awk -F '\t' '$2 == "adsp"' "$RESULT_DIR/targets.tsv" >"$CANDIDATES"
awk -F '\t' '$2 != "adsp"' "$RESULT_DIR/targets.tsv" >>"$CANDIDATES"
if [ -z "$PEER_TARGET" ]; then
    remoteproc_select_restartable modem "$RESULT_DIR/modem_target.tsv" "$RESULT_DIR/modem_not_selected.tsv" >/dev/null 2>&1 &&
        cat "$RESULT_DIR/modem_target.tsv" >>"$CANDIDATES"
fi
target_row=$(head -n 1 "$CANDIDATES")
# With FastRPC clients, the first candidate that has a running peer with a
# FastRPC device node: shikra has no ADSP and its CDSP is the only FastRPC
# processor, so the LPAICP is restarted while the CDSP clients run; rb1 has
# no CDSP, so the modem is restarted while the ADSP clients run.
if [ "$PEER_FASTRPC" -eq 1 ] && [ -z "$PEER_TARGET" ]; then
    while IFS= read -r c_row; do
        c_name=$(printf '%s\n' "$c_row" | cut -f2)
        if c_peer=$(fastrpc_running_peer "$RESULT_DIR/remoteproc_inventory.log" "$c_name"); then
            [ "$c_row" = "$target_row" ] ||
                log_info "[SSR-PEER-SELECTION] target $c_name, the first candidate with a FastRPC peer ($c_peer)"
            target_row=$c_row
            break
        fi
    done <"$CANDIDATES"
fi
T_PATH=$(printf '%s\n' "$target_row" | cut -f1)
T_NAME=$(printf '%s\n' "$target_row" | cut -f2)
T_DEVICE=$(printf '%s\n' "$target_row" | cut -f3)
if [ "$PEER_MODE" = crash ] && ! remoteproc_crash_restartable "$T_PATH"; then
    test_result_finish_skip_unless_failed "$TESTNAME SKIP: crash recovery of $T_NAME is not usable, $REMOTEPROC_CRASH_POLICY; the suite never changes these policies"
fi

# Peers: every other running processor. They are never restarted.
PEERS="$RESULT_DIR/peers.tsv"
awk -F '|' -v t="$T_NAME" '$2 != "" && $2 != t && $4 == "running" { print $1 "\t" $2 }' \
    "$RESULT_DIR/remoteproc_inventory.log" >"$PEERS"
[ -s "$PEERS" ] || test_result_finish_skip_unless_failed "$TESTNAME SKIP: $T_NAME has no running peer processor whose clients could be checked"
PEER_NAMES=$(awk -F '\t' '{ printf "%s%s", sep, $2; sep = "," }' "$PEERS")
log_info "target=$T_NAME device=$T_DEVICE peers=$PEER_NAMES"

FASTRPC_PEERS="$RESULT_DIR/fastrpc_peers.tsv"
: >"$FASTRPC_PEERS"
if [ "$PEER_FASTRPC" -eq 1 ]; then
    [ -x "$PEER_BIN_DIR/fastrpc_test" ] ||
        test_result_finish FAIL "$TESTNAME FAIL: --fastrpc 1 needs $PEER_BIN_DIR/fastrpc_test, which both multimedia images ship (fastrpc-tests in packagegroup-qcom-test-pkgs)"
    while IFS="$(printf '\t')" read -r p_path p_name; do
        p_domain=$(name_to_domain "$p_name")
        [ -n "$p_domain" ] || continue
        if fastrpc_domain_endpoint_available "$p_domain"; then
            printf '%s\t%s\n' "$p_name" "$p_domain" >>"$FASTRPC_PEERS"
        else
            log_info "peer=$p_name has no FastRPC device node for domain $p_domain, it gets no FastRPC client"
        fi
    done <"$PEERS"
    [ -s "$FASTRPC_PEERS" ] ||
        test_result_finish_skip_unless_failed "$TESTNAME SKIP: no running peer of $T_NAME has a FastRPC device node (peers: $PEER_NAMES)"
    fastrpc_setup_runtime_layout
    # A peer that fails before any restart is not an isolation failure.
    while IFS="$(printf '\t')" read -r p_name p_domain; do
        if ! fastrpc_run_transaction "$PEER_BIN_DIR" "$PEER_TIMEOUT" "$RESULT_DIR/fastrpc_baseline_$p_name.log" \
            -d "$p_domain" -t linux -U 0; then
            log_file_with_label_escaped "SSR-PEER-FASTRPC" "$RESULT_DIR/fastrpc_baseline_$p_name.log" 80
            test_result_finish FAIL "$TESTNAME FAIL: the baseline FastRPC transaction on peer $p_name (domain $p_domain) failed before any restart, exit status $FASTRPC_TRANSACTION_RC"
        fi
        test_result_record PASS "Baseline FastRPC transaction on peer $p_name (domain $p_domain)"
    done <"$FASTRPC_PEERS"
fi

aborted=0
round=1
while [ "$round" -le "$PEER_ROUNDS" ] && [ "$aborted" -eq 0 ]; do
    r_dir="$RESULT_DIR/round-$round"
    mkdir -p "$r_dir"
    r_label="round=$round target=$T_NAME mode=$PEER_MODE"
    STOP_FILE="$r_dir/stop-clients"
    rm -f "$STOP_FILE"
    if ! qrtr_capture_topology "$r_dir/qrtr_topology_before.log" "$LOOKUP_TIMEOUT"; then
        test_result_record FAIL "$r_label: the QRTR name service could not be listed before the restart"
        aborted=1
        break
    fi
    awk 'NR > 1 && $1 ~ /^[0-9]+$/ { print $1, $2, $3, $4 }' "$r_dir/qrtr_topology_before.log" >"$r_dir/qrtr_rows_all.log"
    while IFS="$(printf '\t')" read -r p_path p_name; do
        remoteproc_rpmsg_channels "$p_path" >"$r_dir/rpmsg_before_$p_name.log" || : >"$r_dir/rpmsg_before_$p_name.log"
    done <"$PEERS"
    remoteproc_rpmsg_channels "$T_PATH" >"$r_dir/rpmsg_before_target.log" || : >"$r_dir/rpmsg_before_target.log"
    remoteproc_q6v5_irq_snapshot "$T_PATH" "$r_dir/irq_before.log" || true

    # Start every client together, then wait until each has completed one
    # operation, so that all of them overlap the restart.
    CLIENT_PIDS=""
    w=1
    while [ "$w" -le "$PEER_LOOKUP_WORKERS" ]; do
        qrtr_presence_loop "$r_dir/qrtr_rows_all.log" "$STOP_FILE" "$r_dir/qrtr_client$w.log" "$LOOKUP_TIMEOUT" &
        CLIENT_PIDS="$CLIENT_PIDS $!"
        w=$((w + 1))
    done
    while IFS="$(printf '\t')" read -r p_name p_domain; do
        fastrpc_transaction_loop "$PEER_BIN_DIR" "$STOP_FILE" "$r_dir/fastrpc_$p_name.log" "$r_dir/fastrpc_$p_name" \
            "$PEER_TIMEOUT" -d "$p_domain" -t linux -U 0 &
        CLIENT_PIDS="$CLIENT_PIDS $!"
    done <"$FASTRPC_PEERS"
    r_ready_deadline=$(($(get_monotonic_seconds) + PEER_TIMEOUT + 10))
    while :; do
        r_waiting=""
        for r_log in "$r_dir"/qrtr_client*.log; do
            [ -s "$r_log" ] || r_waiting="$r_waiting ${r_log##*/}"
        done
        while IFS="$(printf '\t')" read -r p_name p_domain; do
            [ -s "$r_dir/fastrpc_$p_name.log" ] || r_waiting="$r_waiting fastrpc_$p_name"
        done <"$FASTRPC_PEERS"
        [ -n "$r_waiting" ] || break
        [ "$(get_monotonic_seconds)" -lt "$r_ready_deadline" ] || break
        sleep 0.2 2>/dev/null || sleep 1
    done
    if [ -n "$r_waiting" ]; then
        test_result_record FAIL "$r_label: these clients completed no operation within $((PEER_TIMEOUT + 10))s before the restart:$r_waiting"
        aborted=1
        break
    fi

    if ! qrtr_watch_start "$r_dir/qrtr_events.log" $((PEER_TIMEOUT * 3 + PEER_TAIL + 30)) "$LOOKUP_TIMEOUT"; then
        test_result_record FAIL "$r_label: the QRTR watch could not start, see $r_dir/qrtr_events.log.err"
        aborted=1
        break
    fi
    r_mark=$(kernel_log_mark) || test_result_finish FAIL "$TESTNAME FAIL: the kernel log is unavailable"
    r_from=$(get_monotonic_ms)
    OWNED_PATH=$T_PATH
    remoteproc_restart "$T_PATH" "$PEER_MODE" "$PEER_TIMEOUT" "$r_dir" >"$r_dir/restart.log" 2>&1
    r_rc=$?
    log_file_with_label_escaped "SSR-PEER-RESTART" "$r_dir/restart.log" 40
    r_problems=""
    if [ "$r_rc" -ne 0 ]; then
        r_problems=" target-restart-failed-at-${REMOTEPROC_RESTART_STEP:-unknown}-state-$(get_remoteproc_state "$T_PATH")"
        aborted=1
    else
        OWNED_PATH=""
    fi
    r_up=$REMOTEPROC_RESTART_UP_REQUEST_MS
    r_node=$(qrtr_watch_event_nodes "$r_dir/qrtr_events.log" del | tr '\n' ' ')
    r_node=${r_node% }
    case "$r_node" in
        *' '*)
            r_problems="$r_problems servers-of-several-qrtr-nodes-deleted-($r_node)"
            r_node=""
            ;;
    esac
    if [ "$aborted" -eq 0 ] && [ -n "$r_node" ]; then
        qrtr_topology_node_rows "$r_dir/qrtr_topology_before.log" "$r_node" >"$r_dir/target_rows.log" || : >"$r_dir/target_rows.log"
        if ! r_qrtr=$(qrtr_watch_wait_rows_back "$r_dir/qrtr_events.log" "$r_dir/target_rows.log" "$r_node" "$r_up" "$PEER_TIMEOUT"); then
            r_qrtr=-
            log_file_with_label "SSR-PEER-QRTR-NOT-BACK" "$r_dir/target_rows.log.pending" 20
            r_problems="$r_problems target-qrtr-servers-not-back"
        fi
    fi
    if [ "$aborted" -eq 0 ] && [ -s "$r_dir/rpmsg_before_target.log" ] &&
       ! remoteproc_wait_rpmsg_channels "$T_PATH" "$r_dir/rpmsg_before_target.log" "$PEER_TIMEOUT" "$r_dir/rpmsg_after_target.log"; then
        r_problems="$r_problems target-rpmsg-channels-not-back"
    fi
    r_to=$(get_monotonic_ms)
    [ "$PEER_TAIL" -gt 0 ] && sleep "$PEER_TAIL"
    : >"$STOP_FILE"
    # shellcheck disable=SC2086 # Space-separated pid list.
    if ! wait_pids_bounded $((PEER_TIMEOUT + 30)) "$r_dir/clients.status" $CLIENT_PIDS; then
        r_problems="$r_problems clients-did-not-stop"
    fi
    CLIENT_PIDS=""
    qrtr_watch_stop
    kernel_log_since "$r_mark" "$r_dir/kernel.log" || : >"$r_dir/kernel.log"

    # Every client of the peers kept working through the restart window.
    r_clients=""
    for r_log in "$r_dir"/qrtr_client*.log; do
        r_sum=$(qrtr_presence_log_check "$r_log" "$r_from" "$r_to" "$r_node")
        r_check=$?
        r_clients="$r_clients ${r_log##*/}:{$r_sum}"
        if [ "$r_check" -ne 0 ]; then
            log_file_with_label "SSR-PEER-QRTR-CLIENT" "$r_log.failures" 20
            r_problems="$r_problems ${r_log##*/}-failed"
        elif [ "$(system_resource_field "$r_sum" in_window)" -lt 1 ]; then
            r_problems="$r_problems ${r_log##*/}-did-not-overlap-the-restart"
        fi
    done
    while IFS="$(printf '\t')" read -r p_name p_domain; do
        r_sum=$(fastrpc_loop_log_check "$r_dir/fastrpc_$p_name.log" "$r_from" "$r_to")
        r_check=$?
        r_clients="$r_clients fastrpc_$p_name:{$r_sum}"
        if [ "$r_check" -ne 0 ]; then
            while read -r f_begin f_end f_result f_rc f_log; do
                log_info "[SSR-PEER-FASTRPC] peer=$p_name result=$f_result exit=$f_rc begin_ms=$f_begin end_ms=$f_end log=$f_log"
                log_file_with_label_escaped "SSR-PEER-FASTRPC" "$f_log" 40
            done <"$r_dir/fastrpc_$p_name.log.failures"
            r_problems="$r_problems fastrpc-client-on-$p_name-failed"
        elif [ "$(system_resource_field "$r_sum" in_window)" -lt 1 ]; then
            r_problems="$r_problems fastrpc-client-on-$p_name-did-not-overlap-the-restart"
        fi
    done <"$FASTRPC_PEERS"

    # The peers themselves were untouched.
    while IFS="$(printf '\t')" read -r p_path p_name; do
        p_state=$(get_remoteproc_state "$p_path")
        [ "$p_state" = running ] || r_problems="$r_problems peer-$p_name-is-$p_state"
        remoteproc_rpmsg_channels "$p_path" >"$r_dir/rpmsg_after_$p_name.log" || : >"$r_dir/rpmsg_after_$p_name.log"
        cmp -s "$r_dir/rpmsg_before_$p_name.log" "$r_dir/rpmsg_after_$p_name.log" ||
            r_problems="$r_problems peer-$p_name-rpmsg-channels-changed"
        if grep -E "handling crash #[0-9]+ in $p_name\$|stopped remote processor $p_name\$" "$r_dir/kernel.log" >/dev/null; then
            r_problems="$r_problems peer-$p_name-restarted"
        fi
    done <"$PEERS"
    if remoteproc_restart_problems "$r_dir/kernel.log" "$T_NAME" "$PEER_MODE" "$r_dir/irq_before.log"; then
        :
    else
        [ "$r_rc" -eq 0 ] && r_problems="$r_problems $REMOTEPROC_RESTART_PROBLEMS"
        # A fault in a peer's driver is caught by the same scan. After a
        # failed restart only that fault is reported, with its first line.
        if [ "$r_rc" -ne 0 ]; then
            REMOTEPROC_RESTART_EVIDENCE=""
            if [ -s "$r_dir/kernel.log.faults" ]; then
                r_problems="$r_problems kernel-fault"
                REMOTEPROC_RESTART_EVIDENCE="rule=kernel-fault: $(sed -n '1{s/\r$//;s/<LAVA_/< LAVA_/g;p;}' "$r_dir/kernel.log.faults")"
            fi
        fi
    fi
    r_detail="target_node=${r_node:-none} restart_ms=$REMOTEPROC_RESTART_MS qrtr_back_ms=${r_qrtr:--} window_ms=$((r_to - r_from)) clients:$r_clients"
    if [ -n "$r_problems" ]; then
        log_file_with_label_escaped "SSR-PEER-KERNEL" "$r_dir/kernel.log.processor" 40
        log_file_with_label_escaped "SSR-PEER-SYSMON" "$r_dir/kernel.log.sysmon" 20
        log_file_with_label_escaped "SSR-PEER-STOP" "$r_dir/kernel.log.stop" 20
        log_file_with_label_escaped "SSR-PEER-FAULT" "$r_dir/kernel.log.faults" 60
        test_result_record FAIL "$r_label:$r_problems, $r_detail${REMOTEPROC_RESTART_EVIDENCE:+ first evidence: $REMOTEPROC_RESTART_EVIDENCE} artifact=$r_dir"
        aborted=1
        break
    fi
    test_result_record PASS "$r_label: $T_NAME recovered while every client of $PEER_NAMES kept working, $r_detail"
    round=$((round + 1))
done

log_info "[SSR-PEER-FINAL] remoteproc states: $(remoteproc_state_summary)"
if [ "$aborted" -eq 1 ]; then
    log_info "Stopped at the first failed round, evidence=$RESULT_DIR"
    test_result_finish FAIL
fi
test_result_finish
