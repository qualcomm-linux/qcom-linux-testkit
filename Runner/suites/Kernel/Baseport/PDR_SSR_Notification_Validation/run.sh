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

TESTNAME="PDR_SSR_Notification_Validation"

PDR_SSR_EXERCISE="${PDR_SSR_EXERCISE:-0}"
PDR_SSR_PROCESSORS="${PDR_SSR_PROCESSORS:-}"
PDR_SSR_MODE="${PDR_SSR_MODE:-crash}"
PDR_SSR_ROUNDS="${PDR_SSR_ROUNDS:-1}"
PDR_SSR_TIMEOUT="${PDR_SSR_TIMEOUT:-60}"
PDR_SSR_LOOKUP_TIMEOUT="${PDR_SSR_LOOKUP_TIMEOUT:-5}"
PDR_SSR_RES_SUFFIX="${PDR_SSR_RES_SUFFIX:-}"
PDR_NOTIFIER_SERVICE=66
PDR_LOCATOR_SERVICE=64
PDR_FAULT_REGEX='pdr|qrtr|remoteproc|q6v5|sysmon|glink|apr|pmic_glink'

# usage
# Prints the CLI contract to stdout. No side effects.
usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --exercise 0|1      1 restarts the selected processors, default: 0 (read-only discovery)" \
        "  --processors LIST   Comma-separated remoteproc names, default: every eligible processor except modem" \
        "  --mode MODE         crash (debugfs crash report and automatic recovery) or stop-start, default: crash" \
        "  --rounds N          Restarts per processor, 1-100, default: 1" \
        "  --timeout SECONDS   Recovery and notification deadline per restart, 1-600, default: 60" \
        "  --res-suffix NAME   Appends _NAME to the result name, .res file and evidence directory" \
        "  -h, --help" \
        "CLI options override the PDR_SSR_* environment variables."
}

# parse_args <arguments...>
# Applies CLI values to suite globals. Returns 2 for a missing or unknown
# argument, with the reason in PARSE_ERROR.
parse_args() {
    PARSE_ERROR=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --exercise|--processors|--mode|--rounds|--timeout|--res-suffix)
                [ "$#" -ge 2 ] || {
                    PARSE_ERROR="$1 needs a value"
                    return 2
                }
                case "$1" in
                    --exercise) PDR_SSR_EXERCISE="$2" ;;
                    --processors) PDR_SSR_PROCESSORS="$2" ;;
                    --mode) PDR_SSR_MODE="$2" ;;
                    --rounds) PDR_SSR_ROUNDS="$2" ;;
                    --timeout) PDR_SSR_TIMEOUT="$2" ;;
                    --res-suffix) PDR_SSR_RES_SUFFIX="$2" ;;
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
case "$PDR_SSR_RES_SUFFIX" in
    *[!A-Za-z0-9_-]*) res_suffix_valid=0 ;;
    ?*) TESTNAME="${TESTNAME}_$PDR_SSR_RES_SUFFIX" ;;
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

OWNED_PATHS=""
FINAL_STATES_PENDING=0

# cleanup
# Stops the QRTR watch and returns every processor this run restarted to the
# running state, logging each action and, after a restart, the final state
# of every processor. Returns 1 when a processor could not be restored.
cleanup() {
    if [ -n "${QRTR_WATCH_PID:-}" ]; then
        log_info "[PDR-SSR-CLEANUP] stopping the QRTR watch, pid=$QRTR_WATCH_PID"
        qrtr_watch_stop
    fi
    cleanup_rc=0
    for cleanup_path in $OWNED_PATHS; do
        cleanup_state=$(get_remoteproc_state "$cleanup_path")
        [ "$cleanup_state" = running ] && continue
        log_info "[PDR-SSR-CLEANUP] starting $cleanup_path again, state=$cleanup_state"
        if ! remoteproc_restore_running "$cleanup_path" "$PDR_SSR_TIMEOUT" 1; then
            log_fail "Could not return $cleanup_path to running, state=$(get_remoteproc_state "$cleanup_path")"
            cleanup_rc=1
        fi
    done
    OWNED_PATHS=""
    if [ "$FINAL_STATES_PENDING" -eq 1 ]; then
        FINAL_STATES_PENDING=0
        log_info "[PDR-SSR-FINAL] remoteproc states: $(remoteproc_state_summary)"
    fi
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
log_info "[PDR-SSR-POLICY] exercise=$PDR_SSR_EXERCISE mode=$PDR_SSR_MODE rounds=$PDR_SSR_ROUNDS timeout=${PDR_SSR_TIMEOUT}s processors=${PDR_SSR_PROCESSORS:-auto} evidence=$RESULT_DIR"

case "$PDR_SSR_EXERCISE" in
    0|1) ;;
    *) test_result_finish FAIL "--exercise must be 0 or 1" ;;
