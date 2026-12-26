#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# KPI: remoteproc crash-to-running recovery time while diag_mdlog logs.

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
. "$TOOLS/lib_diag.sh"

TESTNAME="Diag_Mdlog_Remoteproc_SSR_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"

ITERATIONS=6
GOAL_MEDIAN_MS=""
PROCESSORS=""
RECOVERY_TIMEOUT=60
GROWTH_TIMEOUT=30
QDSS_MASK=
MASK_FILE=
MASK_LIST=
PERIPHERAL_MASK=
CRASH_TYPE=1
FILE_SIZE=20
FILE_COUNT=10
KEEP_LOGS=0
STOP_TIMEOUT=10
# Faults in these drivers are attributed to the crash recovery or to DIAG.
FAULT_REGEX='remoteproc|rproc|q6v5|qcom_sysmon|sysmon|qcom_common|rpmsg|glink|smp2p|qrtr|diag'

usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --iterations N        Crash/recover cycles per processor, 3-1000, default: 6, the first is a warm-up" \
        "  --processors LIST     Comma-separated remoteproc names, default: modem, else every running processor with recovery enabled" \
        "  --recovery-timeout S  Seconds to reach running again, 1-600, default: 60" \
        "  --growth-timeout S    Seconds for new diag_mdlog output, 1-600, default: 30" \
        "  --qdss-mask MASK      Value for diag_mdlog -q, default: none (needs CoreSight tmc_etr0)" \
        "  --mask-file PATH      diag_mdlog -f mask file; with a mask file or list, no new output before or after a recovery is a FAIL, default: none" \
        "  --mask-list PATH      diag_mdlog -l mask list, exclusive with --mask-file, default: none" \
        "  --peripheral-mask M   diag_mdlog -p peripheral mask, default: none" \
        "  --crash-type N        remoteproc debugfs crash type 0 MMU, 1 watchdog, 2 fatal error, default: 1" \
        "  --file-size MB        diag_mdlog -s value, 1-4096, default: 20" \
        "  --file-count N        diag_mdlog -n value, 2-1000, default: 10" \
        "  --keep-logs 0|1       Keep the captured diag output after the run, default: 0" \
        "  --stop-timeout S      Seconds per stop signal for diag_mdlog, 1-120, default: 10" \
        "  --goal-median-ms MS   Optional goal: FAIL when the median recovery of a processor exceeds MS, default: none" \
        "  -h, --help" \
        "Destructive: crashes remote processors. Run on a fresh boot of a board that can recover."
}

PARSE_ERROR=""
while [ "$#" -gt 0 ] && [ -z "$PARSE_ERROR" ]; do
    case "$1" in
        --iterations|--processors|--recovery-timeout|--growth-timeout|--qdss-mask|--mask-file|--mask-list|--peripheral-mask|--crash-type|--file-size|--file-count|--keep-logs|--stop-timeout|--goal-median-ms)
            if [ "$#" -lt 2 ]; then
                PARSE_ERROR="$1 needs a value"
                break
            fi
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --processors) PROCESSORS=$2 ;;
                --recovery-timeout) RECOVERY_TIMEOUT=$2 ;;
                --growth-timeout) GROWTH_TIMEOUT=$2 ;;
                --qdss-mask) QDSS_MASK=$2 ;;
                --mask-file) MASK_FILE=$2 ;;
                --mask-list) MASK_LIST=$2 ;;
                --peripheral-mask) PERIPHERAL_MASK=$2 ;;
                --crash-type) CRASH_TYPE=$2 ;;
                --file-size) FILE_SIZE=$2 ;;
                --file-count) FILE_COUNT=$2 ;;
                --keep-logs) KEEP_LOGS=$2 ;;
                --stop-timeout) STOP_TIMEOUT=$2 ;;
                --goal-median-ms) GOAL_MEDIAN_MS=$2 ;;
            esac
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            PARSE_ERROR="Unknown argument: $1"
            ;;
    esac
