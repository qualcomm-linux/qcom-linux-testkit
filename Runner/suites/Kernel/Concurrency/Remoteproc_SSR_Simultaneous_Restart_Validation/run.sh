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

SIM_PROCESSORS=""
SIM_MODE=stop-start
SIM_ROUNDS=3
SIM_TIMEOUT=60
SIM_RES_SUFFIX=""
LOOKUP_TIMEOUT=5

# usage
# Print the CLI contract to stdout.
usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --processors LIST         Two or more comma-separated remoteproc names restarted together," \
        "                            default: the first two running processors, modem only when no other is" \
        "  --mode stop-start|crash   Restart through the state control (default) or a debugfs crash report" \
        "  --rounds N                Simultaneous restarts, 1-50, default: $SIM_ROUNDS" \
        "  --timeout SECONDS         Deadline of each restart and recovery step, 1-600, default: $SIM_TIMEOUT" \
        "  --res-suffix NAME         Appends _NAME to the result name, .res file and evidence directory" \
        "  -h, --help"
}

# parse_args <arguments...>
# Apply the CLI options. Returns 2 for a missing value or an unknown option.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --processors|--mode|--rounds|--timeout|--res-suffix)
                [ "$#" -ge 2 ] || return 2
                case "$1" in
                    --processors) SIM_PROCESSORS=$2 ;;
                    --mode) SIM_MODE=$2 ;;
                    --rounds) SIM_ROUNDS=$2 ;;
                    --timeout) SIM_TIMEOUT=$2 ;;
                    --res-suffix) SIM_RES_SUFFIX=$2 ;;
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

TESTNAME="Remoteproc_SSR_Simultaneous_Restart_Validation"
suffix_valid=1
case "$SIM_RES_SUFFIX" in
    *[!A-Za-z0-9_-]*) suffix_valid=0 ;;
    ?*) TESTNAME="${TESTNAME}_$SIM_RES_SUFFIX" ;;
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

SELECTED="$RESULT_DIR/selected.tsv"
WORKER_PIDS=""
RESTART_PENDING=0
# cleanup
# Wait for the restart workers, stop the QRTR watch and start every selected
# processor that is not running after a restart of this run. Returns 1 when
# one could not be started.
cleanup() {
    # A state write still blocked in the kernel is stopped before restoring.
    bounded_timeout_cancel || true
    if [ -n "$WORKER_PIDS" ]; then
        # shellcheck disable=SC2086 # Space-separated pid list.
        wait_pids_bounded $((SIM_TIMEOUT * 2 + 30)) "$RESULT_DIR/cleanup_workers.status" $WORKER_PIDS || true
        WORKER_PIDS=""
    fi
    qrtr_watch_stop
    [ "$RESTART_PENDING" -eq 1 ] || return 0
    cleanup_rc=0
    while IFS="$(printf '\t')" read -r c_path c_name c_device; do
        [ "$(get_remoteproc_state "$c_path")" = running ] && continue
        log_info "[SSR-SIM-CLEANUP] starting $c_name ($c_device) again, state=$(get_remoteproc_state "$c_path")"
        if ! remoteproc_restore_running "$c_path" "$SIM_TIMEOUT" 1; then
            log_fail "Could not return $c_name to running, state=$(get_remoteproc_state "$c_path")"
            cleanup_rc=1
        fi
    done <"$SELECTED"
    [ "$cleanup_rc" -eq 0 ] && RESTART_PENDING=0
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "$TESTNAME interrupted"' HUP INT TERM

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
log_info "[SSR-SIM-POLICY] processors=${SIM_PROCESSORS:-auto} mode=$SIM_MODE rounds=$SIM_ROUNDS timeout=${SIM_TIMEOUT}s evidence=$RESULT_DIR"

case "$SIM_MODE" in
    stop-start|crash) ;;
    *) test_result_finish FAIL "--mode must be stop-start or crash" ;;
