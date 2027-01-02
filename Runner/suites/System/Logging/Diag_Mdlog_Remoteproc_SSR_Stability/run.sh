#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Stability: repeated remoteproc crash recovery with diag_mdlog logging,
# with per-cycle descriptor, thread and RSS samples of diag_mdlog and
# diag-router, judged per processor.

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

TESTNAME="Diag_Mdlog_Remoteproc_SSR_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"

ITERATIONS=10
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
        "  --iterations N        Crash/recover cycles per processor, 1-1000, default: 10, the leak gate needs 3 or more" \
        "  --processors LIST     Comma-separated remoteproc names, default: modem, else every running processor with recovery enabled" \
        "  --recovery-timeout S  Seconds to reach running again, 1-600, default: 60" \
        "  --growth-timeout S    Seconds for new diag_mdlog output, and the bound for the descriptor and thread counts to settle before a sample, 1-600, default: 30" \
        "  --qdss-mask MASK      Value for diag_mdlog -q, default: none (needs CoreSight tmc_etr0)" \
        "  --mask-file PATH      diag_mdlog -f mask file; with a mask file or list, no new output before or after a recovery is a FAIL, default: none" \
        "  --mask-list PATH      diag_mdlog -l mask list, exclusive with --mask-file, default: none" \
        "  --peripheral-mask M   diag_mdlog -p peripheral mask, default: none" \
        "  --crash-type N        remoteproc debugfs crash type 0 MMU, 1 watchdog, 2 fatal error, default: 1" \
        "  --file-size MB        diag_mdlog -s value, 1-4096, default: 20" \
        "  --file-count N        diag_mdlog -n value, 2-1000, default: 10" \
        "  --keep-logs 0|1       Keep the captured diag output after the run, default: 0" \
        "  --stop-timeout S      Seconds per stop signal for diag_mdlog, 1-120, default: 10" \
        "  -h, --help" \
        "Destructive: crashes remote processors. Run on a fresh boot of a board that can recover."
}

PARSE_ERROR=""
while [ "$#" -gt 0 ] && [ -z "$PARSE_ERROR" ]; do
    case "$1" in
        --iterations|--processors|--recovery-timeout|--growth-timeout|--qdss-mask|--mask-file|--mask-list|--peripheral-mask|--crash-type|--file-size|--file-count|--keep-logs|--stop-timeout)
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
HEALTH="$RESULT_DIR/health.tsv"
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

# health_sample_settled
# Reads the diag_mdlog and diag-router resource counts once a second until the
# descriptor and thread counts of both read the same twice in a row (diag-router
# reopens a peripheral's channels after "is now up"), for at most
# --growth-timeout seconds. Sets H_VALS and R_VALS ("fds threads rss_kb", or
# "- - -" without a live diag-router) and SETTLE_S. Returns 1 when the counts
# were still changing at the bound; the last read is kept.
health_sample_settled() {
    hss_prev=""
    SETTLE_S=0
    while :; do
        H_VALS=$(process_resource_sample "$MDLOG_PID") || H_VALS="0 0 0"
        R_VALS="- - -"
        if [ -n "$ROUTER_PID" ]; then
            R_VALS=$(process_resource_sample "$ROUTER_PID") || R_VALS="- - -"
        fi
        hss_cur="${H_VALS% *} ${R_VALS% *}"
        [ "$hss_cur" = "$hss_prev" ] && return 0
        [ "$SETTLE_S" -ge "$GROWTH_TIMEOUT" ] && return 1
        hss_prev=$hss_cur
        sleep 1
        SETTLE_S=$((SETTLE_S + 1))
    done
}
trap 'test_result_finish FAIL "$TESTNAME FAIL: interrupted by a signal"' HUP INT TERM

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"
log_info "[DSSR-POLICY] iterations=$ITERATIONS processors=${PROCESSORS:-auto} recovery_timeout=${RECOVERY_TIMEOUT}s growth_timeout=${GROWTH_TIMEOUT}s qdss_mask=${QDSS_MASK:-none} mask_file=${MASK_FILE:-none} mask_list=${MASK_LIST:-none} peripheral_mask=${PERIPHERAL_MASK:-none} crash_type=$CRASH_TYPE size=$FILE_SIZE count=$FILE_COUNT keep_logs=$KEEP_LOGS evidence=$RESULT_DIR"

