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

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_qrtr.sh"

TESTNAME="Remoteproc_SSR_Notification_Validation"

SSR_NOTIFY_EXERCISE="${SSR_NOTIFY_EXERCISE:-0}"
SSR_NOTIFY_PROCESSORS="${SSR_NOTIFY_PROCESSORS:-}"
SSR_NOTIFY_ROUNDS="${SSR_NOTIFY_ROUNDS:-1}"
SSR_NOTIFY_TIMEOUT="${SSR_NOTIFY_TIMEOUT:-60}"
SSR_NOTIFY_LOOKUP_TIMEOUT="${SSR_NOTIFY_LOOKUP_TIMEOUT:-5}"
SSR_NOTIFY_RES_SUFFIX="${SSR_NOTIFY_RES_SUFFIX:-}"
SSCTL_SERVICE=43
SYSMON_SOURCE=qcom_sysmon.c
SYSMON_ERRORS='failed to send sysmon event|timeout waiting for sysmon ack|unexpected response to sysmon|send sysmon shutdown request failed|timeout waiting for shutdown ack|failed to send shutdown request|timeout waiting for shutdown response|shutdown request rejected|failed to send subsystem event|timeout waiting for subsystem event response|subsystem event rejected|timeout waiting for ssctl service|failed to allocate QMI txn'
SSR_FAULT_REGEX='sysmon|remoteproc|q6v5|qrtr|glink|smp2p'

# usage
# Prints the CLI contract to stdout. No side effects.
usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --exercise 0|1      1 stops and starts the selected processors, default: 0 (read-only discovery)" \
        "  --processors LIST   Comma-separated remoteproc names, default: every eligible processor except modem" \
        "  --rounds N          Stop/start cycles per processor, 1-100, default: 1" \
        "  --timeout SECONDS   Stop, start and QRTR re-registration deadline, 1-600, default: 60" \
        "  --res-suffix NAME   Appends _NAME to the result name, .res file and evidence directory" \
        "  -h, --help" \
        "CLI options override the SSR_NOTIFY_* environment variables."
}

# parse_args <arguments...>
# Applies CLI values to suite globals. Returns 2 for a missing or unknown
# argument, with the reason in PARSE_ERROR.
parse_args() {
    PARSE_ERROR=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --exercise|--processors|--rounds|--timeout|--res-suffix)
                [ "$#" -ge 2 ] || {
                    PARSE_ERROR="$1 needs a value"
                    return 2
                }
                case "$1" in
                    --exercise) SSR_NOTIFY_EXERCISE="$2" ;;
                    --processors) SSR_NOTIFY_PROCESSORS="$2" ;;
                    --rounds) SSR_NOTIFY_ROUNDS="$2" ;;
                    --timeout) SSR_NOTIFY_TIMEOUT="$2" ;;
                    --res-suffix) SSR_NOTIFY_RES_SUFFIX="$2" ;;
                esac
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                PARSE_ERROR="Unknown argument: $1"
                return 2
                ;;
        esac
    done
}

# A bad argument is reported through the result file, so LAVA records the
# testcase. The result name keeps a --res-suffix parsed before the error.
parse_rc=0
parse_args "$@" || parse_rc=$?

# A per-processor YAML names its own result, so several variants can run in
# one LAVA job without overwriting each other's .res file or evidence.
res_suffix_valid=1
case "$SSR_NOTIFY_RES_SUFFIX" in
    *[!A-Za-z0-9_-]*) res_suffix_valid=0 ;;
    ?*) TESTNAME="${TESTNAME}_$SSR_NOTIFY_RES_SUFFIX" ;;
esac
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
if [ "$parse_rc" -ne 0 ]; then
    usage >&2
    test_result_finish FAIL "$TESTNAME FAIL: $PARSE_ERROR, see --help"
fi
[ "$res_suffix_valid" -eq 1 ] ||
    test_result_finish FAIL "--res-suffix accepts letters, digits, _ and - only"
RESULT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory"

OWNED_PATH=""
DYNDBG_SAVED="$RESULT_DIR/dynamic_debug_sites.log"
DYNDBG_ENABLED=0
# 1 when qcom_sysmon debug messages confirm each accepted event, 0 when the
# kernel has no dynamic debug and only sysmon errors and SMP2P evidence remain.
SYSMON_DEBUG=1
FINAL_STATES_PENDING=0

