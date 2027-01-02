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

STAB_MODE=stop-start
STAB_PROCESSORS=""
STAB_ITERATIONS=10
STAB_DURATION=0
STAB_TIMEOUT=60
STAB_MAX_FILE_GROWTH=64
STAB_MAX_SLAB_GROWTH_KB=4096
STAB_MAX_TASK_GROWTH=16
STAB_RES_SUFFIX=""
LOOKUP_TIMEOUT=5

# usage
# Print the CLI contract to stdout.
usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --mode stop-start|crash   Restart through the state control (default) or a debugfs crash report" \
        "  --processors LIST         Comma-separated remoteproc names, default: every running processor except modem" \
        "  --iterations N            Rounds, each restarting every selected processor once, 1-1000, default: $STAB_ITERATIONS" \
        "  --duration SECONDS        Stop starting new rounds after this time, 0 for no limit, default: $STAB_DURATION" \
        "  --timeout SECONDS         Deadline of each restart and recovery step, 1-600, default: $STAB_TIMEOUT" \
        "  --max-file-growth N       Allowed growth of allocated file handles, default: $STAB_MAX_FILE_GROWTH" \
        "  --max-slab-growth-kb N    Allowed growth of unreclaimable slab in kB, default: $STAB_MAX_SLAB_GROWTH_KB" \
        "  --max-task-growth N       Allowed growth of the task count, default: $STAB_MAX_TASK_GROWTH" \
        "  --res-suffix NAME         Appends _NAME to the result name, .res file and evidence directory" \
        "  -h, --help"
}

# parse_args <arguments...>
# Apply the CLI options. Returns 2 for a missing value or an unknown option.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --mode|--processors|--iterations|--duration|--timeout|--max-file-growth|--max-slab-growth-kb|--max-task-growth|--res-suffix)
                [ "$#" -ge 2 ] || return 2
                case "$1" in
                    --mode) STAB_MODE=$2 ;;
                    --processors) STAB_PROCESSORS=$2 ;;
                    --iterations) STAB_ITERATIONS=$2 ;;
                    --duration) STAB_DURATION=$2 ;;
                    --timeout) STAB_TIMEOUT=$2 ;;
                    --max-file-growth) STAB_MAX_FILE_GROWTH=$2 ;;
                    --max-slab-growth-kb) STAB_MAX_SLAB_GROWTH_KB=$2 ;;
                    --max-task-growth) STAB_MAX_TASK_GROWTH=$2 ;;
                    --res-suffix) STAB_RES_SUFFIX=$2 ;;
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

TESTNAME="Remoteproc_SSR_Stability_Validation"
suffix_valid=1
case "$STAB_RES_SUFFIX" in
    *[!A-Za-z0-9_-]*) suffix_valid=0 ;;
    ?*) TESTNAME="${TESTNAME}_$STAB_RES_SUFFIX" ;;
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
# cleanup
# Stop the QRTR watch and start the processor this run left stopped.
# Returns 1 when the processor could not be started again.
cleanup() {
    # A state write still blocked in the kernel is stopped before restoring.
    bounded_timeout_cancel || true
    qrtr_watch_stop
    [ -n "$OWNED_PATH" ] || return 0
    log_info "[SSR-STAB-CLEANUP] starting $OWNED_PATH again, state=$(get_remoteproc_state "$OWNED_PATH")"
    if remoteproc_restore_running "$OWNED_PATH" "$STAB_TIMEOUT" 1; then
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
log_info "[SSR-STAB-POLICY] mode=$STAB_MODE iterations=$STAB_ITERATIONS duration=${STAB_DURATION}s timeout=${STAB_TIMEOUT}s processors=${STAB_PROCESSORS:-auto} limits: files=+$STAB_MAX_FILE_GROWTH slab=+${STAB_MAX_SLAB_GROWTH_KB}kB tasks=+$STAB_MAX_TASK_GROWTH evidence=$RESULT_DIR"

case "$STAB_MODE" in
    stop-start|crash) ;;
    *) test_result_finish FAIL "--mode must be stop-start or crash" ;;
