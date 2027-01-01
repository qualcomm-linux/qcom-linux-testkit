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

KPI_MODE=stop-start
KPI_PROCESSORS=""
KPI_SAMPLES=5
KPI_WARMUP=1
KPI_TIMEOUT=60
KPI_FASTRPC=auto
KPI_BIN_DIR=/usr/bin
KPI_MAX_RECOVERY_MS=""
KPI_RES_SUFFIX=""
LOOKUP_TIMEOUT=5

# usage
# Print the CLI contract to stdout.
usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --mode stop-start|crash  Restart through the state control (default) or a debugfs crash report" \
        "  --processors LIST        Comma-separated remoteproc names, default: every running processor except modem" \
        "  --samples N              Measured restarts per processor, 1-50, default: $KPI_SAMPLES" \
        "  --warmup N               Unmeasured restarts first, 0-5, default: $KPI_WARMUP" \
        "  --timeout SECONDS        Deadline of each step, 1-600, default: $KPI_TIMEOUT" \
        "  --fastrpc auto|0|1       Measure the first FastRPC transaction after a restart, default: auto" \
        "  --bin-dir DIR            Directory of fastrpc_test, default: $KPI_BIN_DIR" \
        "  --max-recovery-ms MS     Optional goal: FAIL a processor whose median recovery_ms is higher" \
        "  --res-suffix NAME        Appends _NAME to the result name, .res file and evidence directory" \
        "  -h, --help"
}

# parse_args <arguments...>
# Apply the CLI options. Returns 2 for a missing value or an unknown option.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --mode|--processors|--samples|--warmup|--timeout|--fastrpc|--bin-dir|--max-recovery-ms|--res-suffix)
                [ "$#" -ge 2 ] || return 2
                case "$1" in
                    --mode) KPI_MODE=$2 ;;
                    --processors) KPI_PROCESSORS=$2 ;;
                    --samples) KPI_SAMPLES=$2 ;;
                    --warmup) KPI_WARMUP=$2 ;;
                    --timeout) KPI_TIMEOUT=$2 ;;
                    --fastrpc) KPI_FASTRPC=$2 ;;
                    --bin-dir) KPI_BIN_DIR=$2 ;;
                    --max-recovery-ms) KPI_MAX_RECOVERY_MS=$2 ;;
                    --res-suffix) KPI_RES_SUFFIX=$2 ;;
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

TESTNAME="Remoteproc_SSR_Recovery_KPI"
suffix_valid=1
case "$KPI_RES_SUFFIX" in
    *[!A-Za-z0-9_-]*) suffix_valid=0 ;;
    ?*) TESTNAME="${TESTNAME}_$KPI_RES_SUFFIX" ;;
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
    log_info "[SSR-KPI-CLEANUP] starting $OWNED_PATH again, state=$(get_remoteproc_state "$OWNED_PATH")"
    if remoteproc_restore_running "$OWNED_PATH" "$KPI_TIMEOUT" 1; then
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
log_info "[SSR-KPI-POLICY] mode=$KPI_MODE samples=$KPI_SAMPLES warmup=$KPI_WARMUP timeout=${KPI_TIMEOUT}s processors=${KPI_PROCESSORS:-auto} fastrpc=$KPI_FASTRPC goal_max_recovery_ms=${KPI_MAX_RECOVERY_MS:-none} evidence=$RESULT_DIR"

case "$KPI_MODE" in
    stop-start|crash) ;;
    *) test_result_finish FAIL "--mode must be stop-start or crash" ;;
esac
case "$KPI_FASTRPC" in
    auto|0|1) ;;
    *) test_result_finish FAIL "--fastrpc must be auto, 0 or 1" ;;
esac
is_decimal_in_range "$KPI_SAMPLES" 1 50 || test_result_finish FAIL "--samples must be an integer from 1 to 50"
is_decimal_in_range "$KPI_WARMUP" 0 5 || test_result_finish FAIL "--warmup must be an integer from 0 to 5"
is_decimal_in_range "$KPI_TIMEOUT" 1 600 || test_result_finish FAIL "--timeout must be an integer from 1 to 600"
if [ -n "$KPI_MAX_RECOVERY_MS" ]; then
    is_decimal_in_range "$KPI_MAX_RECOVERY_MS" 1 999999 ||
        test_result_finish FAIL "--max-recovery-ms must be an integer from 1 to 999999"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort tr wc readlink dmesg uname; then
    test_result_finish SKIP "$TESTNAME SKIP: SSR KPI collection needs image-provided awk, grep, sed, sort, tr, wc, readlink, dmesg and uname"