done

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
if [ -n "$PARSE_ERROR" ]; then
    usage >&2
    test_result_finish FAIL "$TESTNAME FAIL: $PARSE_ERROR, see --help"
fi
RESULT_DIR=$(test_create_run_directory "$SCRIPT_DIR/results/$TESTNAME") ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot create the evidence directory below $SCRIPT_DIR/results"

MDLOG_PID=""
ROUTER_PID=""
ROUTER_OWNED=0
ROUTER_LOG="$RESULT_DIR/diag_router.log"
MDLOG_ROOT="$RESULT_DIR/diag_out"
MDLOG_STDOUT="$RESULT_DIR/diag_mdlog.stdout.log"
TABLE="$RESULT_DIR/recovery_table.tsv"
PENDING_PATH=""

# cleanup
# Stops the diag_mdlog and diag-router this run started, returns a crashed processor that is
# still not running to running, and removes the captured diag output unless
# --keep-logs 1. Returns 1 when a processor could not be restored.
cleanup() {
    cleanup_rc=0
    if [ -n "$MDLOG_PID" ]; then
        log_info "[DSSR-CLEANUP] stopping diag_mdlog pid=$MDLOG_PID"
        diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT" || true
        MDLOG_PID=""
    fi
    if [ "$ROUTER_OWNED" = 1 ]; then
        log_info "[DSSR-CLEANUP] stopping the owned diag-router pid=$ROUTER_PID"
        diag_stop_router_pid "$ROUTER_PID" "$STOP_TIMEOUT" || true
        ROUTER_OWNED=0
    fi
    if [ -n "$PENDING_PATH" ]; then
        log_info "[DSSR-CLEANUP] $PENDING_PATH state=$(get_remoteproc_state "$PENDING_PATH")"
        if remoteproc_restore_running "$PENDING_PATH" "$RECOVERY_TIMEOUT" 1; then
            PENDING_PATH=""
        else
            log_fail "Could not return $PENDING_PATH to running, state=$(get_remoteproc_state "$PENDING_PATH")"
            cleanup_rc=1
        fi
    fi
    if [ "$KEEP_LOGS" != 1 ] && [ -d "$MDLOG_ROOT" ]; then
        rm -rf "$MDLOG_ROOT"
    fi
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME FAIL: interrupted by a signal"' HUP INT TERM

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
log_info "[DSSR-POLICY] goal_median_ms=${GOAL_MEDIAN_MS:-none} iterations=$ITERATIONS processors=${PROCESSORS:-auto} recovery_timeout=${RECOVERY_TIMEOUT}s growth_timeout=${GROWTH_TIMEOUT}s qdss_mask=${QDSS_MASK:-none} mask_file=${MASK_FILE:-none} mask_list=${MASK_LIST:-none} peripheral_mask=${PERIPHERAL_MASK:-none} crash_type=$CRASH_TYPE size=$FILE_SIZE count=$FILE_COUNT keep_logs=$KEEP_LOGS evidence=$RESULT_DIR"

is_decimal_in_range "$ITERATIONS" 3 1000 || test_result_finish FAIL "$TESTNAME FAIL: --iterations must be an integer from 3 to 1000 (one warm-up plus samples), got '$ITERATIONS'"
if [ -n "$GOAL_MEDIAN_MS" ]; then
    is_decimal_in_range "$GOAL_MEDIAN_MS" 1 3600000 || test_result_finish FAIL "$TESTNAME FAIL: --goal-median-ms must be an integer from 1 to 3600000, got '$GOAL_MEDIAN_MS'"
fi
is_decimal_in_range "$RECOVERY_TIMEOUT" 1 600 || test_result_finish FAIL "$TESTNAME FAIL: --recovery-timeout must be an integer from 1 to 600, got '$RECOVERY_TIMEOUT'"
is_decimal_in_range "$GROWTH_TIMEOUT" 1 600 || test_result_finish FAIL "$TESTNAME FAIL: --growth-timeout must be an integer from 1 to 600, got '$GROWTH_TIMEOUT'"
is_decimal_in_range "$FILE_SIZE" 1 4096 || test_result_finish FAIL "$TESTNAME FAIL: --file-size must be an integer from 1 to 4096, got '$FILE_SIZE'"
is_decimal_in_range "$FILE_COUNT" 2 1000 || test_result_finish FAIL "$TESTNAME FAIL: --file-count must be an integer from 2 to 1000, got '$FILE_COUNT'"
is_decimal_in_range "$STOP_TIMEOUT" 1 120 || test_result_finish FAIL "$TESTNAME FAIL: --stop-timeout must be an integer from 1 to 120, got '$STOP_TIMEOUT'"
case "$CRASH_TYPE" in
    0|1|2) ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: --crash-type must be 0, 1 or 2, got '$CRASH_TYPE'" ;;