esac
is_decimal_in_range "$SIM_ROUNDS" 1 50 || test_result_finish FAIL "--rounds must be an integer from 1 to 50"
is_decimal_in_range "$SIM_TIMEOUT" 1 600 || test_result_finish FAIL "--timeout must be an integer from 1 to 600"
case "$SIM_PROCESSORS" in
    '') ;;
    *,*) ;;
    *) test_result_finish FAIL "--processors needs at least two comma-separated remoteproc names" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr wc cut readlink dmesg; then
    test_result_finish SKIP "$TESTNAME SKIP: simultaneous restart checks need image-provided awk, grep, sed, sort, tr, wc, cut, readlink and dmesg"
fi
isroot || test_result_finish SKIP "$TESTNAME SKIP: restarting a remote processor requires root"
if ! qrtr_runtime_present || ! command -v python3 >/dev/null 2>&1; then
    test_result_finish SKIP "$TESTNAME SKIP: the QRTR server watch needs python3 and AF_QIPCRTR, and this image lacks one of them"
fi

list_remoteproc_instances "$RESULT_DIR/remoteproc_inventory.log" || true
log_file_with_label "SSR-SIM-REMOTEPROC" "$RESULT_DIR/remoteproc_inventory.log" 20
running=$(remoteproc_select_restartable "$SIM_PROCESSORS" "$RESULT_DIR/targets.tsv" "$RESULT_DIR/not_selected.tsv")
select_rc=$?
[ "$select_rc" -eq 3 ] && test_result_finish FAIL "--processors accepts comma-separated remoteproc names only"
# A processor that Linux booted and that does not run is a failed boot or
# recovery of the image: it FAILs, and the run goes on with those that run.
remoteproc_record_boot_failures "$SIM_PROCESSORS" "$RESULT_DIR/boot_failures.tsv" || true
# Without --processors the modem is a last candidate, after every other
# processor: on a board with one other remote processor (rb1: adsp and
# modem) it is the only partner for a simultaneous restart.
if [ -z "$SIM_PROCESSORS" ]; then
    remoteproc_select_restartable modem "$RESULT_DIR/modem_target.tsv" "$RESULT_DIR/modem_not_selected.tsv" >/dev/null 2>&1 &&
        cat "$RESULT_DIR/modem_target.tsv" >>"$RESULT_DIR/targets.tsv"
fi
: >"$SELECTED"
while IFS="$(printf '\t')" read -r s_path s_name s_device; do
    if [ "$SIM_MODE" = crash ] && ! remoteproc_crash_restartable "$s_path"; then
        printf '%s\tcannot be crash-restarted, %s\n' "$s_name" "$REMOTEPROC_CRASH_POLICY" >>"$RESULT_DIR/not_selected.tsv"
        continue
    fi
    # Without --processors, the first two qualifying processors.
    [ -z "$SIM_PROCESSORS" ] && [ "$(wc -l <"$SELECTED" | tr -d ' ')" -ge 2 ] && break
    printf '%s\t%s\t%s\n' "$s_path" "$s_name" "$s_device" >>"$SELECTED"
done <"$RESULT_DIR/targets.tsv"
SIM_SKIP=""
if [ -n "$SIM_PROCESSORS" ] && [ -s "$RESULT_DIR/not_selected.tsv" ]; then
    SIM_SKIP=$(awk -F '\t' '{ printf "%s%s %s", sep, $1, $2; sep = "; " }' "$RESULT_DIR/not_selected.tsv")
elif [ "$(wc -l <"$SELECTED" | tr -d ' ')" -lt 2 ]; then
    SIM_SKIP="fewer than two remote processors can be restarted in $SIM_MODE mode (running=${running:-0}, selectable: $(awk -F '\t' '{ printf "%s%s", sep, $2; sep = "," }' "$SELECTED"))"
fi
[ -z "$SIM_SKIP" ] || test_result_finish_skip_unless_failed "$TESTNAME SKIP: $SIM_SKIP$REMOTEPROC_BOOT_SCAN_NOTE"
NAMES=$(awk -F '\t' '{ printf "%s%s", sep, $2; sep = "," }' "$SELECTED")
[ -z "$SIM_PROCESSORS" ] && awk -F '\t' '$2 == "modem" { f = 1 } END { exit !f }' "$SELECTED" &&
    log_info "[SSR-SIM-SELECTION] only one running processor besides modem, so modem is its partner"
log_info "Restarted together: $NAMES"