fi
isroot || test_result_finish SKIP "$TESTNAME SKIP: restarting a remote processor requires root"

TARGETS="$RESULT_DIR/targets.tsv"
REJECTED="$RESULT_DIR/not_selected.tsv"
list_remoteproc_instances "$RESULT_DIR/remoteproc_inventory.log" || true
log_file_with_label "SSR-KPI-REMOTEPROC" "$RESULT_DIR/remoteproc_inventory.log" 20
running=$(remoteproc_select_restartable "$KPI_PROCESSORS" "$TARGETS" "$REJECTED")
select_rc=$?
[ "$select_rc" -eq 3 ] && test_result_finish FAIL "--processors accepts comma-separated remoteproc names only"
# A processor that Linux booted and that does not run is a failed boot or
# recovery of the image: it FAILs, and the run goes on with those that run.
remoteproc_record_boot_failures "$KPI_PROCESSORS" "$RESULT_DIR/boot_failures.tsv" || true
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

QRTR_WATCH=1
if ! qrtr_runtime_present || ! command -v python3 >/dev/null 2>&1; then
    QRTR_WATCH=0
    log_warn "QRTR or python3 is unavailable: qrtr_back_ms and pdr_back_ms are not measured"
fi
FASTRPC_READY=0
if [ "$KPI_FASTRPC" != 0 ]; then
    if [ -x "$KPI_BIN_DIR/fastrpc_test" ]; then
        FASTRPC_READY=1
        fastrpc_setup_runtime_layout
    elif [ "$KPI_FASTRPC" = 1 ]; then
        test_result_finish FAIL "$TESTNAME FAIL: --fastrpc 1 needs $KPI_BIN_DIR/fastrpc_test, which both multimedia images ship (fastrpc-tests in packagegroup-qcom-test-pkgs)"
    else
        log_info "fastrpc_test is not in $KPI_BIN_DIR: fastrpc_back_ms is not measured (fastrpc-tests is not installed)"
    fi
fi

KPI_COVERAGE_NOTE=""
[ "$QRTR_WATCH" -eq 1 ] || KPI_COVERAGE_NOTE=" (qrtr_back and pdr_back not measured: QRTR or python3 is unavailable)"

# Workload and build provenance.
{
    printf 'kernel\t%s\n' "$(uname -r)"
    printf 'machine\t%s\n' "$(tr -d '\000' </proc/device-tree/model 2>/dev/null || printf unknown)"
    printf 'image\t%s\n' "$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | tr -d '"')"
    printf 'mode\t%s\n' "$KPI_MODE"
    printf 'samples\t%s warm-up %s\n' "$KPI_SAMPLES" "$KPI_WARMUP"
    printf 'workload\tidle system, one processor restarted at a time\n'
} >"$RESULT_DIR/provenance.tsv"
while IFS="$(printf '\t')" read -r prov_key prov_value; do
    log_info "[provenance] $prov_key: $prov_value"
done <"$RESULT_DIR/provenance.tsv"