esac
case "$KEEP_LOGS" in
    0|1) ;;
    *) test_result_finish FAIL "$TESTNAME FAIL: --keep-logs must be 0 or 1, got '$KEEP_LOGS'" ;;
esac
case "$QDSS_MASK" in
    *[!0-9A-Za-z]*) test_result_finish FAIL "$TESTNAME FAIL: --qdss-mask accepts letters and digits only, got '$QDSS_MASK'" ;;
esac
case "$PROCESSORS" in
    *[!A-Za-z0-9_,-]*) test_result_finish FAIL "$TESTNAME FAIL: --processors accepts comma-separated remoteproc names only, got '$PROCESSORS'" ;;
esac
case "$PERIPHERAL_MASK" in
    *[!0-9A-Fa-fxX]*) test_result_finish FAIL "$TESTNAME FAIL: --peripheral-mask accepts a decimal or 0x hexadecimal mask only, got '$PERIPHERAL_MASK'" ;;
esac
if [ -n "$MASK_FILE" ] && [ -n "$MASK_LIST" ]; then
    test_result_finish FAIL "$TESTNAME FAIL: set only one of --mask-file or --mask-list"
fi
# With an explicit mask file or list, diag_mdlog must produce data, so a
# logger that stays quiet before or after a recovery is a FAIL. Without one,
# diag_mdlog keeps the masks already set on the device, which may be none.
MASK_EXPLICIT=0
if [ -n "$MASK_FILE$MASK_LIST" ]; then
    MASK_EXPLICIT=1
    [ -r "$MASK_FILE$MASK_LIST" ] ||
        test_result_finish FAIL "$TESTNAME FAIL: the DIAG mask ${MASK_FILE:+file}${MASK_LIST:+list} '$MASK_FILE$MASK_LIST' is not readable"
fi

DIAG_MDLOG_PATH=$(command -v diag_mdlog 2>/dev/null || true)
if [ -z "$DIAG_MDLOG_PATH" ]; then
    test_result_finish SKIP "$TESTNAME SKIP: diag_mdlog is not installed on this image (it comes from libdiag-bin, which on Yocto only the overlay image adds through meta-qcom-distro qcom-multimedia-proprietary-image.bb), PATH=$PATH"
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort find wc dmesg; then
    test_result_finish SKIP "$TESTNAME SKIP: the run needs image-provided awk, grep, sed, sort, find, wc and dmesg"
fi
if [ "$(id -u 2>/dev/null || echo 1)" -ne 0 ]; then
    test_result_finish SKIP "$TESTNAME SKIP: crashing a remote processor and running diag_mdlog need root"
fi

# Discovery: every instance with its restartability evidence.
CAND="$RESULT_DIR/candidates.tsv"
remoteproc_crash_candidates >"$CAND" ||
    test_result_finish SKIP "$TESTNAME SKIP: no remoteproc instance is registered under ${REMOTEPROC_SYSFS_ROOT:-/sys/class/remoteproc}"
while IFS='	' read -r c_path _ c_name c_state c_rec c_dump c_crash; do
    log_info "[DSSR-REMOTEPROC] path=$c_path name=$c_name state=$c_state recovery=$c_rec coredump=$c_dump crash_control=$c_crash"
done <"$CAND"