is_decimal_in_range "$ITERATIONS" 1 1000 || test_result_finish FAIL "$TESTNAME FAIL: --iterations must be an integer from 1 to 1000, got '$ITERATIONS'"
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
printf 'sample\titer\tprocessor\tfds\tthreads\trss_kb\trouter_fds\trouter_threads\trouter_rss_kb\tsettle_s\n' >"$HEALTH"
SAMPLE=0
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
        SAMPLE=$((SAMPLE + 1))
        if ! health_sample_settled; then
            log_warn "[DSSR-HEALTH] $label: descriptor or thread counts still changing after ${SETTLE_S}s, the last read is recorded"
        fi
        # Word splitting into the six fields is intended.
        # shellcheck disable=SC2086
        set -- $H_VALS $R_VALS
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$SAMPLE" "$iter" "$t_name" "$1" "$2" "$3" "$4" "$5" "$6" "$SETTLE_S" >>"$HEALTH"
        log_info "[DSSR-HEALTH] $label: diag_mdlog fds=$1 threads=$2 rss_kb=$3 diag-router fds=$4 threads=$5 rss_kb=$6 (settled in ${SETTLE_S}s)"
    done <"$TARGETS"
    [ "$FAILED" -eq 0 ] && DONE_ITERS=$iter
    iter=$((iter + 1))
done

log_info "[DSSR-TABLE] recovery results:"
log_file_with_label DSSR-TABLE "$TABLE" 400
awk -F '\t' 'NR > 1 { print $2 }' "$TABLE" | sort -u >"$RESULT_DIR/processors.txt"
while IFS= read -r tn; do
    if summary=$(tsv_column_summary "$TABLE" 3 2="$tn" 8=PASS); then
        log_info "[DSSR-SUMMARY] $tn: recovery_s count/min/median/max/p90=$summary kernel_ms=$(tsv_column_summary "$TABLE" 4 2="$tn" 8=PASS || echo n/a)"
    fi
done <"$RESULT_DIR/processors.txt"

# Resource health, per processor: each sample is taken after one processor's
# recovery, once the counts read the same twice. A processor is compared only
# with itself, from its sample in iteration 2 to its last sample. Iteration 1
# is the warm-up, and its rows are left out: an early processor's iteration-1
# sample predates the first recovery of the later ones, whose one-time
# allocations would otherwise count against it. A count that differs by
# processor at sample time (diag-router reopens each peripheral's channels
# after "is now up") cancels. When diag_mdlog or diag-router gain
# max(2, intervals/3) or more descriptors or threads over a processor's span
# (about one per three of its cycles), the suite FAILs as a leak. The counts
# are per process, so a steady leak shows in every span. RSS is reported only.
log_file_with_label DSSR-HEALTH "$HEALTH" 400
if [ "$FAILED" -eq 0 ]; then
    if [ "$ITERATIONS" -lt 3 ]; then
        test_result_record SKIP "descriptor and thread leak gate needs --iterations 3 or more (one warm-up iteration plus two samples per processor), got $ITERATIONS"
    else
        GATED="$RESULT_DIR/health_after_warmup.tsv"
        GAINS="$RESULT_DIR/health_gain.txt"
        awk -F '\t' 'NR == 1 || $2 > 1' "$HEALTH" >"$GATED"
        if ! tsv_key_span_gain "$GATED" 3 4 5 6 7 8 >"$GAINS"; then
            test_result_record FAIL "no health sample was recorded after the warm-up iteration, see the DSSR-HEALTH lines"
        fi
        while read -r g_p g_n g_fd g_th g_rss g_rfd g_rth; do
            [ -n "$g_p" ] || continue
            if [ "$g_p" = "*" ]; then
                log_info "[DSSR-HEALTH-SUMMARY] all processors, first to last sample of iterations 2-$ITERATIONS ($g_n intervals): diag_mdlog fds=$g_fd threads=$g_th rss_kb=$g_rss, diag-router fds=$g_rfd threads=$g_rth"
                continue
            fi
            g_lim=$((g_n / 3))
            [ "$g_lim" -lt 2 ] && g_lim=2
            log_info "[DSSR-HEALTH-SUMMARY] $g_p: iteration 2 to $ITERATIONS sample ($g_n crash cycles after the warm-up iteration) diag_mdlog fds=$g_fd threads=$g_th rss_kb=$g_rss, diag-router fds=$g_rfd threads=$g_rth, limit $g_lim"
            g_bad=""
            for g_pair in "diag_mdlog:descriptors:$g_fd" "diag_mdlog:threads:$g_th" "diag-router:descriptors:$g_rfd" "diag-router:threads:$g_rth"; do
                g_val=${g_pair##*:}
                case "$g_val" in
                    ''|-|*[!0-9-]*) continue ;;
                esac
                g_what=${g_pair%:*}
                [ "$g_val" -ge "$g_lim" ] && g_bad="$g_bad${g_what%%:*} +$g_val ${g_what#*:}, "
            done
            g_bad=${g_bad%, }
            if [ -n "$g_bad" ]; then
                test_result_record FAIL "$g_p: across its $g_n crash cycles after the warm-up iteration the process counts grew: $g_bad (limit $g_lim, about one per three cycles; per-process counts, see DSSR-HEALTH for the sample where growth starts)"
            else
                test_result_record PASS "$g_p: resources stable over its $g_n crash cycles after the warm-up iteration: diag_mdlog fds $g_fd threads $g_th rss_kb $g_rss, diag-router fds $g_rfd threads $g_rth (limit $g_lim)"
            fi
        done <"$GAINS"
    fi
fi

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