# cleanup
# Starts the processor this run stopped and restores the dynamic debug flags
# it changed, logging each action and, after a stop/start, the final state of
# every processor. Returns 1 when either could not be restored.
cleanup() {
    cleanup_rc=0
    if [ -n "$OWNED_PATH" ]; then
        log_info "[SSR-NOTIFY-CLEANUP] starting $OWNED_PATH again, state=$(get_remoteproc_state "$OWNED_PATH")"
        if remoteproc_restore_running "$OWNED_PATH" "$SSR_NOTIFY_TIMEOUT" 1; then
            OWNED_PATH=""
        else
            log_fail "Could not return $OWNED_PATH to running, state=$(get_remoteproc_state "$OWNED_PATH")"
            cleanup_rc=1
        fi
    fi
    if [ "$DYNDBG_ENABLED" -eq 1 ]; then
        if kernel_dynamic_debug_restore "$SYSMON_SOURCE" "$DYNDBG_SAVED"; then
            DYNDBG_ENABLED=0
            log_info "[SSR-NOTIFY-CLEANUP] dynamic debug of $SYSMON_SOURCE restored, sites_switched_off=$(awk '$2 == "_"' "$DYNDBG_SAVED" | wc -l | tr -d ' ')"
        else
            log_fail "Could not restore the dynamic debug flags of $SYSMON_SOURCE"
            cleanup_rc=1
        fi
    fi
    if [ "$FINAL_STATES_PENDING" -eq 1 ]; then
        FINAL_STATES_PENDING=0
        log_info "[SSR-NOTIFY-FINAL] remoteproc states: $(remoteproc_state_summary)"
    fi
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
log_info "[SSR-NOTIFY-POLICY] exercise=$SSR_NOTIFY_EXERCISE rounds=$SSR_NOTIFY_ROUNDS timeout=${SSR_NOTIFY_TIMEOUT}s processors=${SSR_NOTIFY_PROCESSORS:-auto} evidence=$RESULT_DIR"

case "$SSR_NOTIFY_EXERCISE" in
    0|1) ;;
    *) test_result_finish FAIL "--exercise must be 0 or 1" ;;
esac
is_decimal_in_range "$SSR_NOTIFY_ROUNDS" 1 100 || test_result_finish FAIL "--rounds must be an integer from 1 to 100"
is_decimal_in_range "$SSR_NOTIFY_TIMEOUT" 1 600 || test_result_finish FAIL "--timeout must be an integer from 1 to 600"
case "$SSR_NOTIFY_PROCESSORS" in
    *[!A-Za-z0-9_,-]*) test_result_finish FAIL "--processors accepts comma-separated remoteproc names only" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr wc readlink dmesg; then
    test_result_finish SKIP "$TESTNAME SKIP: SSR notification evidence needs image-provided awk, grep, sed, sort, tr, wc, readlink and dmesg"
fi

INVENTORY="$RESULT_DIR/remoteproc_inventory.log"
: >"$INVENTORY"
list_remoteproc_instances "$INVENTORY" || true
TARGETS="$RESULT_DIR/targets.tsv"
: >"$TARGETS"
# Why each listed processor was not selected, for the SKIP reason of a
# processor named with --processors.
REJECTED="$RESULT_DIR/not_selected.tsv"
: >"$REJECTED"
running_count=0
while IFS='|' read -r rp_path rp_name rp_firmware rp_state; do
    [ -n "$rp_name" ] || continue
    rp_device=$(remoteproc_parent_device "$rp_path" 2>/dev/null || printf 'unknown')
    log_info "[SSR-NOTIFY-REMOTEPROC] path=$rp_path name=$rp_name device=$rp_device state=$rp_state firmware=$rp_firmware"
    [ "$rp_state" = running ] && running_count=$((running_count + 1))
    if ! remoteproc_name_selected "$SSR_NOTIFY_PROCESSORS" "$rp_name"; then
        if [ -z "$SSR_NOTIFY_PROCESSORS" ]; then
            log_info "[SSR-NOTIFY-SELECTION] processor=$rp_name selected=no reason=modem-needs-explicit-processors"
        else
            log_info "[SSR-NOTIFY-SELECTION] processor=$rp_name selected=no reason=not-in-processors"
        fi
        continue
    fi
    rp_reason=""
    if [ "$rp_state" != running ]; then
        rp_slug="state-$rp_state"
        rp_reason="is $rp_state, not running; the suite stops and starts only processors that Linux booted and that run now"
    elif [ ! -w "$rp_path/state" ]; then
        rp_slug=state-not-writable
        rp_reason="has no writable state control at $rp_path/state"
    elif [ "$rp_device" = unknown ]; then
        rp_slug=no-parent-device
        rp_reason="has no parent device, so its sysmon messages cannot be attributed"
    fi
    if [ -n "$rp_reason" ]; then
        log_info "[SSR-NOTIFY-SELECTION] processor=$rp_name selected=no reason=$rp_slug"
        printf '%s\t%s\n' "$rp_name" "$rp_reason" >>"$REJECTED"
        continue
    fi
    printf '%s\t%s\t%s\n' "$rp_path" "$rp_name" "$rp_device" >>"$TARGETS"