esac
is_decimal_in_range "$STAB_ITERATIONS" 1 1000 || test_result_finish FAIL "--iterations must be an integer from 1 to 1000"
is_decimal_in_range "$STAB_DURATION" 0 86400 || test_result_finish FAIL "--duration must be an integer from 0 to 86400"
is_decimal_in_range "$STAB_TIMEOUT" 1 600 || test_result_finish FAIL "--timeout must be an integer from 1 to 600"
is_decimal_in_range "$STAB_MAX_FILE_GROWTH" 0 1000000 || test_result_finish FAIL "--max-file-growth must be a non-negative integer"
is_decimal_in_range "$STAB_MAX_SLAB_GROWTH_KB" 0 10000000 || test_result_finish FAIL "--max-slab-growth-kb must be a non-negative integer"
is_decimal_in_range "$STAB_MAX_TASK_GROWTH" 0 100000 || test_result_finish FAIL "--max-task-growth must be a non-negative integer"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr wc readlink dmesg; then
    test_result_finish SKIP "$TESTNAME SKIP: SSR stability checks need image-provided awk, grep, sed, sort, tr, wc, readlink and dmesg"
fi
isroot || test_result_finish SKIP "$TESTNAME SKIP: restarting a remote processor requires root"
if ! qrtr_runtime_present || ! command -v python3 >/dev/null 2>&1; then
    test_result_finish SKIP "$TESTNAME SKIP: the QRTR server notifications are watched with python3 and AF_QIPCRTR, and this image lacks one of them"
fi

TARGETS="$RESULT_DIR/targets.tsv"
REJECTED="$RESULT_DIR/not_selected.tsv"
list_remoteproc_instances "$RESULT_DIR/remoteproc_inventory.log" || true
log_file_with_label "SSR-STAB-REMOTEPROC" "$RESULT_DIR/remoteproc_inventory.log" 20
running=$(remoteproc_select_restartable "$STAB_PROCESSORS" "$TARGETS.all" "$REJECTED")
select_rc=$?
[ "$select_rc" -eq 3 ] && test_result_finish FAIL "--processors accepts comma-separated remoteproc names only"
# A processor that Linux booted and that does not run is a failed boot or
# recovery of the image: it FAILs, and the run goes on with those that run.
remoteproc_record_boot_failures "$STAB_PROCESSORS" "$RESULT_DIR/boot_failures.tsv" || true
while IFS="$(printf '\t')" read -r rej_name rej_reason; do
    remoteproc_listed_in "$rej_name" "$RESULT_DIR/boot_failures.tsv" && continue
    rej_note=""
    remoteproc_listed_in "$rej_name" "$RESULT_DIR/boot_failures.tsv.undetermined" &&
        rej_note="; whether Linux booted it is undetermined, the kernel log no longer holds the boot"
    test_result_record SKIP "Requested processor $rej_name $rej_reason$rej_note"
done <"$REJECTED"
if [ "$select_rc" -ne 0 ]; then
    test_result_finish_skip_unless_failed "$TESTNAME SKIP: no selected remote processor is running with a writable state control, running=${running:-0}$REMOTEPROC_BOOT_SCAN_NOTE"
fi
: >"$TARGETS"
while IFS="$(printf '\t')" read -r t_path t_name t_device; do
    if [ "$STAB_MODE" = crash ] && ! remoteproc_crash_restartable "$t_path"; then
        test_result_record SKIP "processor=$t_name: crash recovery is not usable, $REMOTEPROC_CRASH_POLICY; the suite never changes these policies"
        continue
    fi
    printf '%s\t%s\t%s\n' "$t_path" "$t_name" "$t_device" >>"$TARGETS"
    remoteproc_rpmsg_channels "$t_path" >"$RESULT_DIR/$t_name.rpmsg_initial" 2>/dev/null || true
done <"$TARGETS.all"
[ -s "$TARGETS" ] ||
    test_result_finish_skip_unless_failed "$TESTNAME SKIP: no selected processor can be crash-restarted, see the SKIP lines above$REMOTEPROC_BOOT_SCAN_NOTE"
TARGET_NAMES=$(awk -F '\t' '{ printf "%s%s", sep, $2; sep = "," }' "$TARGETS")