SAMPLES_TSV="$RESULT_DIR/kpi_samples.tsv"
KPI_TSV="$RESULT_DIR/kpi.tsv"
printf 'processor\tsample\tstop_ms\tstart_ms\tcrash_recovery_ms\tkernel_boot_ms\tqrtr_back_ms\tpdr_back_ms\trpmsg_back_ms\tfastrpc_back_ms\trecovery_ms\n' >"$SAMPLES_TSV"
printf 'processor\tmetric\tunit\tsamples\tmin\tmedian\tmax\n' >"$KPI_TSV"
aborted=0
exec 3<"$TARGETS"
while [ "$aborted" -eq 0 ] && IFS="$(printf '\t')" read -r t_path t_name t_device <&3; do
    t_dir="$RESULT_DIR/$t_name"
    mkdir -p "$t_dir"
    if [ "$KPI_MODE" = crash ] && ! remoteproc_crash_restartable "$t_path"; then
        test_result_record SKIP "processor=$t_name: crash recovery is not usable, $REMOTEPROC_CRASH_POLICY; the suite never changes these policies"
        continue
    fi
    t_domain=""
    if [ "$FASTRPC_READY" -eq 1 ]; then
        t_domain=$(name_to_domain "$t_name")
        if [ -n "$t_domain" ] && ! fastrpc_domain_endpoint_available "$t_domain"; then
            log_info "processor=$t_name has no FastRPC device node for domain $t_domain before the restart: fastrpc_back_ms is not measured"
            t_domain=""
        fi
    fi
    t_node=""
    t_sample=0
    t_total=$((KPI_WARMUP + KPI_SAMPLES))
    t_index=1
    while [ "$t_index" -le "$t_total" ]; do
        s_dir="$t_dir/restart-$t_index"
        mkdir -p "$s_dir"
        s_label="processor=$t_name restart=$t_index/$t_total"
        [ "$t_index" -gt "$KPI_WARMUP" ] && s_label="$s_label sample=$((t_index - KPI_WARMUP))"
        remoteproc_rpmsg_channels "$t_path" >"$s_dir/rpmsg_before.log" || : >"$s_dir/rpmsg_before.log"
        remoteproc_q6v5_irq_snapshot "$t_path" "$s_dir/irq_before.log" || true
        s_topology="$s_dir/qrtr_topology_before.log"
        s_watch=0
        if [ "$QRTR_WATCH" -eq 1 ] &&
           qrtr_watch_start "$s_dir/qrtr_events.log" $((KPI_TIMEOUT * 3 + 30)) "$LOOKUP_TIMEOUT"; then
            s_watch=1
            # The watch file starts with the listing before the restart.
            sed -n '1,/^WATCH begin/p' "$s_dir/qrtr_events.log" | grep -v '^WATCH' >"$s_topology"
        else
            [ "$QRTR_WATCH" -eq 1 ] && log_warn "$s_label: the QRTR watch could not start, see $s_dir/qrtr_events.log.err"
            : >"$s_topology"
        fi
        s_mark=$(kernel_log_mark) || test_result_finish FAIL "$TESTNAME FAIL: the kernel log is unavailable"
        OWNED_PATH=$t_path
        remoteproc_restart "$t_path" "$KPI_MODE" "$KPI_TIMEOUT" "$s_dir" >"$s_dir/restart.log" 2>&1
        s_rc=$?
        kernel_log_since "$s_mark" "$s_dir/kernel.log" || : >"$s_dir/kernel.log"
        log_file_with_label_escaped "SSR-KPI-RESTART" "$s_dir/restart.log" 40
        if [ "$s_rc" -ne 0 ]; then
            kernel_log_select_lines "$s_dir/kernel.log" "remoteproc|$t_name|$t_device|sysmon|q6v5|fastrpc|pdr" >"$s_dir/processor_kernel.log" || true
            log_file_with_label_escaped "SSR-KPI-KERNEL" "$s_dir/processor_kernel.log" 60
            test_result_record FAIL "$s_label: the $KPI_MODE restart failed at step ${REMOTEPROC_RESTART_STEP:-unknown}, device=$t_device state=$(get_remoteproc_state "$t_path") artifact=$s_dir"
            aborted=1
            break
        fi
        OWNED_PATH=""
        s_up=$REMOTEPROC_RESTART_UP_REQUEST_MS
        s_problems=""

        # QRTR servers and PDR notifiers of the processor, on the node whose
        # servers the name service deleted.
        s_qrtr=-
        s_pdr=-
        if [ "$s_watch" -eq 1 ]; then
            s_nodes=$(qrtr_watch_event_nodes "$s_dir/qrtr_events.log" del | tr '\n' ' ')
            s_nodes=${s_nodes% }
            case "$s_nodes" in
                '') log_info "$s_label: the name service deleted no server, so the processor hosts no QRTR server" ;;
                *' '*) s_problems="$s_problems servers-of-several-qrtr-nodes-deleted-($s_nodes)" ;;
                *)
                    [ -n "$t_node" ] && [ "$t_node" != "$s_nodes" ] &&
                        s_problems="$s_problems qrtr-node-changed-$t_node-to-$s_nodes"
                    t_node=$s_nodes
                    qrtr_topology_node_rows "$s_topology" "$t_node" >"$s_dir/qrtr_rows.log" || : >"$s_dir/qrtr_rows.log"
                    awk '$1 == 66' "$s_dir/qrtr_rows.log" >"$s_dir/pdr_rows.log"
                    s_qrtr=$(qrtr_watch_wait_rows_back "$s_dir/qrtr_events.log" "$s_dir/qrtr_rows.log" \
                        "$t_node" "$s_up" "$KPI_TIMEOUT") || s_qrtr=-
                    if [ "$s_qrtr" = - ]; then
                        log_file_with_label "SSR-KPI-QRTR-NOT-BACK" "$s_dir/qrtr_rows.log.pending" 20
                        s_problems="$s_problems qrtr-servers-not-back-in-${KPI_TIMEOUT}s"
                    elif [ -s "$s_dir/pdr_rows.log" ]; then
                        s_pdr=$(qrtr_watch_rows_back_ms "$s_dir/qrtr_events.log" "$s_dir/pdr_rows.log" "$t_node" "$s_up") || s_pdr=-
                    fi
                    ;;
            esac
        fi

        s_rpmsg=-
        if [ -s "$s_dir/rpmsg_before.log" ]; then
            if remoteproc_wait_rpmsg_channels "$t_path" "$s_dir/rpmsg_before.log" "$KPI_TIMEOUT" "$s_dir/rpmsg_after.log"; then
                s_rpmsg=$((REMOTEPROC_RPMSG_WAIT_END_MS - s_up))
            else
                s_problems="$s_problems rpmsg-channels-not-back"
                log_info "[SSR-KPI-RPMSG] before: $(tr '\n' ' ' <"$s_dir/rpmsg_before.log")"
                log_info "[SSR-KPI-RPMSG] after: $(tr '\n' ' ' <"$s_dir/rpmsg_after.log")"
            fi
        fi

        s_fastrpc=-
        if [ -n "$t_domain" ]; then
            if fastrpc_wait_transaction "$KPI_BIN_DIR" "$t_domain" "$KPI_TIMEOUT" "$s_dir/fastrpc" "$KPI_TIMEOUT" \
                -d "$t_domain" -t linux -U 0; then
                s_fastrpc=$((FASTRPC_WAIT_END_MS - s_up))
            else
                log_file_with_label_escaped "SSR-KPI-FASTRPC" "${FASTRPC_WAIT_LAST_LOG:-$s_dir/fastrpc/attempts.log}" 60
                s_problems="$s_problems fastrpc-domain-$t_domain-not-back-attempts-$FASTRPC_WAIT_ATTEMPTS"
            fi
        fi
        qrtr_watch_stop
        kernel_log_since "$s_mark" "$s_dir/kernel.log" || : >"$s_dir/kernel.log"

        remoteproc_restart_problems "$s_dir/kernel.log" "$t_name" "$KPI_MODE" "$s_dir/irq_before.log" ||
            s_problems="$s_problems $REMOTEPROC_RESTART_PROBLEMS"
        s_kernel=$REMOTEPROC_KERNEL_BOOT_MS
        s_irq=$REMOTEPROC_IRQ_DELTAS

        # Recovery: from the stop or crash request until the processor and
        # every measured client path were back.
        s_recovery=$REMOTEPROC_RESTART_MS
        for s_back in "$s_qrtr" "$s_rpmsg" "$s_fastrpc"; do
            [ "$s_back" = - ] && continue
            s_total_back=$((s_up - REMOTEPROC_RESTART_BEGIN_MS + s_back))
            [ "$s_total_back" -gt "$s_recovery" ] && s_recovery=$s_total_back
        done
        s_crash=-
        [ "$KPI_MODE" = crash ] && s_crash=$REMOTEPROC_RESTART_MS
        s_detail="stop_ms=$REMOTEPROC_STOP_MS start_ms=$REMOTEPROC_START_MS crash_recovery_ms=$s_crash kernel_boot_ms=$s_kernel qrtr_node=${t_node:-none} qrtr_back_ms=$s_qrtr pdr_back_ms=$s_pdr rpmsg_back_ms=$s_rpmsg fastrpc_back_ms=$s_fastrpc recovery_ms=$s_recovery $s_irq"
        if [ -n "$s_problems" ]; then
            log_file_with_label_escaped "SSR-KPI-SYSMON" "$s_dir/kernel.log.sysmon" 20
            log_file_with_label_escaped "SSR-KPI-STOP" "$s_dir/kernel.log.stop" 20
            log_file_with_label_escaped "SSR-KPI-KERNEL" "$s_dir/kernel.log.processor" 40
            log_file_with_label_escaped "SSR-KPI-FAULT" "$s_dir/kernel.log.faults" 60
            test_result_record FAIL "$s_label:$s_problems, $s_detail${REMOTEPROC_RESTART_EVIDENCE:+ first evidence: $REMOTEPROC_RESTART_EVIDENCE} artifact=$s_dir"
            aborted=1
            break
        fi
        log_info "$s_label: $s_detail"
        if [ "$t_index" -gt "$KPI_WARMUP" ]; then
            t_sample=$((t_sample + 1))
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$t_name" "$t_sample" \
                "$REMOTEPROC_STOP_MS" "$REMOTEPROC_START_MS" "$s_crash" "$s_kernel" "$s_qrtr" \
                "$s_pdr" "$s_rpmsg" "$s_fastrpc" "$s_recovery" >>"$SAMPLES_TSV"
        fi
        t_index=$((t_index + 1))
    done
    [ "$aborted" -eq 0 ] || break
    [ "$t_sample" -gt 0 ] || continue

    # Median, minimum and maximum per metric over the samples.
    t_summary=""
    t_column=3
    for t_metric in stop_ms start_ms crash_recovery_ms kernel_boot_ms qrtr_back_ms pdr_back_ms rpmsg_back_ms fastrpc_back_ms recovery_ms; do
        awk -F '\t' -v p="$t_name" -v c="$t_column" 'NR > 1 && $1 == p { print $c }' "$SAMPLES_TSV" >"$t_dir/$t_metric.values"
        t_column=$((t_column + 1))
        t_stats=$(numeric_min_median_max "$t_dir/$t_metric.values") || continue
        read -r t_count t_min t_median t_max <<EOF
