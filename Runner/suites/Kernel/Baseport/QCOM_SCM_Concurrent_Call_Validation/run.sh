#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate concurrent SCM clients: several userspace workers, pinned to
# different CPUs, drive SCM calls at the same time through qcom_scm. Every
# operation must succeed, the SCM calls must be issued from several CPUs and
# all complete with a zero result, no call or waitqueue sleep may be left
# unfinished, and the kernel must log no SCM error, fault or hung task.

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
# shellcheck disable=SC1090,SC1091

TESTNAME="QCOM_SCM_Concurrent_Call_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
TRACE_INSTANCE=""
DLOAD_ORIG=""
WORKERS=""
ITERATIONS=25
WORKER_PIDS=""

usage() {
    cat <<USAGE
Usage: $0 [--workers N] [--iterations N] [--help]

Runs N workers in parallel, each pinned to its own online CPU, that write the
current qcom_scm download_mode back unchanged ITERATIONS times. Where efivarfs
is served by the TrustZone uefisecapp, two more workers read an EFI variable
at the same time, mixing QSEECOM calls with the download mode calls. The
qcom_scm tracepoints record every SCM call. Needs root. The download mode is
never changed.

  --workers N      download_mode workers (default: online CPUs, at most 8)
  --iterations N   writes per worker (default: $ITERATIONS)
USAGE
}

cleanup() {
    for pid in $WORKER_PIDS; do
        kill "$pid" 2>/dev/null || true
    done
    if [ -n "$TRACE_INSTANCE" ]; then
        tracefs_instance_remove "$TRACE_INSTANCE" || log_warn "Could not remove trace instance $TRACE_INSTANCE"
    fi
    if [ -n "$DLOAD_ORIG" ] && [ "$(cat "$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null)" != "$DLOAD_ORIG" ]; then
        printf '%s\n' "$DLOAD_ORIG" >"$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null ||
            log_warn "Could not restore download_mode $DLOAD_ORIG"
    fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

while [ "$#" -gt 0 ]; do
    case "$1" in
        --workers)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--workers needs a value"
            WORKERS=$2
            shift 2
            ;;
        --iterations)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--iterations needs a value"
            ITERATIONS=$2
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
case "$WORKERS" in
    ''|[1-9]|[1-9][0-9]) ;;
    *) test_result_finish FAIL "--workers must be 1..99, got '$WORKERS'" ;;
esac
case "$ITERATIONS" in
    [1-9]|[1-9][0-9]|[1-9][0-9][0-9]) ;;
    *) test_result_finish FAIL "--iterations must be 1..999, got '$ITERATIONS'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed cat mkdir rmdir head sort; then
    test_result_finish SKIP "Image-provided utilities for concurrent SCM call validation are unavailable (awk grep sed cat mkdir rmdir head sort)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

if [ "$(id -u 2>/dev/null)" != 0 ]; then
    test_result_finish SKIP "Tracing SCM calls and writing qcom_scm download_mode need root, run as root"
fi
node=$(dt_list_compatible_nodes qcom,scm 2>/dev/null | head -n 1)
if [ -z "$node" ]; then
    test_result_finish SKIP "The runtime device tree has no enabled qcom,scm firmware node, so this target makes no Qualcomm SCM calls"
fi
if ! dev=$(qcom_scm_device); then
    test_result_finish FAIL "The enabled qcom,scm node is not bound to the qcom_scm driver, so no SCM call can be made; QCOM_SCM_Driver_Validation reports the probe evidence"
fi
log_info "qcom_scm device: ${dev##*/}"
QCOM_SCM_PARAM_DIR=/sys/module/qcom_scm/parameters
if [ ! -w "$QCOM_SCM_PARAM_DIR/download_mode" ]; then
    test_result_finish SKIP "qcom_scm has no writable download_mode parameter at $QCOM_SCM_PARAM_DIR, so there is no userspace operation that makes SCM calls on this kernel"