esac
case "$PDR_SSR_MODE" in
    crash|stop-start) ;;
    *) test_result_finish FAIL "--mode must be crash or stop-start" ;;
esac
is_decimal_in_range "$PDR_SSR_ROUNDS" 1 100 || test_result_finish FAIL "--rounds must be an integer from 1 to 100"
is_decimal_in_range "$PDR_SSR_TIMEOUT" 1 600 || test_result_finish FAIL "--timeout must be an integer from 1 to 600"
case "$PDR_SSR_PROCESSORS" in
    *[!A-Za-z0-9_,-]*) test_result_finish FAIL "--processors accepts comma-separated remoteproc names only" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr wc cmp find readlink dmesg python3; then
    test_result_finish SKIP "$TESTNAME SKIP: PDR notifier evidence needs image-provided awk, grep, sed, sort, tr, wc, cmp, find, readlink, dmesg and python3"
fi
if ! qrtr_runtime_present; then
    test_result_finish SKIP "$TESTNAME SKIP: QRTR is not present, so no PDR notifier can be registered"
fi

TOPOLOGY0="$RESULT_DIR/qrtr_topology_initial.log"
if ! qrtr_capture_topology "$TOPOLOGY0" "$PDR_SSR_LOOKUP_TIMEOUT"; then
    test_result_finish SKIP "$TESTNAME SKIP: the QRTR name service could not be listed, artifact=$TOPOLOGY0"
fi
qrtr_find_service_endpoint "$TOPOLOGY0" "$PDR_LOCATOR_SERVICE" 1 1 >/dev/null 2>&1
locator_rc=$?
case "$locator_rc" in
    0) ;;
    2) test_result_finish FAIL "$TESTNAME FAIL: several PD locator (64:1:1) endpoints are registered, artifact=$TOPOLOGY0" ;;
    *) test_result_finish SKIP "$TESTNAME SKIP: no PD locator (QRTR 64:1:1) is registered, so PDR is not in use" ;;
esac

DOMAINS0="$RESULT_DIR/pd_domains_initial.tsv"
pd_mapper_domain_report "$TOPOLOGY0" "$DOMAINS0" "$RESULT_DIR/pd_domains_initial.log" "$PDR_SSR_LOOKUP_TIMEOUT"
domains_rc=$?
case "$domains_rc" in
    0)
        test_result_record PASS "The PD locator returned $(wc -l <"$DOMAINS0.returned" | tr -d ' ') domain(s), implementation=$PD_MAPPER_DOMAIN_IMPLEMENTATION"
        ;;
    2)
        test_result_finish SKIP "$TESTNAME SKIP: the PD locator domain list needs python3 and a unique 64:1:1 endpoint"
        ;;
    *)
        log_file_with_label "PDR-SSR-LOCATOR" "$RESULT_DIR/pd_domains_initial.log" 20
        test_result_finish FAIL "$TESTNAME FAIL: the PD locator did not return a domain list, artifact=$RESULT_DIR/pd_domains_initial.log"
        ;;
esac