$t_stats
EOF
        printf '%s\t%s\tms\t%s\t%.0f\t%.0f\t%.0f\n' "$t_name" "${t_metric%_ms}" "$t_count" "$t_min" "$t_median" "$t_max" >>"$KPI_TSV"
        t_summary="$t_summary ${t_metric%_ms}=$(printf '%.0f' "$t_median")"
        [ "$t_metric" = recovery_ms ] && t_recovery_median=$(printf '%.0f' "$t_median")
    done
    log_info "[SSR-KPI-TABLE] processor metric unit samples min median max"
    awk -F '\t' -v p="$t_name" '$1 == p' "$KPI_TSV" >"$t_dir/kpi.tsv"
    log_file_with_label "SSR-KPI-TABLE" "$t_dir/kpi.tsv" 20
    if [ -n "$KPI_MAX_RECOVERY_MS" ] && [ "$t_recovery_median" -gt "$KPI_MAX_RECOVERY_MS" ]; then
        test_result_record FAIL "processor=$t_name mode=$KPI_MODE: median recovery_ms $t_recovery_median is above the goal $KPI_MAX_RECOVERY_MS, medians in ms:$t_summary"
    else
        test_result_record PASS "processor=$t_name mode=$KPI_MODE samples=$t_sample, medians in ms:$t_summary$KPI_COVERAGE_NOTE"
    fi
done
exec 3<&-

log_info "[SSR-KPI-FINAL] remoteproc states: $(remoteproc_state_summary)"
log_info "KPI samples: $SAMPLES_TSV, summary: $KPI_TSV"
if [ "$aborted" -eq 1 ]; then
    log_info "Stopped at the first failed restart, evidence=$RESULT_DIR"
    test_result_finish FAIL
fi
test_result_finish