aborted=0
round=1
while [ "$round" -le "$SIM_ROUNDS" ] && [ "$aborted" -eq 0 ]; do
    r_dir="$RESULT_DIR/round-$round"
    mkdir -p "$r_dir"
    r_label="round=$round processors=$NAMES mode=$SIM_MODE"
    while IFS="$(printf '\t')" read -r s_path s_name s_device; do
        mkdir -p "$r_dir/$s_name"
        remoteproc_rpmsg_channels "$s_path" >"$r_dir/$s_name/rpmsg_before.log" || : >"$r_dir/$s_name/rpmsg_before.log"
        remoteproc_q6v5_irq_snapshot "$s_path" "$r_dir/$s_name/irq_before.log" || true
    done <"$SELECTED"
    if ! qrtr_watch_start "$r_dir/qrtr_events.log" $((SIM_TIMEOUT * 4 + 30)) "$LOOKUP_TIMEOUT"; then
        test_result_record FAIL "$r_label: the QRTR watch could not start, see $r_dir/qrtr_events.log.err"
        aborted=1
        break
    fi
    sed -n '1,/^WATCH begin/p' "$r_dir/qrtr_events.log" | grep -v '^WATCH' >"$r_dir/qrtr_topology_before.log"
    r_mark=$(kernel_log_mark) || test_result_finish FAIL "$TESTNAME FAIL: the kernel log is unavailable"

    # One worker per processor waits for the go file, so that every stop or
    # crash request is issued at the same moment.
    GO_FILE="$r_dir/go"
    rm -f "$GO_FILE"
    WORKER_PIDS=""
    RESTART_PENDING=1
    while IFS="$(printf '\t')" read -r s_path s_name s_device; do
        (
            w_deadline=$(($(get_monotonic_ms) + 10000))
            while [ ! -e "$GO_FILE" ] && [ "$(get_monotonic_ms)" -lt "$w_deadline" ]; do
                sleep 0.01 2>/dev/null || sleep 1
            done
            remoteproc_restart "$s_path" "$SIM_MODE" "$SIM_TIMEOUT" "$r_dir/$s_name" >"$r_dir/$s_name/restart.log" 2>&1
            w_rc=$?
            printf 'rc=%s step=%s begin_ms=%s up_request_ms=%s stop_ms=%s start_ms=%s restart_ms=%s\n' \
                "$w_rc" "${REMOTEPROC_RESTART_STEP:--}" "${REMOTEPROC_RESTART_BEGIN_MS:--}" \
                "${REMOTEPROC_RESTART_UP_REQUEST_MS:--}" "$REMOTEPROC_STOP_MS" "$REMOTEPROC_START_MS" \
                "$REMOTEPROC_RESTART_MS" >"$r_dir/$s_name/restart.status"
        ) &
        WORKER_PIDS="$WORKER_PIDS $!"
    done <"$SELECTED"
    : >"$GO_FILE"
    r_problems=""
    # shellcheck disable=SC2086 # Space-separated pid list.
    wait_pids_bounded $((SIM_TIMEOUT * 2 + 30)) "$r_dir/workers.status" $WORKER_PIDS ||
        r_problems="$r_problems restart-worker-timed-out"
    WORKER_PIDS=""

    # Every processor restarted, and their down windows overlapped: the
    # latest request came before the earliest return to running.
    r_latest_begin=0
    r_earliest_end=""
    r_detail=""
    while IFS="$(printf '\t')" read -r s_path s_name s_device; do
        s_status=$(cat "$r_dir/$s_name/restart.status" 2>/dev/null || printf 'rc=missing')
        r_detail="$r_detail $s_name:{$s_status}"
        s_rc=$(system_resource_field "$s_status" rc)
        log_file_with_label_escaped "SSR-SIM-RESTART" "$r_dir/$s_name/restart.log" 40
        if [ "$s_rc" != 0 ]; then
            r_problems="$r_problems $s_name-restart-failed-at-$(system_resource_field "$s_status" step)-state-$(get_remoteproc_state "$s_path")"
            continue
        fi
        s_begin=$(system_resource_field "$s_status" begin_ms)
        s_end=$((s_begin + $(system_resource_field "$s_status" restart_ms)))
        [ "$s_begin" -gt "$r_latest_begin" ] && r_latest_begin=$s_begin
        if [ -z "$r_earliest_end" ] || [ "$s_end" -lt "$r_earliest_end" ]; then
            r_earliest_end=$s_end
        fi
    done <"$SELECTED"
    r_overlap=-
    if [ -z "$r_problems" ]; then
        r_overlap=$((r_earliest_end - r_latest_begin))
        [ "$r_overlap" -gt 0 ] || r_problems="$r_problems restarts-did-not-overlap-($r_overlap-ms)"
    fi

    # Each processor's servers were deleted on its own node, and every server
    # listed before the round is registered again.
    r_nodes=$(qrtr_watch_event_nodes "$r_dir/qrtr_events.log" del | tr '\n' ',')
    r_nodes=${r_nodes%,}
    if [ "$aborted" -eq 0 ]; then
        if ! qrtr_wait_rows_restored "$r_dir/qrtr_topology_before.log" "$r_dir/qrtr_topology_after.log" \
            "$r_dir/qrtr_missing_rows.log" "$SIM_TIMEOUT" "$LOOKUP_TIMEOUT"; then
            log_file_with_label "SSR-SIM-QRTR-NOT-BACK" "$r_dir/qrtr_missing_rows.log" 20
            r_problems="$r_problems qrtr-servers-not-back-in-${SIM_TIMEOUT}s"
        fi
    fi
    qrtr_watch_stop
    kernel_log_since "$r_mark" "$r_dir/kernel.log" || : >"$r_dir/kernel.log"
    while IFS="$(printf '\t')" read -r s_path s_name s_device; do
        if [ -s "$r_dir/$s_name/rpmsg_before.log" ] &&
           ! remoteproc_wait_rpmsg_channels "$s_path" "$r_dir/$s_name/rpmsg_before.log" "$SIM_TIMEOUT" "$r_dir/$s_name/rpmsg_after.log"; then
            r_problems="$r_problems $s_name-rpmsg-channels-not-back"
        fi
        cp "$r_dir/kernel.log" "$r_dir/$s_name/kernel.log"
        if ! remoteproc_restart_problems "$r_dir/$s_name/kernel.log" "$s_name" "$SIM_MODE" "$r_dir/$s_name/irq_before.log"; then
            r_problems="$r_problems $s_name:($REMOTEPROC_RESTART_PROBLEMS${REMOTEPROC_RESTART_EVIDENCE:+; first evidence: $REMOTEPROC_RESTART_EVIDENCE})"
            log_file_with_label_escaped "SSR-SIM-KERNEL" "$r_dir/$s_name/kernel.log.processor" 40
            log_file_with_label_escaped "SSR-SIM-SYSMON" "$r_dir/$s_name/kernel.log.sysmon" 20
            log_file_with_label_escaped "SSR-SIM-STOP" "$r_dir/$s_name/kernel.log.stop" 20
            log_file_with_label_escaped "SSR-SIM-FAULT" "$r_dir/$s_name/kernel.log.faults" 60
        fi
        r_detail="$r_detail ${s_name}_irq:{$REMOTEPROC_IRQ_DELTAS} ${s_name}_kernel_boot_ms=$REMOTEPROC_KERNEL_BOOT_MS"
    done <"$SELECTED"
    RESTART_PENDING=0
    while IFS="$(printf '\t')" read -r s_path s_name s_device; do
        [ "$(get_remoteproc_state "$s_path")" = running ] || RESTART_PENDING=1
    done <"$SELECTED"
    if [ -n "$r_problems" ]; then
        test_result_record FAIL "$r_label:$r_problems, qrtr_nodes_deleted=${r_nodes:-none} overlap_ms=$r_overlap$r_detail artifact=$r_dir"
        aborted=1
        break
    fi
    test_result_record PASS "$r_label: the restarts overlapped by ${r_overlap}ms and all recovered, every QRTR server and RPMsg channel came back, qrtr_nodes_deleted=${r_nodes:-none}$r_detail"
    round=$((round + 1))
done

log_info "[SSR-SIM-FINAL] remoteproc states: $(remoteproc_state_summary)"
if [ "$aborted" -eq 1 ]; then
    log_info "Stopped at the first failed round, evidence=$RESULT_DIR"
    test_result_finish FAIL
fi
test_result_finish