TARGETS="$RESULT_DIR/targets.tsv"
: >"$TARGETS"
if [ -n "$PROCESSORS" ]; then
    # Split the comma list with parameter expansion, no IFS change.
    rest="$PROCESSORS,"
    while [ -n "$rest" ]; do
        want=${rest%%,*}
        rest=${rest#*,}
        [ -n "$want" ] || continue
        rows=$(remoteproc_crash_candidate_rows "$CAND" "$want")
        if [ -z "$rows" ]; then
            test_result_record SKIP "processor '$want' is not restartable, it needs state running, recovery enabled and a writable debugfs crash control, found: $(awk -F '\t' -v w="$want" '$3 == w { printf "state=%s recovery=%s crash_control=%s ", $4, $5, $7 }' "$CAND")"
        else
            printf '%s\n' "$rows" >>"$TARGETS"
        fi
    done
else
    rows=$(remoteproc_crash_candidate_rows "$CAND" modem)
    if [ -n "$rows" ]; then
        printf '%s\n' "$rows" >>"$TARGETS"
    else
        log_info "[DSSR-SELECTION] no restartable modem, using every running processor with recovery enabled"
        remoteproc_crash_candidate_rows "$CAND" >>"$TARGETS"
    fi
fi
if [ ! -s "$TARGETS" ]; then
    test_result_finish SKIP "$TESTNAME SKIP: no running remoteproc has recovery enabled and a writable debugfs crash control (debugfs mounted, CONFIG_REMOTEPROC debugfs), see the DSSR-REMOTEPROC lines"
fi
log_info "[DSSR-SELECTION] targets: $(awk -F '\t' '{ printf "%s%s", sep, $3; sep = "," }' "$TARGETS")"

existing=""
for ex_pid in $(diag_find_pids_by_name diag_mdlog); do
    # A zombie holds no DIAG peripheral.
    diag_pid_alive "$ex_pid" && existing="$existing$ex_pid "
done
if [ -n "$existing" ]; then
    test_result_finish SKIP "$TESTNAME SKIP: a diag_mdlog session is already active, pids=$existing, another owner holds the DIAG peripherals"
fi

# diag_mdlog reaches the remote peripherals through diag-router when the
# image ships one; that router must also survive every recovery.
diag_router_acquire "$ROUTER_LOG"
case $? in
    0)
        ROUTER_PID=$DIAG_ROUTER_PID
        ROUTER_OWNED=$DIAG_ROUTER_OWNED
        log_info "[DSSR-ROUTER] diag-router pid=$ROUTER_PID owned=$ROUTER_OWNED"
        ;;
    2)
        test_result_record SKIP "diag-router is neither running nor installed, so its survival across the recoveries is not checked; diag_mdlog connects on its own"
        ;;
    *)
        log_file_with_label diag-router "$ROUTER_LOG" 40
        test_result_finish FAIL "$TESTNAME FAIL: the installed diag-router started by this run exited within 5 s, see its output above"
        ;;
esac

# Start the owned logging session.
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_SIZE=$FILE_SIZE
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_FILE_COUNT=$FILE_COUNT
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_QDSS_MASK=$QDSS_MASK
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_MASK_FILE=$MASK_FILE
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_MASK_LIST=$MASK_LIST
# shellcheck disable=SC2034 # Read by diag_start_mdlog_session.
DIAG_PERIPHERAL_MASK=$PERIPHERAL_MASK
diag_start_mdlog_session normal "$MDLOG_ROOT" "$MDLOG_STDOUT" ||
    test_result_finish FAIL "$TESTNAME FAIL: cannot prepare the diag_mdlog output directory $MDLOG_ROOT"
MDLOG_PID=$DIAG_LAST_PID
sleep 3
if ! diag_pid_alive "$MDLOG_PID"; then
    MDLOG_PID=""
    log_file_with_label diag_mdlog "$MDLOG_STDOUT" 60
    if grep -qiE 'Session for peripheral mask .* is active with PID' "$MDLOG_STDOUT" 2>/dev/null; then
        test_result_finish SKIP "$TESTNAME SKIP: diag_mdlog reports another active session for its peripheral mask"
    fi
    test_result_finish FAIL "$TESTNAME FAIL: diag_mdlog exited during startup before any remote processor was crashed, see its output above"