fi
DLOAD_ORIG=$(cat "$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null)
if ! trace_root=$(tracefs_root); then
    test_result_finish SKIP "tracefs is not available (CONFIG_TRACING or the tracefs mount is missing), so SCM calls cannot be observed"
fi
for event in scm_smc_request scm_smc_done; do
    if [ ! -d "$trace_root/events/qcom_scm/$event" ]; then
        test_result_finish SKIP "The kernel has no qcom_scm:$event tracepoint under $trace_root/events, so SCM calls cannot be observed; the qcom_scm tracepoints come from drivers/firmware/qcom/qcom_scm_trace.h"
    fi
done

cpus=$(get_online_cpus 2>/dev/null | tr '\n' ' ')
ncpu=$(printf '%s\n' "$cpus" | awk '{ n += NF } END { print n + 0 }')
if [ -z "$WORKERS" ]; then
    WORKERS=$ncpu
    [ "$WORKERS" -le 8 ] || WORKERS=8
fi
[ "$WORKERS" -ge 1 ] || WORKERS=1
pin=1
command -v taskset >/dev/null 2>&1 || pin=0
[ "$pin" -eq 1 ] || log_warn "taskset is unavailable, workers are not pinned to CPUs and the scheduler places them"

if ! TRACE_INSTANCE=$(tracefs_instance_create "testkit-scm-conc-$$"); then
    TRACE_INSTANCE=""
    test_result_finish FAIL "Cannot create a private trace instance under $trace_root/instances, needed to record SCM calls without touching the global trace buffer"
fi
# Room for every call of every worker in each per-CPU buffer.
printf '4096\n' >"$TRACE_INSTANCE/buffer_size_kb" 2>/dev/null || true
events="qcom_scm/scm_smc_request qcom_scm/scm_smc_done"
for event in scm_waitq_sleep scm_waitq_resume scm_waitq_get_wq_ctx; do
    [ -d "$trace_root/events/qcom_scm/$event" ] && events="$events qcom_scm/$event"
done
# shellcheck disable=SC2086 # One word per event.
if ! bad=$(tracefs_instance_enable_events "$TRACE_INSTANCE" $events); then
    test_result_finish FAIL "Cannot enable tracepoint $bad in $TRACE_INSTANCE"
fi

expected=$(qcom_scm_download_mode_calls "$node" | tr '\n' ' ')
efivar_sel=0
efivar=$(qcom_uefisecapp_efivar 2>/dev/null) || efivar_sel=$?
[ "$efivar_sel" -eq 2 ] && log_info "qcom_qseecom_uefisecapp is bound but efivarfs lists no variable, the QSEECOM path is not exercised"
readers=0
[ -n "$efivar" ] && readers=2
log_info "Workers: $WORKERS download_mode writers x $ITERATIONS, $readers EFI variable readers; CPUs: $cpus"

download_worker() {
    dw_i=0
    while [ "$dw_i" -lt "$ITERATIONS" ]; do
        qcom_scm_download_mode_rewrite >/dev/null || echo "write $dw_i rc $?"
        dw_i=$((dw_i + 1))
    done
}

efivar_worker() {
    ew_i=0
    while [ "$ew_i" -lt "$ITERATIONS" ]; do
        cat "$efivar" >/dev/null 2>&1 || echo "read $ew_i failed"
        ew_i=$((ew_i + 1))
    done
}

mark=$(kernel_log_mark 2>/dev/null || true)
printf '1\n' >"$TRACE_INSTANCE/tracing_on"
w=0
for cpu in $cpus; do
    [ "$w" -lt "$WORKERS" ] || break
    (
        if [ "$pin" -eq 1 ]; then
            # A child's PPID is this subshell; $$ would be the test's PID.
            # shellcheck disable=SC2016 # Expanded by the child shell.
            sh -c 'echo "$PPID"' >"$OUT_DIR/worker-$w.pid"
            taskset -pc "$cpu" "$(cat "$OUT_DIR/worker-$w.pid")" >"$OUT_DIR/worker-$w.taskset" 2>&1 ||
                echo "pin to CPU $cpu failed" >>"$OUT_DIR/worker-$w.taskset"
        fi
        download_worker
    ) >"$OUT_DIR/worker-$w.log" 2>&1 &
    WORKER_PIDS="$WORKER_PIDS $!"
    w=$((w + 1))
done
while [ "$w" -lt "$WORKERS" ]; do
    download_worker >"$OUT_DIR/worker-$w.log" 2>&1 &
    WORKER_PIDS="$WORKER_PIDS $!"
    w=$((w + 1))
done
r=0
while [ "$r" -lt "$readers" ]; do
    efivar_worker >"$OUT_DIR/reader-$r.log" 2>&1 &
    WORKER_PIDS="$WORKER_PIDS $!"
    r=$((r + 1))
done
for pid in $WORKER_PIDS; do
    wait "$pid" 2>/dev/null || true
done
WORKER_PIDS=""
printf '0\n' >"$TRACE_INSTANCE/tracing_on"
cat "$TRACE_INSTANCE/trace" >"$OUT_DIR/trace.txt" 2>/dev/null || true
overruns=$(tracefs_instance_overruns "$TRACE_INSTANCE" 2>/dev/null || printf '0\n')
qcom_scm_trace_calls "$OUT_DIR/trace.txt" >"$OUT_DIR/calls.txt"
log_info "Recorded $(grep -c '^CALL ' "$OUT_DIR/calls.txt") completed SCM calls, see calls.txt"

failed_ops=$(cat "$OUT_DIR"/worker-*.log "$OUT_DIR"/reader-*.log 2>/dev/null | grep -c .)
if [ "$failed_ops" -gt 0 ]; then
    test_result_record FAIL "$failed_ops concurrent SCM-backed operation(s) failed: $(cat "$OUT_DIR"/worker-*.log "$OUT_DIR"/reader-*.log 2>/dev/null | head -n 1), see worker-*.log"
else
    test_result_record PASS "All $((WORKERS * ITERATIONS)) download_mode writes$( [ "$readers" -gt 0 ] && printf ' and %s EFI variable reads' "$((readers * ITERATIONS))") succeeded concurrently"
fi
if [ "$(cat "$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null)" != "$DLOAD_ORIG" ]; then
    test_result_record FAIL "download_mode changed from '$DLOAD_ORIG' to '$(cat "$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null)' although every write used its own value"