ITERATIONS_TSV="$RESULT_DIR/iterations.tsv"
printf 'iteration\tprocessor\trestart_ms\tqrtr_back_ms\trpmsg_channels\tfile_handles\tsunreclaim_kb\tmem_available_kb\ttasks\n' >"$ITERATIONS_TSV"
BASE=$(system_resource_snapshot)
log_info "Resources at start: $BASE"
START_S=$(get_monotonic_seconds)
FIRST_FAIL=""
done_iterations=0
i=1
while [ "$i" -le "$STAB_ITERATIONS" ] && [ -z "$FIRST_FAIL" ]; do
    if [ "$STAB_DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - START_S)) -ge "$STAB_DURATION" ]; then
        log_info "Duration of ${STAB_DURATION}s reached after $done_iterations iterations"
        break
    fi
    exec 3<"$TARGETS"
    while IFS="$(printf '\t')" read -r t_path t_name t_device <&3; do
        r_dir="$RESULT_DIR/iteration-$i/$t_name"
        mkdir -p "$r_dir"
        r_label="iteration=$i processor=$t_name"
        remoteproc_rpmsg_channels "$t_path" >"$r_dir/rpmsg_before.log" || : >"$r_dir/rpmsg_before.log"
        remoteproc_q6v5_irq_snapshot "$t_path" "$r_dir/irq_before.log" || true
        if ! qrtr_watch_start "$r_dir/qrtr_events.log" $((STAB_TIMEOUT * 3 + 30)) "$LOOKUP_TIMEOUT"; then
            log_file_with_label "SSR-STAB-QRTR" "$r_dir/qrtr_events.log.err" 10
            FIRST_FAIL="$r_label: the QRTR watch could not start, artifact=$r_dir"
            break
        fi
        sed -n '1,/^WATCH begin/p' "$r_dir/qrtr_events.log" | grep -v '^WATCH' >"$r_dir/qrtr_topology_before.log"
        r_mark=$(kernel_log_mark) || {
            FIRST_FAIL="$r_label: the kernel log is unavailable"
            break
        }
        OWNED_PATH=$t_path
        remoteproc_restart "$t_path" "$STAB_MODE" "$STAB_TIMEOUT" "$r_dir" >"$r_dir/restart.log" 2>&1
        r_rc=$?
        kernel_log_since "$r_mark" "$r_dir/kernel.log" || : >"$r_dir/kernel.log"
        log_file_with_label_escaped "SSR-STAB-RESTART" "$r_dir/restart.log" 40
        if [ "$r_rc" -ne 0 ]; then
            qrtr_watch_stop
            kernel_log_select_lines "$r_dir/kernel.log" "remoteproc|$t_name|$t_device|sysmon|q6v5|fastrpc|pdr" >"$r_dir/processor_kernel.log" || true
            log_file_with_label_escaped "SSR-STAB-KERNEL" "$r_dir/processor_kernel.log" 60
            FIRST_FAIL="$r_label: the $STAB_MODE restart failed at step ${REMOTEPROC_RESTART_STEP:-unknown}, device=$t_device state=$(get_remoteproc_state "$t_path") artifact=$r_dir"
            break
        fi
        OWNED_PATH=""
        r_up=$REMOTEPROC_RESTART_UP_REQUEST_MS
        r_problems=""

        # Every server of the processor is deleted and registered again,
        # which is what QRTR clients, PDR among them (service 66), observe.
        r_nodes=$(qrtr_watch_event_nodes "$r_dir/qrtr_events.log" del | tr '\n' ' ')
        r_nodes=${r_nodes% }
        r_node=""
        r_qrtr=-
        case "$r_nodes" in
            '') ;;
            *' '*) r_problems="$r_problems servers-of-several-qrtr-nodes-deleted-($r_nodes)" ;;
            *) r_node=$r_nodes ;;
        esac
        r_rows=0
        r_pdr=0
        if [ -n "$r_node" ]; then
            qrtr_topology_node_rows "$r_dir/qrtr_topology_before.log" "$r_node" >"$r_dir/qrtr_rows.log" || : >"$r_dir/qrtr_rows.log"
            r_rows=$(wc -l <"$r_dir/qrtr_rows.log" | tr -d ' ')
            r_pdr=$(awk '$1 == 66' "$r_dir/qrtr_rows.log" | wc -l | tr -d ' ')
            while read -r q_service q_version q_instance; do
                qrtr_watch_event_ms "$r_dir/qrtr_events.log" del "$q_service" "$q_instance" "$r_node" >/dev/null ||
                    r_problems="$r_problems no-del-event-$q_service:$q_version:$q_instance"
            done <"$r_dir/qrtr_rows.log"
            if ! r_qrtr=$(qrtr_watch_wait_rows_back "$r_dir/qrtr_events.log" "$r_dir/qrtr_rows.log" \
                "$r_node" "$r_up" "$STAB_TIMEOUT"); then
                r_qrtr=-
                log_file_with_label "SSR-STAB-QRTR-NOT-BACK" "$r_dir/qrtr_rows.log.pending" 20
                r_problems="$r_problems qrtr-servers-not-back-in-${STAB_TIMEOUT}s"
            fi
        elif [ "$i" -gt 1 ] && [ -s "$RESULT_DIR/$t_name.qrtr_node" ]; then
            r_problems="$r_problems no-qrtr-server-deleted-though-node-$(cat "$RESULT_DIR/$t_name.qrtr_node")-hosted-servers-before"
        fi
        [ "$i" -eq 1 ] && [ -n "$r_node" ] && printf '%s\n' "$r_node" >"$RESULT_DIR/$t_name.qrtr_node"
        qrtr_watch_stop

        # Every RPMsg channel the processor had at the start of the run is
        # back, so no channel is lost over the iterations.
        r_channels=0
        if [ -s "$RESULT_DIR/$t_name.rpmsg_initial" ]; then
            if remoteproc_wait_rpmsg_channels "$t_path" "$RESULT_DIR/$t_name.rpmsg_initial" "$STAB_TIMEOUT" "$r_dir/rpmsg_after.log"; then
                r_channels=$(wc -l <"$r_dir/rpmsg_after.log" | tr -d ' ')
            else
                log_info "[SSR-STAB-RPMSG] at start: $(tr '\n' ' ' <"$RESULT_DIR/$t_name.rpmsg_initial")"
                log_info "[SSR-STAB-RPMSG] now: $(tr '\n' ' ' <"$r_dir/rpmsg_after.log")"
                r_problems="$r_problems rpmsg-channels-not-back"
            fi
        fi

        # Peers keep their servers.
        qrtr_capture_topology "$r_dir/qrtr_topology_after.log" "$LOOKUP_TIMEOUT" ||
            : >"$r_dir/qrtr_topology_after.log"
        qrtr_topology_missing_rows "$r_dir/qrtr_topology_before.log" "$r_dir/qrtr_topology_after.log" \
            "$r_node" >"$r_dir/peer_missing_rows.log" || : >"$r_dir/peer_missing_rows.log"
        if [ -s "$r_dir/peer_missing_rows.log" ]; then
            log_file_with_label "SSR-STAB-PEER-MISSING" "$r_dir/peer_missing_rows.log" 20
            r_problems="$r_problems peer-qrtr-servers-lost"
        fi

        kernel_log_since "$r_mark" "$r_dir/kernel.log" || : >"$r_dir/kernel.log"
        remoteproc_restart_problems "$r_dir/kernel.log" "$t_name" "$STAB_MODE" "$r_dir/irq_before.log" ||
            r_problems="$r_problems $REMOTEPROC_RESTART_PROBLEMS"
        r_snap=$(system_resource_snapshot)
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$i" "$t_name" "$REMOTEPROC_RESTART_MS" "$r_qrtr" "$r_channels" \
            "$(system_resource_field "$r_snap" file_handles)" "$(system_resource_field "$r_snap" sunreclaim_kb)" \
            "$(system_resource_field "$r_snap" mem_available_kb)" "$(system_resource_field "$r_snap" tasks)" >>"$ITERATIONS_TSV"
        r_detail="restart_ms=$REMOTEPROC_RESTART_MS qrtr_node=${r_node:-none} servers=$r_rows pdr_notifiers=$r_pdr qrtr_back_ms=$r_qrtr rpmsg_channels=$r_channels $REMOTEPROC_IRQ_DELTAS"
        if [ -n "$r_problems" ]; then
            log_file_with_label_escaped "SSR-STAB-SYSMON" "$r_dir/kernel.log.sysmon" 20
            log_file_with_label_escaped "SSR-STAB-STOP" "$r_dir/kernel.log.stop" 20
            log_file_with_label_escaped "SSR-STAB-KERNEL" "$r_dir/kernel.log.processor" 40
            log_file_with_label_escaped "SSR-STAB-FAULT" "$r_dir/kernel.log.faults" 60
            FIRST_FAIL="$r_label:$r_problems, $r_detail${REMOTEPROC_RESTART_EVIDENCE:+ first evidence: $REMOTEPROC_RESTART_EVIDENCE} artifact=$r_dir"
            break
        fi
        log_info "$r_label: $r_detail"
    done
    exec 3<&-
    [ -n "$FIRST_FAIL" ] && break
    done_iterations=$i
    # The first restart of a processor can allocate state that stays, so
    # resource growth is measured from the end of the first iteration.
    if [ "$i" -eq 1 ]; then
        BASE=$(system_resource_settled_snapshot 5 1)
        process_fd_counts "$RESULT_DIR/process_fds_baseline.log"
        log_info "Resource baseline after iteration 1 (minimum of 5 snapshots 1 s apart): $BASE"
        printf '%s %s\n' "$i" "$BASE" >"$RESULT_DIR/resource_series.log"
    else
        printf '%s %s\n' "$i" "$(system_resource_snapshot)" >>"$RESULT_DIR/resource_series.log"
    fi
    i=$((i + 1))