fi

# Baseline: the output must grow without any crash before growth after a
# recovery can be required. A quiet logger is not a recovery defect.
base_bytes=$(diag_output_bytes "$MDLOG_ROOT")
GROWTH_REQUIRED=1
diag_wait_output_growth "$MDLOG_ROOT" "$base_bytes" "$GROWTH_TIMEOUT" "$MDLOG_PID"
case $? in
    0)
        test_result_record PASS "diag_mdlog pid=$MDLOG_PID logging with qdss mask ${QDSS_MASK:-none}, output $base_bytes -> $DIAG_OUTPUT_BYTES bytes in ${DIAG_GROWTH_WAIT_S}s before any crash"
        ;;
    2)
        MDLOG_PID=""
        log_file_with_label diag_mdlog "$MDLOG_STDOUT" 60
        test_result_finish FAIL "$TESTNAME FAIL: diag_mdlog exited before any remote processor was crashed, see its output above"
        ;;
    *)
        if [ "$MASK_EXPLICIT" -eq 1 ]; then
            log_file_with_label diag_mdlog "$MDLOG_STDOUT" 60
            test_result_finish FAIL "$TESTNAME FAIL: diag_mdlog wrote no new output in ${GROWTH_TIMEOUT}s before any crash (bytes=$base_bytes) although the mask ${MASK_FILE:+file}${MASK_LIST:+list} $MASK_FILE$MASK_LIST was applied, see its output above"
        fi
        GROWTH_REQUIRED=0
        test_result_record SKIP "diag_mdlog wrote no new output in ${GROWTH_TIMEOUT}s before any crash (bytes=$base_bytes) and no mask file or list was given, so logging continuity across each recovery is not asserted (pass --mask-file or --mask-list); liveness, recovery and kernel faults still are"
        ;;
esac