# Pair every running processor with its PD instances and live notifiers. The
# domain names "msm/<processor>/<pd>" use the remoteproc name, which the
# Qualcomm drivers set to the sysmon name.
CANDIDATES="$RESULT_DIR/candidates.tsv"
: >"$CANDIDATES"
# Why each listed processor was not selected, for the SKIP reason of a
# processor named with --processors.
REJECTED="$RESULT_DIR/not_selected.tsv"
: >"$REJECTED"
INVENTORY="$RESULT_DIR/remoteproc_inventory.log"
: >"$INVENTORY"
list_remoteproc_instances "$INVENTORY" || true
while IFS='|' read -r rp_path rp_name rp_firmware rp_state; do
    [ -n "$rp_name" ] || continue
    log_info "[PDR-SSR-REMOTEPROC] path=$rp_path name=$rp_name state=$rp_state firmware=$rp_firmware"
    if ! remoteproc_name_selected "$PDR_SSR_PROCESSORS" "$rp_name"; then
        if [ -z "$PDR_SSR_PROCESSORS" ]; then
            log_info "[PDR-SSR-SELECTION] processor=$rp_name selected=no reason=modem-needs-explicit-processors"
        else
            log_info "[PDR-SSR-SELECTION] processor=$rp_name selected=no reason=not-in-processors"
        fi
        continue
    fi
    # qcom_pd_mapper.c names the first instance of a numbered processor
    # without its 0, for example gpdsp0 serves msm/gpdsp/root_pd.
    rp_alias=${rp_name%0}
    rp_instances=$(awk -F '\t' -v name="$rp_name" -v alias="$rp_alias" '
        {
            split($1, part, "/")
            if ((part[2] == name || part[2] == alias) && $2 ~ /^[0-9]+$/) print $2
        }
    ' "$DOMAINS0.returned" | sort -un | tr '\n' ' ')
    rp_instances=${rp_instances% }
    if [ -z "$rp_instances" ]; then
        log_info "[PDR-SSR-SELECTION] processor=$rp_name selected=no reason=no-pd-domain"
        printf '%s\t%s\n' "$rp_name" "serves no PD domain in the PD locator list, so it has no PDR notifier" >>"$REJECTED"
        continue
    fi
    if [ "$rp_state" != running ]; then
        log_info "[PDR-SSR-SELECTION] processor=$rp_name selected=no reason=state-$rp_state"
        printf '%s\t%s\n' "$rp_name" "is $rp_state, not running; the suite restarts only processors that Linux booted and that run now" >>"$REJECTED"
        continue
    fi
    rp_notifiers=""
    rp_nodes=""
    for rp_instance in $rp_instances; do
        rp_rows=$(awk -v s="$PDR_NOTIFIER_SERVICE" -v i="$rp_instance" \
            'NR > 1 && $1 == s && $3 == i { print $4 }' "$TOPOLOGY0" | sort -u | tr '\n' ' ')
        [ -n "$rp_rows" ] || continue
        rp_notifiers="$rp_notifiers $rp_instance"
        rp_nodes="$rp_nodes $rp_rows"
    done
    rp_notifiers=${rp_notifiers# }
    rp_nodes=$(printf '%s\n' "$rp_nodes" | tr ' ' '\n' | sed '/^$/d' | sort -un | tr '\n' ' ')
    rp_nodes=${rp_nodes% }
    if [ -z "$rp_notifiers" ]; then
        log_info "[PDR-SSR-SELECTION] processor=$rp_name selected=no reason=no-registered-notifier pd_instances=$rp_instances"
        printf '%s\t%s\n' "$rp_name" "serves PD instance(s) $rp_instances but registers no PDR notifier (QRTR service $PDR_NOTIFIER_SERVICE)" >>"$REJECTED"
        continue
    fi
    log_info "[PDR-SSR-SELECTION] processor=$rp_name selected=yes pd_instances=$rp_instances notifier_instances=$rp_notifiers notifier_nodes=$rp_nodes"
    printf '%s\t%s\t%s\t%s\n' "$rp_path" "$rp_name" "$rp_notifiers" "$rp_nodes" >>"$CANDIDATES"
done <"$INVENTORY"

UNAVAILABLE="$RESULT_DIR/requested_unavailable.log"
: >"$UNAVAILABLE"
if [ -n "$PDR_SSR_PROCESSORS" ]; then
    rp_all=$(awk -F '|' '$2 != "" { printf "%s%s", sep, $2; sep = "," }' "$INVENTORY")
    for requested in $(printf '%s\n' "$PDR_SSR_PROCESSORS" | tr ',' ' '); do
        awk -F '\t' -v n="$requested" '$2 == n { found = 1 } END { exit !found }' "$CANDIDATES" && continue
        rp_reason=$(awk -F '\t' -v n="$requested" '$1 == n { print $2; exit }' "$REJECTED")
        [ -n "$rp_reason" ] ||
            rp_reason="is not a remoteproc on this target (remoteprocs: ${rp_all:-none})"
        printf 'Requested processor %s %s\n' "$requested" "$rp_reason" >>"$UNAVAILABLE"
    done
fi
if [ ! -s "$CANDIDATES" ]; then
    if [ -s "$UNAVAILABLE" ]; then
        test_result_finish SKIP "$TESTNAME SKIP: $(awk '{ printf "%s%s", sep, $0; sep = "; " }' "$UNAVAILABLE")"
    fi
    test_result_finish SKIP "$TESTNAME SKIP: no selected running processor serves a PD with a registered PDR notifier (QRTR service $PDR_NOTIFIER_SERVICE)"
fi
while IFS= read -r unavailable; do
    test_result_record SKIP "$unavailable"
done <"$UNAVAILABLE"
test_result_record PASS "PDR notifiers are registered for $(awk -F '\t' '{ printf "%s%s", sep, $2; sep = "," }' "$CANDIDATES")"

if [ "$PDR_SSR_EXERCISE" -ne 1 ]; then
    log_info "Exercise disabled; run with --exercise 1 in an isolated fresh-boot job to restart the processors"
    test_result_finish
fi
if ! isroot; then
    test_result_finish SKIP "$TESTNAME SKIP: restarting a remote processor requires root"
fi

# aprbus_count
# Prints the number of APR/GPR devices, which apr_pd_status() removes when its
# PD goes down and registers again when PDR reports it up.
aprbus_count() {
    if [ -d /sys/bus/aprbus/devices ]; then
        find /sys/bus/aprbus/devices -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' '
    else
        printf '0\n'
    fi
}

# trigger_restart <remoteproc-path> <evidence-log>
# Restarts the processor in the selected mode. Returns 0 when the request was
# accepted, otherwise 1.
trigger_restart() {
    if [ "$PDR_SSR_MODE" = crash ]; then
        remoteproc_inject_crash "$1" 1
        return
    fi
    stop_remoteproc "$1" "$PDR_SSR_TIMEOUT" 1 >>"$2" 2>&1 || return 1
    start_remoteproc "$1" "$PDR_SSR_TIMEOUT" 1 >>"$2" 2>&1
}

# notifier_timing <events-file> <instances> <request-offset-ms>
# Prints " instance=<i> del_ms=<ms> new_ms=<ms> down_ms=<ms>" for each PD
# instance, with del_ms and new_ms counted from the restart request, or
# "missing" for an event that did not arrive.
notifier_timing() {
    for nt_instance in $2; do
        if ! nt_del=$(qrtr_watch_event_ms "$1" del "$PDR_NOTIFIER_SERVICE" "$nt_instance"); then
            printf ' instance=%s del_ms=missing' "$nt_instance"
            continue
        fi
        if ! nt_new=$(qrtr_watch_event_ms "$1" new "$PDR_NOTIFIER_SERVICE" "$nt_instance" "" "$nt_del"); then
            printf ' instance=%s del_ms=%s new_ms=missing' "$nt_instance" "$((nt_del - $3))"
            continue
        fi
        printf ' instance=%s del_ms=%s new_ms=%s down_ms=%s' "$nt_instance" \
            "$((nt_del - $3))" "$((nt_new - $3))" "$((nt_new - nt_del))"
    done
}

# replay_round_evidence <round-dir> <name>
# Replays the PD locator and notifier QRTR events, the kernel lines of the
# processor and the kernel fault blocks of a failed round, each line once.
replay_round_evidence() {
    qrtr_watch_events "$1/qrtr_events.log" "$PDR_LOCATOR_SERVICE" "$PDR_NOTIFIER_SERVICE" \
        >"$1/qrtr_pdr_events.log" || true
    log_file_with_label "PDR-SSR-QRTR-EVENTS" "$1/qrtr_pdr_events.log" 20
    kernel_log_select_lines "$1/kernel.log" "remoteproc|$2|PDR|pdr" "$1/fault_blocks.log" \
        >"$1/processor_kernel.log" || true
    log_file_with_label "PDR-SSR-KERNEL" "$1/processor_kernel.log" 40
    log_file_with_label "PDR-SSR-FAULT" "$1/fault_blocks.log" 40
}

# check_round <path> <name> <notifier-instances> <notifier-nodes> <round> <round-dir>
# Restarts one processor once and checks PDR across it. Records one PASS or
# FAIL line naming the processor, the notifier instances and nodes, the
# notifier timing in milliseconds and the SMP2P interrupt deltas. Returns 0
# when every check passed, otherwise 1.
check_round() {
    cr_path="$1"
    cr_name="$2"
    cr_instances="$3"
    cr_nodes=$(printf '%s\n' "$4" | tr ' ' ',')
    cr_dir="$6"
    cr_label="processor=$cr_name round=$5 mode=$PDR_SSR_MODE"
    mkdir -p "$cr_dir" || {
        test_result_record FAIL "$cr_label: cannot create the round evidence directory $cr_dir"
        return 1
    }

    cr_apr_before=$(aprbus_count)
    # Count the ready interrupt of this processor only: every q6v5 processor
    # has one, and SMP2P names its own device in /proc/interrupts.
    cr_smp2p=$(remoteproc_smp2p_device "$cr_path" 2>/dev/null) || cr_smp2p=""
    cr_ready_before=$(interrupt_action_total "q6v5 ready" "$cr_smp2p" 2>/dev/null || printf 'none')
    cr_wdog_before=$(interrupt_action_total "q6v5 wdog" 2>/dev/null || printf 'none')
    cr_fatal_before=$(interrupt_action_total "q6v5 fatal" 2>/dev/null || printf 'none')
    cr_mark=$(kernel_log_mark) || {
        test_result_record FAIL "$cr_label: kernel log is unavailable"
        return 1
    }
    cr_events="$cr_dir/qrtr_events.log"
    qrtr_watch_start "$cr_events" "$((PDR_SSR_TIMEOUT + 10))" "$PDR_SSR_LOOKUP_TIMEOUT" || {
        test_result_record FAIL "$cr_label: could not watch QRTR server notifications, artifact=$cr_events.err"
        return 1
    }
    cr_start=$(get_monotonic_ms)
    # The watch timestamps its events from its own start; shift them so
    # they count from the restart request.
    if cr_watch_ms=$(qrtr_watch_begin_ms "$cr_events"); then
        cr_offset=$((cr_start - cr_watch_ms))
        cr_base=request
    else
        cr_offset=0
        cr_base=watch-start
    fi
    if ! trigger_restart "$cr_path" "$cr_dir/trigger.log"; then
        qrtr_watch_stop
        log_file_with_label "PDR-SSR-TRIGGER" "$cr_dir/trigger.log" 20
        test_result_record FAIL "$cr_label: the restart request failed, state=$(get_remoteproc_state "$cr_path")"
        return 1
    fi

    cr_done=0
    while :; do
        cr_state=$(get_remoteproc_state "$cr_path")
        cr_pending=""
        for cr_instance in $cr_instances; do
            cr_del=$(qrtr_watch_event_ms "$cr_events" del "$PDR_NOTIFIER_SERVICE" "$cr_instance") || {
                cr_pending="$cr_pending del:$cr_instance"
                continue
            }
            qrtr_watch_event_ms "$cr_events" new "$PDR_NOTIFIER_SERVICE" "$cr_instance" "" "$cr_del" >/dev/null ||
                cr_pending="$cr_pending new:$cr_instance"
        done
        if [ "$cr_state" = running ] && [ -z "$cr_pending" ] &&
           [ "$(aprbus_count)" -ge "$cr_apr_before" ]; then
            cr_done=1
            break
        fi
        [ $(($(get_monotonic_ms) - cr_start)) -lt $((PDR_SSR_TIMEOUT * 1000)) ] || break
        sleep 1
    done
    cr_elapsed=$(($(get_monotonic_ms) - cr_start))
    qrtr_watch_stop
    kernel_log_since "$cr_mark" "$cr_dir/kernel.log" || : >"$cr_dir/kernel.log"
    cr_apr_after=$(aprbus_count)

    # The debugfs crash report and a graceful stop raise no watchdog or fatal
    # SMP2P interrupt on any processor, and the restarted processor raises
    # its ready interrupt when it boots. The firmware can raise it more than
    # once, so only a missing ready interrupt fails.
    cr_problems=""
    cr_irq="smp2p=${cr_smp2p:-unattributed} ready=unavailable"
    if [ "$cr_ready_before" != none ]; then
        cr_ready_after=$(interrupt_action_total "q6v5 ready" "$cr_smp2p" 2>/dev/null || printf '0')
        cr_irq="smp2p=${cr_smp2p:-unattributed} ready_delta=$((cr_ready_after - cr_ready_before))"
        [ $((cr_ready_after - cr_ready_before)) -ge 1 ] || cr_problems="$cr_problems no-ready-irq"
    fi
    for cr_action in "wdog $cr_wdog_before" "fatal $cr_fatal_before"; do
        cr_before=${cr_action#* }
        cr_action=${cr_action%% *}
        [ "$cr_before" != none ] || continue
        cr_after=$(interrupt_action_total "q6v5 $cr_action" 2>/dev/null || printf '0')
        cr_irq="$cr_irq ${cr_action}_delta=$((cr_after - cr_before))"
        [ "$cr_after" -eq "$cr_before" ] || cr_problems="$cr_problems unexpected-$cr_action-irq"
    done
    cr_notifier="notifier=QRTR-$PDR_NOTIFIER_SERVICE nodes=$cr_nodes$(notifier_timing "$cr_events" "$cr_instances" "$cr_offset") ms_from=$cr_base"
    kernel_log_filter_faults "$cr_dir/kernel.log" "$PDR_FAULT_REGEX" >"$cr_dir/fault_blocks.log" || true

    if [ "$cr_done" -ne 1 ]; then
        replay_round_evidence "$cr_dir" "$cr_name"
        cr_pending=${cr_pending# }
        test_result_record FAIL "$cr_label: recovery incomplete after ${cr_elapsed}ms, state=$cr_state pending_notifier_events=${cr_pending:-none} $cr_notifier aprbus_devices=$cr_apr_before->$cr_apr_after $cr_irq artifact=$cr_dir"
        return 1
    fi

    if qrtr_watch_event_ms "$cr_events" del "$PDR_LOCATOR_SERVICE" 1 >/dev/null; then
        cr_problems="$cr_problems locator-64:1:1-unregistered"
    fi
    if [ "$PDR_SSR_MODE" = crash ] &&
       ! grep -q "handling crash #[0-9]* in $cr_name\$" "$cr_dir/kernel.log"; then
        cr_problems="$cr_problems no-crash-handling-log"
    fi
    if ! grep -q "remote processor $cr_name is now up" "$cr_dir/kernel.log"; then
        cr_problems="$cr_problems no-boot-log"
    fi
    if grep -Eq 'PDR: .*(failed|disabled)' "$cr_dir/kernel.log"; then
        cr_problems="$cr_problems pdr-errors"
    fi
    if [ -s "$cr_dir/fault_blocks.log" ]; then
        cr_problems="$cr_problems kernel-fault"
    fi

    if [ -n "$cr_problems" ]; then
        replay_round_evidence "$cr_dir" "$cr_name"
        test_result_record FAIL "$cr_label:$cr_problems, running again within ${cr_elapsed}ms, $cr_notifier aprbus_devices=$cr_apr_before->$cr_apr_after $cr_irq artifact=$cr_dir"
        return 1
    fi
    test_result_record PASS "$cr_label: notifier unregistered and registered again, running again within ${cr_elapsed}ms, $cr_notifier aprbus_devices=$cr_apr_before->$cr_apr_after $cr_irq"
    return 0
}

aborted=0
restarted=0
exec 3<"$CANDIDATES"
while [ "$aborted" -eq 0 ] && IFS="$(printf '\t')" read -r c_path c_name c_instances c_nodes <&3; do
    log_info "[PDR-SSR-TARGET] processor=$c_name path=$c_path notifier_instances=$c_instances notifier_nodes=$c_nodes"
    if [ "$PDR_SSR_MODE" = crash ]; then
        c_recovery=$(remoteproc_policy "$c_path" recovery 2>/dev/null || printf 'unknown')
        c_coredump=$(remoteproc_policy "$c_path" coredump 2>/dev/null || printf 'unknown')
        if [ "$c_recovery" != enabled ]; then
            test_result_record SKIP "$c_name: crash recovery is $c_recovery; the suite does not change the recovery policy"
            continue
        fi
        if [ "$c_coredump" = inline ]; then
            test_result_record SKIP "$c_name: inline coredump blocks recovery until userspace reads the dump"
            continue
        fi
        c_debugfs=$(remoteproc_debugfs_path "$c_path" 2>/dev/null || true)
        if [ -z "$c_debugfs" ] || [ ! -e "$c_debugfs/crash" ]; then
            test_result_record SKIP "$c_name: the debugfs crash control is unavailable, mount debugfs or use --mode stop-start"
            continue
        fi
    elif [ ! -w "$c_path/state" ]; then
        test_result_record SKIP "$c_name: the remoteproc state control is not writable"
        continue
    fi
    OWNED_PATHS="$OWNED_PATHS $c_path"
    FINAL_STATES_PENDING=1
    restarted=$((restarted + 1))
    c_round=1
    while [ "$c_round" -le "$PDR_SSR_ROUNDS" ]; do
        if ! check_round "$c_path" "$c_name" "$c_instances" "$c_nodes" "$c_round" "$RESULT_DIR/$c_name/round-$c_round"; then
            aborted=1
            break
        fi
        c_round=$((c_round + 1))
    done
done
exec 3<&-

if [ "$aborted" -eq 1 ]; then
    # The final line repeats the first FAIL reason recorded by the round.
    log_info "Stopped at the first failed restart, evidence=$RESULT_DIR"
    test_result_finish FAIL
fi

if [ "$restarted" -eq 0 ]; then
    test_result_finish SKIP "$TESTNAME SKIP: no selected processor could be restarted in $PDR_SSR_MODE mode"
fi

TOPOLOGY1="$RESULT_DIR/qrtr_topology_final.log"
qrtr_wait_rows_restored "$TOPOLOGY0" "$TOPOLOGY1" "$RESULT_DIR/qrtr_missing_rows.log" \
    "$PDR_SSR_TIMEOUT" "$PDR_SSR_LOOKUP_TIMEOUT"
restore_rc=$?
if [ "$restore_rc" -ne 2 ]; then
    if [ "$restore_rc" -eq 1 ]; then
        log_file_with_label "PDR-SSR-QRTR-MISSING" "$RESULT_DIR/qrtr_missing_rows.log" 20
        test_result_record FAIL "$(wc -l <"$RESULT_DIR/qrtr_missing_rows.log" | tr -d ' ') QRTR server(s) registered before the restarts are still missing ${PDR_SSR_TIMEOUT}s after them, artifact=$RESULT_DIR/qrtr_missing_rows.log"
    else
        test_result_record PASS "Every QRTR server registered before the restarts is registered again, within ${QRTR_RESTORE_MS}ms"
    fi
    DOMAINS1="$RESULT_DIR/pd_domains_final.tsv"
    if pd_mapper_domain_report "$TOPOLOGY1" "$DOMAINS1" "$RESULT_DIR/pd_domains_final.log" "$PDR_SSR_LOOKUP_TIMEOUT" &&
       cmp -s "$DOMAINS0.returned" "$DOMAINS1.returned"; then
        test_result_record PASS "The PD locator returns the same domain list after the restarts"
    else
        test_result_record FAIL "The PD locator domain list changed or failed after the restarts, artifact=$RESULT_DIR/pd_domains_final.log"
    fi
else
    test_result_record FAIL "The QRTR name service could not be listed after the restarts, artifact=$TOPOLOGY1"
fi

test_result_finish