fi
if [ "${overruns:-0}" -gt 0 ]; then
    test_result_record FAIL "The trace instance dropped $overruns events, so the SCM call record is incomplete; lower --iterations"
fi

total=$((WORKERS * ITERATIONS))
for fnid in $expected; do
    n=$(awk -v f="$fnid" '$1 == "CALL" && $5 == f' "$OUT_DIR/calls.txt" | grep -c .)
    bad=$(awk -v f="$fnid" '$1 == "CALL" && $5 == f && ($6 != 0 || $7 != "0") { print "ret " $6 " status " $7; exit }' "$OUT_DIR/calls.txt")
    if [ "$n" -lt "$total" ]; then
        test_result_record FAIL "Only $n of at least $total SCM calls $fnid completed for $total download_mode writes, so calls were lost under concurrency; see calls.txt"
    elif [ -n "$bad" ]; then
        test_result_record FAIL "A concurrent SCM call $fnid failed ($bad), see calls.txt"
    else
        test_result_record PASS "$n SCM calls $fnid completed with kernel and firmware result 0"
    fi
done
if [ "$readers" -gt 0 ]; then
    n=$(awk '$1 == "CALL" && $4 == 48' "$OUT_DIR/calls.txt" | grep -c .)
    bad=$(awk '$1 == "CALL" && $4 == 48 && $6 != 0 { print $5 " ret " $6; exit }' "$OUT_DIR/calls.txt")
    if [ "$n" -lt "$((readers * ITERATIONS))" ]; then
        test_result_record FAIL "Only $n QSEECOM SCM calls completed for $((readers * ITERATIONS)) concurrent EFI variable reads"
    elif [ -n "$bad" ]; then
        test_result_record FAIL "A concurrent QSEECOM SCM call failed ($bad), see calls.txt"
    else
        test_result_record PASS "$n QSEECOM SCM calls for the concurrent EFI variable reads completed with kernel result 0"
    fi
fi

issuing=$(awk '$1 == "CALL" { print $2 }' "$OUT_DIR/calls.txt" | sort -un | tr '\n' ' ' | sed 's/ $//')
nissuing=$(printf '%s\n' "$issuing" | awk '{ n += NF } END { print n + 0 }')
if [ "$pin" -eq 1 ] && [ "$WORKERS" -ge 2 ] && [ "$ncpu" -ge 2 ]; then
    if [ "$nissuing" -ge 2 ]; then
        test_result_record PASS "SCM calls were issued from $nissuing CPUs: $issuing"
    else
        test_result_record FAIL "All SCM calls ran on CPU $issuing although $WORKERS workers were pinned to different CPUs"
    fi
else
    log_info "SCM calls were issued from CPU(s): $issuing"
fi

if grep -q '^PENDING ' "$OUT_DIR/calls.txt"; then
    test_result_record FAIL "SCM call(s) were issued but never completed: $(awk '/^PENDING / && n < 3 { printf "%s%s", sep, $0; sep = "; "; n++ }' "$OUT_DIR/calls.txt"), see calls.txt"
fi
if grep -q '^UNRESUMED ' "$OUT_DIR/calls.txt"; then
    test_result_record FAIL "SCM call(s) slept on the waitqueue and were never resumed: $(awk '/^UNRESUMED / && n < 3 { printf "%s%s", sep, $0; sep = "; "; n++ }' "$OUT_DIR/calls.txt")"
fi
log_info "SCM waitqueue: $(awk '$1 == "WAITQ" { print $2 " sleep(s), " $3 " resume(s)" }' "$OUT_DIR/calls.txt")"

if [ -n "$mark" ] && kernel_log_since "$mark" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    qcom_scm_log_errors "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/scm-errors.log" || true
    grep -iE 'blocked for more than|soft lockup|hung_task' "$OUT_DIR/kernel-during-test.log" >"$OUT_DIR/hangs.log" || true
    kernel_log_filter_faults "$OUT_DIR/kernel-during-test.log" 'qcom_scm|qseecom|qcuefi' >"$OUT_DIR/kernel-faults.log" || true
    if [ -s "$OUT_DIR/scm-errors.log" ]; then
        test_result_record FAIL "qcom_scm logged an error during the concurrent calls: $(head -n 1 "$OUT_DIR/scm-errors.log")"
    elif [ -s "$OUT_DIR/hangs.log" ]; then
        test_result_record FAIL "A task hung during the concurrent SCM calls: $(head -n 1 "$OUT_DIR/hangs.log")"
    elif [ -s "$OUT_DIR/kernel-faults.log" ]; then
        test_result_record FAIL "The kernel faulted in the SCM call path: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    else
        test_result_record PASS "The kernel logged no SCM error, fault or hung task during the concurrent calls"
    fi
else
    log_warn "Kernel log is unavailable, SCM errors during the concurrent calls were not checked"
fi

test_result_finish