printf 'iter\tprocessor\trecovery_s\tkernel_ms\tbytes_before\tbytes_after\tgrowth_wait_s\tstatus\n' >"$TABLE"
FAILED=0
DONE_ITERS=0
iter=1
while [ "$iter" -le "$ITERATIONS" ] && [ "$FAILED" -eq 0 ]; do
    while IFS='	' read -r t_path _ t_name _ _ _ _; do
        [ -n "$t_name" ] || continue
        label="iter $iter/$ITERATIONS $t_name"
        edir="$RESULT_DIR/iter${iter}_$t_name"
        mkdir -p "$edir"
        before=$(diag_output_bytes "$MDLOG_ROOT")
        PENDING_PATH="$t_path"
        remoteproc_crash_recover "$t_path" "$RECOVERY_TIMEOUT" "$edir/kernel.log" "$CRASH_TYPE"
        rc=$?
        if [ "$rc" -ne 0 ]; then
            log_file_with_label "kernel-$t_name" "$edir/kernel.log" 60
            case "$rc" in
                1) why="not recovered within ${RECOVERY_TIMEOUT}s: the kernel log lacks 'handling crash' then 'remote processor $t_name is now up', or sysfs is not running" ;;
                2) why="the debugfs crash control disappeared" ;;
                *) why="the crash write of type $CRASH_TYPE failed or the kernel log is unreadable" ;;
            esac
            test_result_record FAIL "$label: $why, state=$(get_remoteproc_state "$t_path") artifact=$edir"
            printf '%s\t%s\t-\t-\t%s\t-\t-\tFAIL\n' "$iter" "$t_name" "$before" >>"$TABLE"
            FAILED=1
            break
        fi
        PENDING_PATH=""
        rec_s=$REMOTEPROC_RECOVERY_SECONDS
        rec_ms=$REMOTEPROC_RECOVERY_KERNEL_MS
        gw=-
        after=$(diag_output_bytes "$MDLOG_ROOT")
        grow_rc=0
        if [ "$GROWTH_REQUIRED" -eq 1 ]; then
            diag_wait_output_growth "$MDLOG_ROOT" "$before" "$GROWTH_TIMEOUT" "$MDLOG_PID"
            grow_rc=$?
            after=$DIAG_OUTPUT_BYTES
            gw=$DIAG_GROWTH_WAIT_S
        elif ! diag_pid_alive "$MDLOG_PID"; then
            grow_rc=2
        fi
        row="$iter	$t_name	$rec_s	$rec_ms	$before	$after	$gw"
        if [ "$grow_rc" -eq 2 ]; then
            log_file_with_label diag_mdlog "$MDLOG_STDOUT" 60
            test_result_record FAIL "$label: diag_mdlog pid=$MDLOG_PID exited after $t_name recovered in ${rec_s}s, see its output above"
            printf '%s\tFAIL\n' "$row" >>"$TABLE"
            MDLOG_PID=""
            FAILED=1
            break
        fi
        if [ "$grow_rc" -eq 1 ]; then
            log_file_with_label diag_mdlog "$MDLOG_STDOUT" 40
            test_result_record FAIL "$label: diag_mdlog output did not grow within ${GROWTH_TIMEOUT}s of the recovery although it grew before any crash: bytes_before=$before bytes_after=$after, logging stalled"
            printf '%s\tFAIL\n' "$row" >>"$TABLE"
            FAILED=1
            break
        fi
        if [ -n "$ROUTER_PID" ] && ! diag_pid_alive "$ROUTER_PID"; then
            [ "$ROUTER_OWNED" = 1 ] && log_file_with_label diag-router "$ROUTER_LOG" 40
            test_result_record FAIL "$label: diag-router pid=$ROUTER_PID exited during the $t_name recovery, diag_mdlog lost its route to the peripherals"
            printf '%s\tFAIL\n' "$row" >>"$TABLE"
            ROUTER_OWNED=0
            FAILED=1
            break
        fi
        # Only faults attributed to the exercised drivers count (FF01).
        kernel_log_since "$REMOTEPROC_LOG_MARK" "$edir/kernel.log" 2>/dev/null
        kernel_fault_report "$edir/kernel.log" "$FAULT_REGEX" "$edir" "the $t_name recovery"
        case $? in
            0)
                test_result_record FAIL "$label: kernel fault attributed to $FAULT_REGEX during the recovery, block printed above, artifact=$edir"
                printf '%s\tFAIL\n' "$row" >>"$TABLE"
                FAILED=1
                break
                ;;
            2)
                test_result_record FAIL "$label: the kernel log of the recovery window is unreadable, so a clean recovery cannot be claimed"
                printf '%s\tFAIL\n' "$row" >>"$TABLE"
                FAILED=1
                break
                ;;
        esac
        test_result_record PASS "$label: recovered in ${rec_s}s (kernel ${rec_ms} ms), diag_mdlog${ROUTER_PID:+ and diag-router} alive, output $before -> $after bytes (growth wait ${gw}s), no attributed kernel fault"
        printf '%s\tPASS\n' "$row" >>"$TABLE"
    done <"$TARGETS"
    [ "$FAILED" -eq 0 ] && DONE_ITERS=$iter
    iter=$((iter + 1))
done