done <"$INVENTORY"

UNAVAILABLE="$RESULT_DIR/requested_unavailable.log"
: >"$UNAVAILABLE"
if [ -n "$SSR_NOTIFY_PROCESSORS" ]; then
    rp_all=$(awk -F '|' '$2 != "" { printf "%s%s", sep, $2; sep = "," }' "$INVENTORY")
    for requested in $(printf '%s\n' "$SSR_NOTIFY_PROCESSORS" | tr ',' ' '); do
        awk -F '\t' -v n="$requested" '$2 == n { found = 1 } END { exit !found }' "$TARGETS" && continue
        rp_reason=$(awk -F '\t' -v n="$requested" '$1 == n { print $2; exit }' "$REJECTED")
        [ -n "$rp_reason" ] ||
            rp_reason="is not a remoteproc on this target (remoteprocs: ${rp_all:-none})"
        printf 'Requested processor %s %s\n' "$requested" "$rp_reason" >>"$UNAVAILABLE"
    done
fi
if [ ! -s "$TARGETS" ]; then
    if [ -s "$UNAVAILABLE" ]; then
        test_result_finish SKIP "$TESTNAME SKIP: $(awk '{ printf "%s%s", sep, $0; sep = "; " }' "$UNAVAILABLE")"
    fi
    test_result_finish SKIP "$TESTNAME SKIP: no selected remote processor is running with a writable state control"
fi
while IFS= read -r unavailable; do
    test_result_record SKIP "$unavailable"
done <"$UNAVAILABLE"
if [ "$running_count" -lt 2 ]; then
    test_result_finish SKIP "$TESTNAME SKIP: SSR peer notifications need at least two running remote processors, running=$running_count"
fi
test_result_record PASS "SSR targets: $(awk -F '\t' '{ printf "%s%s", sep, $2; sep = "," }' "$TARGETS"), running processors: $running_count"

if [ "$SSR_NOTIFY_EXERCISE" -ne 1 ]; then
    log_info "Exercise disabled; run with --exercise 1 in an isolated fresh-boot job to stop and start the processors"
    test_result_finish
fi
if ! isroot; then
    test_result_finish SKIP "$TESTNAME SKIP: stopping a remote processor requires root"
fi
if ! qrtr_runtime_present; then
    test_result_finish SKIP "$TESTNAME SKIP: QRTR is not present, so SSCTL peers cannot be identified"
fi
TOPOLOGY0="$RESULT_DIR/qrtr_topology_initial.log"
if ! qrtr_capture_topology "$TOPOLOGY0" "$SSR_NOTIFY_LOOKUP_TIMEOUT"; then
    test_result_finish SKIP "$TESTNAME SKIP: the QRTR name service could not be listed, artifact=$TOPOLOGY0"
fi