done
ELAPSED=$(($(get_monotonic_seconds) - START_S))

if [ -n "$FIRST_FAIL" ]; then
    test_result_record FAIL "First failing iteration: $FIRST_FAIL"
elif [ "$done_iterations" -eq 0 ]; then
    test_result_record FAIL "No iteration completed within the limits"
else
    test_result_record PASS "$done_iterations iterations in ${ELAPSED}s, each restarting $TARGET_NAMES in $STAB_MODE mode: every restart deleted and re-registered the processor's QRTR servers and PDR notifiers, restored its RPMsg channels, kept the peers' servers and logged no sysmon error or kernel fault"
fi

END_SNAP=$(system_resource_settled_snapshot 5 1)
log_info "Resources at end (minimum of 5 snapshots 1 s apart): $END_SNAP"
if [ -z "$FIRST_FAIL" ] && [ "$done_iterations" -le 1 ]; then
    log_info "Resource growth not judged: it is measured from the end of iteration 1 and $done_iterations iteration(s) ran"
fi
if [ -z "$FIRST_FAIL" ] && [ "$done_iterations" -gt 1 ]; then
    health=""
    # Unreclaimable slab: the trend over the per-iteration snapshots, so a
    # one-off allocation or release does not decide and a leak on every
    # restart does, even when the end value alone stays under the limit.
    slab_trend=$(system_resource_trend_growth sunreclaim_kb "$RESULT_DIR/resource_series.log" "$STAB_MAX_SLAB_GROWTH_KB" iteration)
    slab_rc=$?
    case "$slab_rc" in
        0) log_info "Unreclaimable slab trend: $slab_trend, limit ${STAB_MAX_SLAB_GROWTH_KB} kB" ;;
        1) health="$health unreclaimable slab grows steadily: $slab_trend (limit +${STAB_MAX_SLAB_GROWTH_KB} kB);" ;;
        *) log_info "Unreclaimable slab trend not judged: fewer than two increments after iteration 1, the end value is compared below" ;;
    esac
    for field in file_handles sunreclaim_kb tasks; do
        b=$(system_resource_field "$BASE" "$field")
        e=$(system_resource_field "$END_SNAP" "$field")
        case "$field" in
            file_handles) limit=$STAB_MAX_FILE_GROWTH ;;
            sunreclaim_kb) limit=$STAB_MAX_SLAB_GROWTH_KB ;;
            *) limit=$STAB_MAX_TASK_GROWTH ;;
        esac
        printf '%s\t%s\t%s\t%s\t%s\n' "$field" "$b" "$e" "$((e - b))" "$limit" >>"$RESULT_DIR/resources.tsv"
        if [ "$b" -ge 0 ] && [ "$e" -ge 0 ] && [ $((e - b)) -gt "$limit" ]; then
            health="$health $field $b -> $e (limit +$limit);"
        fi
    done
    if [ -n "$health" ]; then
        # Name the processes that hold more descriptors, and the restarts
        # after which the counters grew.
        process_fd_counts "$RESULT_DIR/process_fds_end.log"
        process_fd_growth "$RESULT_DIR/process_fds_baseline.log" "$RESULT_DIR/process_fds_end.log" >"$RESULT_DIR/process_fd_growth.log"
        log_file_with_label "SSR-STAB-FD-GROWTH" "$RESULT_DIR/process_fd_growth.log" 12
        log_file_with_label "SSR-STAB-ITERATIONS" "$ITERATIONS_TSV" 60
        test_result_record FAIL "Resources grew from iteration 1 to the end:$health see $RESULT_DIR/resources.tsv and $ITERATIONS_TSV"
    else
        test_result_record PASS "Resources stable from iteration 1 to the end: file handles $(system_resource_field "$BASE" file_handles) -> $(system_resource_field "$END_SNAP" file_handles), unreclaimable slab $(system_resource_field "$BASE" sunreclaim_kb) -> $(system_resource_field "$END_SNAP" sunreclaim_kb) kB, tasks $(system_resource_field "$BASE" tasks) -> $(system_resource_field "$END_SNAP" tasks), MemAvailable $(system_resource_field "$BASE" mem_available_kb) -> $(system_resource_field "$END_SNAP" mem_available_kb) kB"
    fi
fi
log_info "[SSR-STAB-FINAL] remoteproc states: $(remoteproc_state_summary)"
test_result_finish