log_info "[DSSR-TABLE] recovery results:"
log_file_with_label DSSR-TABLE "$TABLE" 400
# The KPI is the kernel-timestamped time from "handling crash" to "is now up"
# in milliseconds. Without kernel timestamps the monotonic seconds of the
# 1 s poll are used and the unit column says so. The first recovery of each
# processor is a warm-up and is not sampled.
KPI_TSV="$RESULT_DIR/kpi_results.tsv"
printf 'processor\tsamples\tmedian\tmin\tmax\tunit\n' >"$KPI_TSV"
awk -F '\t' 'NR > 1 { print $2 }' "$TABLE" | sort -u >"$RESULT_DIR/processors.txt"
if [ "$FAILED" -eq 0 ]; then
    while IFS= read -r tn; do
        samples="$RESULT_DIR/kpi_$tn.txt"
        awk -F '\t' -v n="$tn" '$2 == n && $8 == "PASS" { if (seen++) print ($4 == "-" ? "s:" $3 * 1000 : $4) }' "$TABLE" >"$samples"
        unit=ms_kernel
        if grep -q '^s:' "$samples"; then
            unit=ms_poll_1s
            sed 's/^s://' "$samples" >"$samples.tmp" && mv "$samples.tmp" "$samples"
        fi
        if ! summary=$(numeric_sample_summary "$samples"); then
            test_result_record FAIL "$tn: no recovery sample after the warm-up, see the DSSR-TABLE lines"
            continue
        fi
        # Word splitting into the four fields is intended.
        # shellcheck disable=SC2086
        set -- $summary
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$tn" "$1" "$2" "$3" "$4" "$unit" >>"$KPI_TSV"
        log_info "[DSSR-KPI] $tn: samples=$1 median=$2 min=$3 max=$4 unit=$unit goal_median_ms=${GOAL_MEDIAN_MS:-none}"
        if [ -n "$GOAL_MEDIAN_MS" ] && awk -v m="$2" -v g="$GOAL_MEDIAN_MS" 'BEGIN { exit !(m > g) }'; then
            test_result_record FAIL "$tn: median recovery ${2} ms exceeds the goal ${GOAL_MEDIAN_MS} ms over $1 samples ($unit)"
        else
            test_result_record PASS "$tn: median recovery ${2} ms over $1 samples (min $3, max $4, $unit)"
        fi
    done <"$RESULT_DIR/processors.txt"
fi
log_info "[DSSR-KPI] workload=diag_mdlog logging (qdss mask ${QDSS_MASK:-none}), crash type $CRASH_TYPE, warm-up=1 recovery per processor"
log_file_with_label DSSR-KPI "$KPI_TSV" 50
cp "$KPI_TSV" "$SCRIPT_DIR/results/${TESTNAME}_results.tsv" 2>/dev/null ||
    log_warn "Could not copy $KPI_TSV to $SCRIPT_DIR/results"

# Clean stop of the owned session.
if [ "$FAILED" -eq 0 ] && [ -n "$MDLOG_PID" ]; then
    diag_stop_pid "$MDLOG_PID" "$STOP_TIMEOUT"
    stop_rc=$?
    MDLOG_PID=""
    case "$stop_rc" in
        0) test_result_record PASS "diag_mdlog stopped cleanly on SIGINT after $DONE_ITERS iterations" ;;
        2) test_result_record PASS "diag_mdlog stopped after the SIGTERM fallback, it ignored SIGINT for ${STOP_TIMEOUT}s" ;;
        *)
            log_file_with_label diag_mdlog "$MDLOG_STDOUT" 40
            test_result_record FAIL "diag_mdlog needed SIGKILL or could not be stopped (rc=$stop_rc) after $DONE_ITERS iterations"
            ;;
    esac
    if grep -qiE 'segmentation fault|fatal error|failed to connect to socket|unable to connect to socket' "$MDLOG_STDOUT" 2>/dev/null; then
        log_file_with_label diag_mdlog "$MDLOG_STDOUT" 40
        test_result_record FAIL "diag_mdlog output reports a fatal error, see the lines above"
    fi
fi

# Without DIAG data the logging continuity was not judged: the PASS covers
# recovery, liveness and kernel faults only, and the verdict line says so.
if [ "$GROWTH_REQUIRED" -eq 0 ] && [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ] && [ "${TEST_RESULT_PASS_COUNT:-0}" -gt 0 ]; then
    test_result_finish PASS "$TESTNAME PASS: recovery, diag_mdlog${ROUTER_PID:+ and diag-router} liveness and kernel faults checked; logging continuity NOT validated, diag_mdlog produced no DIAG data without a mask (pass --mask-file or --mask-list)"
fi
test_result_finish