kernel_dynamic_debug_enable "$SYSMON_SOURCE" "$DYNDBG_SAVED"
dyndbg_rc=$?
case "$dyndbg_rc" in
    0)
        DYNDBG_ENABLED=1
        log_info "[SSR-NOTIFY-DYNDBG] source=$SYSMON_SOURCE sites=$(wc -l <"$DYNDBG_SAVED" | tr -d ' ')"
        ;;
    2)
        # Every failed sysmon request or event is logged as an error, and a
        # shutdown acknowledged through SSCTL skips the SMP2P stop request,
        # so both remain checkable. Only the per-peer acceptance count needs
        # the debug messages.
        # A peer whose sysmon has no SSCTL v2 server and no rpmsg endpoint
        # skips the event silently, so acceptance stays unverified.
        SYSMON_DEBUG=0
        dyndbg_config=$(kernel_config_state CONFIG_DYNAMIC_DEBUG 2>/dev/null || printf 'unknown')
        if dyndbg_control=$(kernel_dynamic_debug_control); then
            DYNDBG_MISSING="$dyndbg_control lists no $SYSMON_SOURCE site (CONFIG_DYNAMIC_DEBUG=$dyndbg_config; qcom_sysmon is not loaded or was built without dynamic debug)"
        else
            DYNDBG_MISSING="no writable dynamic debug control file (/proc/dynamic_debug/control or <debugfs>/dynamic_debug/control), CONFIG_DYNAMIC_DEBUG=$dyndbg_config"
        fi
        log_warn "Dynamic debug for $SYSMON_SOURCE is unavailable: $DYNDBG_MISSING. Peer event acceptance is not verified, the shutdown acknowledgement is checked through the SMP2P stop interrupt and every sysmon error still fails"
        test_result_record SKIP "Peer event acceptance not verified: $DYNDBG_MISSING, so a peer that silently drops the SSR events is not detected; use a kernel with CONFIG_DYNAMIC_DEBUG for full peer coverage"
        ;;
    *)
        test_result_finish FAIL "$TESTNAME FAIL: could not enable dynamic debug for $SYSMON_SOURCE"
        ;;
esac

# topology_has_rows <topology-file> <rows-file> <node>
# Returns 0 when <topology-file> lists every "service version instance" row
# of <rows-file> on <node>.
topology_has_rows() {
    qrtr_topology_node_rows "$1" "$3" >"$1.node" || return 1
    ! grep -vxF -f "$1.node" "$2" >/dev/null
}

# wait_node_restored <rows-file> <node> <round-dir> <start-ms>
# Polls the QRTR topology until every server <node> hosted before the stop
# is registered again or the deadline passes. Returns 0 when restored.
wait_node_restored() {
    while :; do
        if qrtr_capture_topology "$3/qrtr_topology_restarted.log" "$SSR_NOTIFY_LOOKUP_TIMEOUT" &&
           topology_has_rows "$3/qrtr_topology_restarted.log" "$1" "$2"; then
            return 0
        fi
        [ $(($(get_monotonic_ms) - $4)) -lt $((SSR_NOTIFY_TIMEOUT * 1000)) ] || return 1
        sleep 1
    done
}

# replay_round_evidence <round-dir> <name> <device>
# Replays the evidence of a failed round, each line once: the per-peer
# accepted event counts, the QRTR servers missing while the processor was
# stopped or after it restarted, the kernel lines of the processor, its
# device and sysmon, and the kernel fault blocks.
replay_round_evidence() {
    log_file_with_label "SSR-NOTIFY-PEERS" "$1/peer_accepted.log" 20
    log_file_with_label "SSR-NOTIFY-QRTR-MISSING" "$1/peer_missing_rows.log" 20
    log_file_with_label "SSR-NOTIFY-QRTR-NOT-RESTORED" "$1/target_missing_rows.log" 20
    kernel_log_select_lines "$1/kernel.log" "remoteproc|$2|$3|sysmon|ssctl|$SYSMON_ERRORS" \
        "$1/fault_blocks.log" >"$1/processor_kernel.log" || true
    log_file_with_label "SSR-NOTIFY-KERNEL" "$1/processor_kernel.log" 40
    log_file_with_label "SSR-NOTIFY-FAULT" "$1/fault_blocks.log" 40
}

# check_round <path> <name> <device> <round> <round-dir>
# Stops and starts one processor and checks the sysmon notifications and the
# SMP2P handshakes. Records one PASS or FAIL line naming the processor, its
# QRTR node, the SSCTL peers, the stop and total time in milliseconds and the
# SMP2P interrupt deltas. Returns 0 when every check passed, otherwise 1.
check_round() {
    cr_path="$1"
    cr_name="$2"
    cr_device="$3"
    cr_dir="$5"
    cr_label="processor=$cr_name round=$4"
    mkdir -p "$cr_dir" || {
        test_result_record FAIL "$cr_label: cannot create the round evidence directory $cr_dir"
        return 1
    }

    if ! qrtr_capture_topology "$cr_dir/qrtr_topology_before.log" "$SSR_NOTIFY_LOOKUP_TIMEOUT"; then
        test_result_record FAIL "$cr_label: the QRTR name service could not be listed"
        return 1
    fi
    # Every q6v5 processor has its own ready, handover and stop interrupts,
    # told apart by the SMP2P device name. A wdog or fatal interrupt on any
    # processor is a failure.
    cr_smp2p=$(remoteproc_smp2p_device "$cr_path" 2>/dev/null) || cr_smp2p=""
    for cr_action in wdog fatal ready handover stop; do
        case "$cr_action" in
            wdog|fatal) cr_chip="" ;;
            *) cr_chip=$cr_smp2p ;;
        esac
        cr_count=$(interrupt_action_total "q6v5 $cr_action" "$cr_chip" 2>/dev/null || printf 'none')
        printf '%s %s %s\n' "$cr_action" "$cr_count" "$cr_chip" >>"$cr_dir/irq_before.log"
    done
    cr_mark=$(kernel_log_mark) || {
        test_result_record FAIL "$cr_label: kernel log is unavailable"
        return 1
    }

    cr_start=$(get_monotonic_ms)
    OWNED_PATH="$cr_path"
    if ! stop_remoteproc "$cr_path" "$SSR_NOTIFY_TIMEOUT" 1 >"$cr_dir/stop.log" 2>&1; then
        kernel_log_since "$cr_mark" "$cr_dir/kernel.log" || : >"$cr_dir/kernel.log"
        log_file_with_label "SSR-NOTIFY-STOP" "$cr_dir/stop.log" 20
        replay_round_evidence "$cr_dir" "$cr_name" "$cr_device"
        test_result_record FAIL "$cr_label: stop did not reach offline within ${SSR_NOTIFY_TIMEOUT}s, device=$cr_device state=$(get_remoteproc_state "$cr_path") artifact=$cr_dir"
        return 1
    fi
    cr_stop_ms=$(($(get_monotonic_ms) - cr_start))
    qrtr_capture_topology "$cr_dir/qrtr_topology_stopped.log" "$SSR_NOTIFY_LOOKUP_TIMEOUT" ||
        : >"$cr_dir/qrtr_topology_stopped.log"
    cr_nodes=$(qrtr_topology_vanished_nodes "$cr_dir/qrtr_topology_before.log" \
        "$cr_dir/qrtr_topology_stopped.log" | tr '\n' ' ')
    cr_nodes=${cr_nodes% }
    cr_node=""
    case "$cr_nodes" in
        '') ;;
        *' '*) ;;
        *) cr_node="$cr_nodes" ;;
    esac

    if ! start_remoteproc "$cr_path" "$SSR_NOTIFY_TIMEOUT" 1 >"$cr_dir/start.log" 2>&1; then
        kernel_log_since "$cr_mark" "$cr_dir/kernel.log" || : >"$cr_dir/kernel.log"
        log_file_with_label "SSR-NOTIFY-START" "$cr_dir/start.log" 20
        replay_round_evidence "$cr_dir" "$cr_name" "$cr_device"
        test_result_record FAIL "$cr_label: start did not reach running within ${SSR_NOTIFY_TIMEOUT}s, device=$cr_device qrtr_node=${cr_node:-none} stop_ms=$cr_stop_ms state=$(get_remoteproc_state "$cr_path") artifact=$cr_dir"
        return 1
    fi
    OWNED_PATH=""
    cr_restored=1
    if [ -n "$cr_node" ]; then
        qrtr_topology_node_rows "$cr_dir/qrtr_topology_before.log" "$cr_node" >"$cr_dir/target_rows.log"
        wait_node_restored "$cr_dir/target_rows.log" "$cr_node" "$cr_dir" "$cr_start" || cr_restored=0
    fi
    cr_elapsed=$(($(get_monotonic_ms) - cr_start))
    kernel_log_since "$cr_mark" "$cr_dir/kernel.log" || : >"$cr_dir/kernel.log"
    qrtr_capture_topology "$cr_dir/qrtr_topology_after.log" "$SSR_NOTIFY_LOOKUP_TIMEOUT" ||
        : >"$cr_dir/qrtr_topology_after.log"

    cr_problems=""
    case "$cr_nodes" in
        *' '*) cr_problems="$cr_problems several-qrtr-nodes-vanished-($cr_nodes)" ;;
    esac
    if [ "$cr_restored" -ne 1 ]; then
        cr_problems="$cr_problems qrtr-node-$cr_node-not-restored"
        qrtr_topology_node_rows "$cr_dir/qrtr_topology_after.log" "$cr_node" >"$cr_dir/target_rows_after.log" || true
        grep -vxF -f "$cr_dir/target_rows_after.log" "$cr_dir/target_rows.log" >"$cr_dir/target_missing_rows.log" || true
    fi
    # Peers keep their servers while the target restarts.
    qrtr_topology_missing_rows "$cr_dir/qrtr_topology_before.log" \
        "$cr_dir/qrtr_topology_stopped.log" "$cr_node" >"$cr_dir/peer_missing_rows.log" || true
    [ -s "$cr_dir/peer_missing_rows.log" ] && cr_problems="$cr_problems peer-qrtr-servers-lost"

    # The target acknowledges the SSCTL shutdown request, and every running
    # peer with an SSCTL v2 server accepts the before/after shutdown and
    # before/after powerup events.
    cr_target_ssctl=0
    if [ -n "$cr_node" ] && awk -v s="$SSCTL_SERVICE" -v n="$cr_node" \
        'NR > 1 && $1 == s && $2 == 2 && $4 == n { found = 1 } END { exit !found }' \
        "$cr_dir/qrtr_topology_before.log"; then
        cr_target_ssctl=1
    fi
    awk -v s="$SSCTL_SERVICE" -v n="$cr_node" \
        'NR > 1 && $1 == s && $2 == 2 && $3 != 0 && $4 != n { print $4 }' \
        "$cr_dir/qrtr_topology_before.log" | sort -un >"$cr_dir/ssctl_peer_nodes.log"
    cr_peers=$(wc -l <"$cr_dir/ssctl_peer_nodes.log" | tr -d ' ')
    cr_peer_nodes=$(awk '{ printf "%s%s", sep, $1; sep = "," }' "$cr_dir/ssctl_peer_nodes.log")
    kernel_log_device_message_counts "$cr_dir/kernel.log" "subsystem event accepted" |
        awk -v t="$cr_device" '$1 != t' >"$cr_dir/peer_accepted.log"
    cr_acked=$(kernel_log_device_message_counts "$cr_dir/kernel.log" "shutdown request completed" |
        awk -v t="$cr_device" '$1 == t { print $2 }')
    cr_acked=${cr_acked:-0}
    cr_accepting=$(wc -l <"$cr_dir/peer_accepted.log" | tr -d ' ')
    if [ "$SYSMON_DEBUG" -eq 1 ]; then
        if [ "$cr_target_ssctl" -eq 1 ] && [ "$cr_acked" -ne 1 ]; then
            cr_problems="$cr_problems shutdown-ack-count-$cr_acked"
        fi
        if [ "$cr_accepting" -ne "$cr_peers" ]; then
            cr_problems="$cr_problems peers-accepting-$cr_accepting-of-$cr_peers"
        fi
        if awk '$2 != 4 { bad = 1 } END { exit !bad }' "$cr_dir/peer_accepted.log"; then
            cr_problems="$cr_problems peer-event-count-not-4"
        fi
    fi
    if grep -E "$SYSMON_ERRORS" "$cr_dir/kernel.log" >/dev/null; then
        cr_problems="$cr_problems sysmon-errors"
    fi
    if ! grep -q "remote processor $cr_name is now up" "$cr_dir/kernel.log"; then
        cr_problems="$cr_problems no-boot-log"
    fi
    kernel_log_filter_faults "$cr_dir/kernel.log" "$SSR_FAULT_REGEX" >"$cr_dir/fault_blocks.log" || true
    [ -s "$cr_dir/fault_blocks.log" ] && cr_problems="$cr_problems kernel-fault"

    # SMP2P handshakes: a stop acknowledged through SSCTL skips the stop
    # request (qcom_q6v5_request_stop), a boot raises ready at least once, and
    # nothing raises wdog or fatal. Without sysmon debug messages, a target
    # with an SSCTL v2 server must show its acknowledgement through an
    # unchanged stop interrupt.
    cr_irq=" smp2p=${cr_smp2p:-unattributed}"
    cr_stop_delta=none
    while read -r cr_action cr_before cr_chip; do
        [ "$cr_before" != none ] || continue
        cr_after=$(interrupt_action_total "q6v5 $cr_action" "$cr_chip" 2>/dev/null || printf '0')
        cr_delta=$((cr_after - cr_before))
        cr_irq="$cr_irq ${cr_action}_delta=$cr_delta"
        case "$cr_action" in
            wdog|fatal) [ "$cr_delta" -eq 0 ] || cr_problems="$cr_problems unexpected-$cr_action-irq" ;;
            ready) [ "$cr_delta" -ge 1 ] || cr_problems="$cr_problems no-ready-irq" ;;
            stop)
                cr_stop_delta=$cr_delta
                if [ "$cr_acked" -eq 1 ] && [ "$cr_delta" -ne 0 ]; then
                    cr_problems="$cr_problems stop-irq-after-ssctl-ack"
                fi
                ;;
        esac
    done <"$cr_dir/irq_before.log"
    if [ "$SYSMON_DEBUG" -eq 0 ] && [ "$cr_target_ssctl" -eq 1 ]; then
        case "$cr_stop_delta" in
            0) cr_acked=1 ;;
            none) cr_acked=unverified ;;
            *) cr_problems="$cr_problems shutdown-not-acked-stop-irq-delta-$cr_stop_delta" ;;
        esac
    fi

    cr_detail="device=$cr_device qrtr_node=${cr_node:-none} target_ssctl_v2=$cr_target_ssctl ssctl_peer_nodes=${cr_peer_nodes:-none} stop_ms=$cr_stop_ms total_ms=$cr_elapsed$cr_irq"
    if [ -n "$cr_problems" ]; then
        replay_round_evidence "$cr_dir" "$cr_name" "$cr_device"
        test_result_record FAIL "$cr_label:$cr_problems, shutdown_acked=$cr_acked accepting_peers=$cr_accepting/$cr_peers $cr_detail artifact=$cr_dir"
        return 1
    fi
    if [ "$cr_peers" -eq 0 ]; then
        test_result_record PASS "$cr_label: shutdown_acked=$cr_acked, no running peer registers an SSCTL v2 server, so no peer event was counted, $cr_detail"
    elif [ "$SYSMON_DEBUG" -eq 1 ]; then
        test_result_record PASS "$cr_label: shutdown_acked=$cr_acked, $cr_accepting/$cr_peers SSCTL peers accepted 4 events, $cr_detail"
    else
        test_result_record PASS "$cr_label: shutdown_acked=$cr_acked (SMP2P stop interrupt), $cr_peers SSCTL peers registered, peer event acceptance not verified (no dynamic debug), no sysmon error, $cr_detail"
    fi
    return 0
}

aborted=0
FINAL_STATES_PENDING=1
exec 3<"$TARGETS"
while [ "$aborted" -eq 0 ] && IFS="$(printf '\t')" read -r t_path t_name t_device <&3; do
    t_round=1
    while [ "$t_round" -le "$SSR_NOTIFY_ROUNDS" ]; do
        if ! check_round "$t_path" "$t_name" "$t_device" "$t_round" "$RESULT_DIR/$t_name/round-$t_round"; then
            aborted=1
            break
        fi
        t_round=$((t_round + 1))
    done
done
exec 3<&-

if [ "$aborted" -eq 1 ]; then
    # The final line repeats the first FAIL reason recorded by the round.
    log_info "Stopped at the first failed stop/start, evidence=$RESULT_DIR"
    test_result_finish FAIL
fi
if [ "$SYSMON_DEBUG" -eq 0 ] && [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    # The PASS covers the shutdown acknowledgement, the SMP2P handshakes and
    # the absence of sysmon errors, not the peers' event acceptance.
    test_result_finish PASS "$(test_result_default_message PASS), peer event acceptance not verified: $DYNDBG_MISSING"
fi
test_result_finish
