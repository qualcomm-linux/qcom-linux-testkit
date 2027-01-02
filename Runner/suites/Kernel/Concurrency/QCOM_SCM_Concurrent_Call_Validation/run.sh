#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate concurrent SCM clients: several userspace workers, pinned to
# different CPUs, drive SCM calls at the same time through qcom_scm. An
# atomic SCM call must be in flight together with another call where the
# image has a second SCM caller (EFI variable reads through a TrustZone
# uefisecapp client, or smcinvoke_client QTEE diagnostics), every operation
# must succeed, the
# SCM calls must be issued from several CPUs and all complete with a zero
# result, no call or waitqueue sleep may be left unfinished, and the kernel
# must log no SCM error, and no fault or hung task in the SCM call path.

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
WRITER_PIDS=""
WORKERS_STOP=""
SMCINVOKE_CLIENT_PATH="${SMCINVOKE_CLIENT:-}"
# Upper bound of one smcinvoke_client run, where timeout(1) is available.
READ_TIMEOUT=20
# An atomic call overlaps a running standard call by chance in proportion to
# the share of time a standard call is in flight; below this many expected
# overlaps, finding none says nothing about the kernel.
OVERLAP_FLOOR=5

usage() {
    cat <<USAGE
Usage: $0 [--workers N] [--iterations N] [--smcinvoke-client PATH] [--help]

Runs N workers in parallel, each pinned to its own online CPU, that write the
current qcom_scm download_mode back unchanged ITERATIONS times. The kernel
module parameter lock serializes those writes, so two more workers are an
independent SCM caller: they read an EFI variable where efivarfs is served by
a TrustZone uefisecapp client (QSEECOM or QTEE calls), otherwise, where QTEE
is bound, they run the MinkIPC diagnostic "smcinvoke_client -d 1" (QTEE
calls). The readers start first and read until the writers finish (at least
ITERATIONS times). The qcom_scm tracepoints record every SCM call, and an
atomic call must be in flight together with another call. The result is SKIP
without a second caller, with only standard calls (qcom_scm_lock serializes
them), or when fewer than $OVERLAP_FLOOR overlaps were expected by chance.
Needs root. The download mode is never changed.

  --workers N               download_mode workers (default: online CPUs, at most 8)
  --iterations N            writes per worker (default: $ITERATIONS)
  --smcinvoke-client PATH   smcinvoke_client to run (default: \$SMCINVOKE_CLIENT,
                            then PATH and the MinkIPC install directories)
USAGE
}

# Returns 1 when the trace instance or download_mode could not be restored,
# so the shared finalization records the FAIL. The state is cleared once
# handled, so the EXIT trap run after test_result_finish repeats nothing.
cleanup() {
    cleanup_rc=0
    # A worker forked just before a signal may not be in WORKER_PIDS yet (the
    # trap runs before $! is saved); the stop file ends its loop too.
    [ -z "$WORKERS_STOP" ] || : >"$WORKERS_STOP" 2>/dev/null || true
    for pid in $WORKER_PIDS; do
        kill "$pid" 2>/dev/null || true
    done
    if [ -n "$TRACE_INSTANCE" ]; then
        if ! tracefs_instance_remove "$TRACE_INSTANCE"; then
            log_warn "Could not remove trace instance $TRACE_INSTANCE"
            cleanup_rc=1
        fi
        TRACE_INSTANCE=""
    fi
    if [ -n "$DLOAD_ORIG" ] && [ "$(cat "$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null)" != "$DLOAD_ORIG" ]; then
        if ! printf '%s\n' "$DLOAD_ORIG" >"$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null; then
            log_warn "Could not restore download_mode $DLOAD_ORIG"
            cleanup_rc=1
        fi
    fi
    DLOAD_ORIG=""
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup EXIT
trap 'test_result_finish FAIL "Concurrent SCM call validation interrupted before the calls were checked"' HUP INT TERM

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
        --smcinvoke-client)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--smcinvoke-client needs a path"
            SMCINVOKE_CLIENT_PATH=$2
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

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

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
# The second caller: EFI variable reads where a TrustZone uefisecapp client
# serves efivarfs, otherwise QTEE diagnostics where QTEE is bound. reader_owner
# is the SMCCC owner of the calls they make: 48 for QSEECOM (TZ_APPS), 50 for
# QTEE object invocations (TRUSTED_OS, svc 0x06 qcom_scm_qtee_invoke_smc()).
reader=""
reader_owner=""
reader_calls=""
reader_ops=""
reader_gap=""
efivar_sel=0
efivar=$(qcom_uefisecapp_efivar qtee 2>/dev/null) || efivar_sel=$?
case "$efivar_sel" in
    0)
        reader=efivar
        reader_owner=48
        reader_calls="QSEECOM SCM calls (owner 48)"
        reader_ops="EFI variable reads"
        log_info "efivarfs is served by qcom_qseecom_uefisecapp, the readers read ${efivar##*/} (QSEECOM calls)"
        ;;
    4)
        reader=efivar
        reader_owner=50
        reader_calls="QTEE SCM calls (owner 50, svc 06)"
        reader_ops="EFI variable reads"
        log_info "efivarfs is served by the QTEE client qcom-tee-uefisecapp, the readers read ${efivar##*/} (QTEE object invocations)"
        ;;
    2) log_info "A uefisecapp client is bound but efivarfs lists no variable, no EFI variable reader" ;;
    3) log_info "The TrustZone uefisecapp client device exists but its driver is not bound (efivars already registered, probe -16), so efivarfs is served by the EFI runtime services, whose TrustZone calls bypass qcom_scm" ;;
esac
smcinvoke=""
if [ -z "$reader" ] && qcom_qtee_bound; then
    if ! smcinvoke=$(minkipc_smcinvoke_client_path "$SMCINVOKE_CLIENT_PATH"); then
        [ -z "$SMCINVOKE_CLIENT_PATH" ] ||
            test_result_finish FAIL "smcinvoke_client '$SMCINVOKE_CLIENT_PATH' from --smcinvoke-client or SMCINVOKE_CLIENT is not an executable file"
        reader_gap="QTEE is bound (qcomtee driver) but smcinvoke_client is not installed (MinkIPC unit tests, package minkipc); install it or pass --smcinvoke-client PATH"
    elif [ ! -e /dev/tee0 ]; then
        # libminkadaptor opens /dev/tee0 for the QTEE root object.
        reader_gap="QTEE is bound (qcomtee driver) but /dev/tee0, which smcinvoke_client opens, does not exist"
        smcinvoke=""
    else
        reader=smcinvoke
        reader_owner=50
        reader_calls="QTEE SCM calls (owner 50, svc 06)"
        reader_ops="smcinvoke_client -d 1 runs"
        log_info "QTEE is bound, the readers run $smcinvoke -d 1 (IDiagnostics_queryHeapInfo, no TA load), whose QTEE object invocations are standard SCM calls"
    fi
fi
[ -z "$reader_gap" ] || log_warn "$reader_gap"
readers=0
[ -n "$reader" ] && readers=2
rd_timeout=0
if [ "$reader" = smcinvoke ]; then
    if command -v timeout >/dev/null 2>&1 && timeout 5 true >/dev/null 2>&1; then
        rd_timeout=1
        log_info "Each smcinvoke_client run is limited to $READ_TIMEOUT s with timeout(1)"
    else
        log_warn "timeout(1) is unavailable, smcinvoke_client runs are not individually time-limited"
    fi
fi
log_info "Workers: $WORKERS download_mode writers x $ITERATIONS, $readers readers (${reader:-none}); CPUs: $cpus"

download_worker() {
    dw_i=0
    while [ "$dw_i" -lt "$ITERATIONS" ] && [ ! -e "$WORKERS_STOP" ]; do
        qcom_scm_download_mode_rewrite >/dev/null || echo "write $dw_i rc $?"
        dw_i=$((dw_i + 1))
    done
}

# reader_worker <count-file> <ready-file> <client-output-file>
# Read until the writers are done, at least ITERATIONS times after they start
# and at most READ_LIMIT times. A read is one EFI variable read or one
# "smcinvoke_client -d 1" run, which must exit 0 and print "TEST PASSED!".
# The ready file is created after the first read, so the writers start once
# the readers are making SCM calls. Prints one line per failed read, keeps
# the output of the first failed client run and saves the number of reads.
reader_worker() {
    rw_i=0
    rw_pre=0
    rw_failed=0
    while [ ! -e "$WORKERS_STOP" ]; do
        rw_rc=0
        rw_why=""
        case "$reader" in
            efivar)
                cat "$efivar" >/dev/null 2>&1 || rw_rc=$?
                ;;
            smcinvoke)
                if [ "$rd_timeout" -eq 1 ]; then
                    timeout "$READ_TIMEOUT" "$smcinvoke" -d 1 >"$3" 2>&1 || rw_rc=$?
                else
                    "$smcinvoke" -d 1 >"$3" 2>&1 || rw_rc=$?
                fi
                if [ "$rw_rc" -eq 124 ] && [ "$rd_timeout" -eq 1 ]; then
                    rw_why=", timed out after $READ_TIMEOUT s"
                elif [ "$rw_rc" -eq 0 ] && ! grep -Fq 'TEST PASSED!' "$3"; then
                    rw_rc=255
                    rw_why=", exit 0 without TEST PASSED!"
                fi
                ;;
        esac
        if [ "$rw_rc" -ne 0 ]; then
            echo "read $((rw_pre + rw_i)) failed rc $rw_rc$rw_why"
            if [ "$reader" = smcinvoke ] && [ "$rw_failed" -eq 0 ]; then
                cp "$3" "$3.first-failure" 2>/dev/null || true
            fi
            rw_failed=1
        fi
        if [ ! -e "$WRITERS_GO" ]; then
            rw_pre=$((rw_pre + 1))
            [ "$rw_pre" -gt 1 ] || : >"$2"
            continue
        fi
        rw_i=$((rw_i + 1))
        [ "$rw_i" -ge "$ITERATIONS" ] || continue
        [ ! -e "$WRITERS_DONE" ] || break
        [ "$rw_i" -lt "$READ_LIMIT" ] || break
    done
    printf '%s\n' "$((rw_pre + rw_i))" >"$1"
}
WORKERS_STOP="$OUT_DIR/workers.stop"
WRITERS_GO="$OUT_DIR/writers.go"
WRITERS_DONE="$OUT_DIR/writers.done"
READ_LIMIT=$((ITERATIONS * 40))

mark=$(kernel_log_mark 2>/dev/null || true)
printf '1\n' >"$TRACE_INSTANCE/tracing_on"
# The readers start first, so the download_mode calls run while the readers'
# SCM calls are being made; the writers wait for the first read of each, at
# most 10 s.
r=0
while [ "$r" -lt "$readers" ]; do
    reader_worker "$OUT_DIR/reader-$r.count" "$OUT_DIR/reader-$r.ready" "$OUT_DIR/reader-$r.client.out" >"$OUT_DIR/reader-$r.log" 2>&1 &
    WORKER_PIDS="$WORKER_PIDS $!"
    r=$((r + 1))
done
polls=0
while [ "$readers" -gt 0 ]; do
    ready=0
    r=0
    while [ "$r" -lt "$readers" ]; do
        [ ! -e "$OUT_DIR/reader-$r.ready" ] || ready=$((ready + 1))
        r=$((r + 1))
    done
    [ "$ready" -lt "$readers" ] || break
    if [ "$polls" -ge 100 ]; then
        log_warn "Only $ready of $readers readers ($reader) completed a read within 10 s, starting the writers anyway"
        break
    fi
    sleep 0.1 2>/dev/null || sleep 1
    polls=$((polls + 1))
done
: >"$WRITERS_GO"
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
    WRITER_PIDS="$WRITER_PIDS $!"
    WORKER_PIDS="$WORKER_PIDS $!"
    w=$((w + 1))
done
while [ "$w" -lt "$WORKERS" ]; do
    download_worker >"$OUT_DIR/worker-$w.log" 2>&1 &
    WRITER_PIDS="$WRITER_PIDS $!"
    WORKER_PIDS="$WORKER_PIDS $!"
    w=$((w + 1))
done
for pid in $WRITER_PIDS; do
    wait "$pid" 2>/dev/null || true
done
: >"$WRITERS_DONE"
for pid in $WORKER_PIDS; do
    wait "$pid" 2>/dev/null || true
done
WORKER_PIDS=""
reads=0
r=0
while [ "$r" -lt "$readers" ]; do
    n=$(cat "$OUT_DIR/reader-$r.count" 2>/dev/null || printf '0\n')
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    reads=$((reads + n))
    r=$((r + 1))
done
# qcomtee releases a closed client's QTEE objects from its qcomtee_wq worker
# after the process exits; let those calls finish so none is left PENDING.
[ "$reader_owner" != 50 ] || sleep 1
printf '0\n' >"$TRACE_INSTANCE/tracing_on"
cat "$TRACE_INSTANCE/trace" >"$OUT_DIR/trace.txt" 2>/dev/null || true
overruns=$(tracefs_instance_overruns "$TRACE_INSTANCE" 2>/dev/null || printf '0\n')
qcom_scm_trace_calls "$OUT_DIR/trace.txt" >"$OUT_DIR/calls.txt"
log_info "Recorded $(grep -c '^CALL ' "$OUT_DIR/calls.txt") completed SCM calls, see calls.txt"

failed_ops=$(cat "$OUT_DIR"/worker-*.log "$OUT_DIR"/reader-*.log 2>/dev/null | grep -c .)
if [ "$failed_ops" -gt 0 ]; then
    first_failure=$(cat "$OUT_DIR"/worker-*.log "$OUT_DIR"/reader-*.log 2>/dev/null | head -n 1)
    for out in "$OUT_DIR"/reader-*.client.out.first-failure; do
        [ -f "$out" ] || continue
        log_info "First failed smcinvoke_client run (${out##*/}):"
        head -n 20 "$out" | while IFS= read -r line; do
            log_info "[smcinvoke_client] $line"
        done
        break
    done
    test_result_record FAIL "$failed_ops concurrent SCM-backed operation(s) failed: $first_failure, see worker-*.log and reader-*.log"
else
    test_result_record PASS "All $((WORKERS * ITERATIONS)) download_mode writes$( [ "$readers" -gt 0 ] && printf ' and %s %s' "$reads" "$reader_ops") from parallel workers succeeded"
fi
if [ "$(cat "$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null)" != "$DLOAD_ORIG" ]; then
    test_result_record FAIL "download_mode changed from '$DLOAD_ORIG' to '$(cat "$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null)' although every write used its own value"
fi
if [ "${overruns:-0}" -gt 0 ]; then
    test_result_record FAIL "The trace instance dropped $overruns events, so the SCM call record is incomplete; lower --iterations"
fi

total=$((WORKERS * ITERATIONS))
# The download_mode calls are SIP calls (owner 2); QTEE's callback response
# is also svc:cmd 06:01, under owner 50.
for fnid in $expected; do
    n=$(awk -v f="$fnid" '$1 == "CALL" && $4 == 2 && $5 == f' "$OUT_DIR/calls.txt" | grep -c .)
    bad=$(awk -v f="$fnid" '$1 == "CALL" && $4 == 2 && $5 == f && ($6 != 0 || $7 != "0") { print "ret " $6 " status " $7; exit }' "$OUT_DIR/calls.txt")
    if [ "$n" -lt "$total" ]; then
        test_result_record FAIL "Only $n of at least $total SCM calls $fnid completed for $total download_mode writes, so calls were lost under concurrency; see calls.txt"
    elif [ -n "$bad" ]; then
        test_result_record FAIL "A concurrent SCM call $fnid failed ($bad), see calls.txt"
    else
        test_result_record PASS "$n SCM calls $fnid completed with kernel and firmware result 0"
    fi
done
if [ "$readers" -gt 0 ]; then
    # QSEECOM (owner 48) calls carry the app's result in the status register,
    # so only the kernel result is checked; qcomtee treats any non-zero QTEE
    # status (owner 50, svc 06) as a failed invocation, so it is checked too.
    n=$(awk -v o="$reader_owner" '$1 == "CALL" && $4 == o && (o != 50 || $5 ~ /^06:/)' "$OUT_DIR/calls.txt" | grep -c .)
    bad=$(awk -v o="$reader_owner" '$1 == "CALL" && $4 == o && (o != 50 || $5 ~ /^06:/) && ($6 != 0 || (o == 50 && $7 != "0")) { print $5 " ret " $6 " status " $7; exit }' "$OUT_DIR/calls.txt")
    if [ "$n" -lt "$reads" ] || [ "$reads" -lt "$((readers * ITERATIONS))" ]; then
        test_result_record FAIL "Only $n $reader_calls completed for $reads concurrent $reader_ops (at least $((readers * ITERATIONS)) reads expected, each making at least one call)"
    elif [ -n "$bad" ]; then
        test_result_record FAIL "One of the concurrent $reader_calls failed ($bad), see calls.txt"
    else
        test_result_record PASS "$n $reader_calls for the concurrent $reader_ops completed with kernel result 0$( [ "$reader_owner" = 50 ] && printf ' and QTEE status 0')"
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

# The concurrency itself: an atomic SCM call, which takes no qcom_scm_lock,
# in flight together with another call. Standard calls that look overlapped
# are the qcom_scm_lock handoff (scm_smc_done is traced after the unlock), so
# they are logged but not counted.
# shellcheck disable=SC2046 # Split the OVERLAP and OPPORTUNITY fields.
set -- $(awk '$1 == "OVERLAP" { print $2, $3, $4, $5, $6 }' "$OUT_DIR/calls.txt")
max_inflight=${1:-0}
overlapped=${2:-0}
first_ts=${3:--}
first_set=${4:--}
std_overlapped=${5:-0}
# shellcheck disable=SC2046
set -- $(awk '$1 == "OPPORTUNITY" { print $2, $3, $4 }' "$OUT_DIR/calls.txt")
in_span=${1:-0}
span_s=${2:-0}
busy_s=${3:-0}
likely=$(awk -v n="$in_span" -v s="$span_s" -v b="$busy_s" 'BEGIN { printf "%.1f\n", (s > 0 ? n * b / s : 0) }')
fast_calls=$(awk '$1 == "CALL" && $8 == "fast"' "$OUT_DIR/calls.txt" | grep -c .)
log_info "SCM call overlap: $overlapped call(s) started while another was in flight with an atomic call among them, at most $max_inflight at once, first at $first_ts s ($first_set); $std_overlapped standard call(s) started at the qcom_scm_lock handoff, not counted"
log_info "SCM overlap opportunity: $in_span of $fast_calls atomic call(s) were requested in the ${span_s} s from the first standard request to the last standard done, a standard call was in flight for ${busy_s} s of it, so $likely overlap(s) were expected by chance (verdict floor $OVERLAP_FLOOR)"
no_overlap=""
if [ "$max_inflight" -ge 2 ]; then
    test_result_record PASS "Up to $max_inflight SCM calls were in flight at once with an atomic call among them, $overlapped call(s) started while another was in flight (first at $first_ts s: $first_set)"
elif [ "$readers" -gt 0 ] && [ "$fast_calls" -gt 0 ] &&
    awk -v e="$likely" -v f="$OVERLAP_FLOOR" 'BEGIN { exit !(e >= f) }'; then
    test_result_record FAIL "No atomic SCM call overlapped another call, although $in_span atomic download_mode call(s) were requested while the $reader_ops made standard calls, one in flight for ${busy_s} of ${span_s} s, so $likely overlap(s) were expected (floor $OVERLAP_FLOOR); atomic calls take no qcom_scm_lock, so they appear serialized with the standard calls, see trace.txt"
elif [ "$readers" -gt 0 ] && [ "$fast_calls" -gt 0 ]; then
    no_overlap="The $reader_ops and the atomic download_mode calls did not run at the same time enough to judge: $in_span atomic call(s) inside the ${span_s} s of standard calls, $likely overlap(s) expected by chance, fewer than $OVERLAP_FLOOR; raise --iterations"
elif [ "$readers" -gt 0 ]; then
    no_overlap="No atomic SCM call was traced: the $reader_ops and the download_mode writes (calls ${expected% }) made only standard SCM calls, which qcom_scm_lock serializes, so no SCM call could be in flight together with an atomic one"
    [ "$std_overlapped" -eq 0 ] || no_overlap="$no_overlap; the $std_overlapped overlapping standard call record(s) are the lock handoff, scm_smc_done is traced after the unlock"
elif [ -n "$reader_gap" ]; then
    no_overlap="No two SCM calls were in flight at once: the module parameter lock serializes the download_mode writes (kernel/params.c param_attr_store), no uefisecapp client serves efivarfs, and $reader_gap"
elif [ "$efivar_sel" -eq 3 ]; then
    no_overlap="No two SCM calls were in flight at once: the module parameter lock serializes the download_mode writes (kernel/params.c param_attr_store), QTEE is not bound (no qcomtee platform device), and although the board has the TrustZone uefisecapp app, efivarfs is served by the EFI runtime services (the uefisecapp client lost the efivars registration, probe -16), whose TrustZone calls bypass qcom_scm, so this image has no second userspace SCM caller"
else
    no_overlap="No two SCM calls were in flight at once: the module parameter lock serializes the download_mode writes (kernel/params.c param_attr_store), and this image has no second userspace SCM caller: QTEE is not bound (no qcomtee platform device, so no smcinvoke_client) and no uefisecapp client serves efivarfs (qcom_qseecom_uefisecapp and qcom-tee-uefisecapp not bound, or efivarfs lists no variable)"
fi
[ -z "$no_overlap" ] || log_warn "$no_overlap"

# A call left in flight is judged only when this test drove it: the
# download_mode calls (owner 2, $expected) and the reader's calls. Another
# kernel client (remoteproc PAS, interconnect, ...) can be mid-call when the
# trace stops, and its pending call says nothing about these calls.
own_pending=$(awk -v fns=" $expected " -v o="$reader_owner" '
    $1 == "PENDING" && (($3 == 2 && index(fns, " " $4 " ")) || (o != "" && $3 == o && (o != 50 || $4 ~ /^06:/)))' "$OUT_DIR/calls.txt")
other_pending=$(awk -v fns=" $expected " -v o="$reader_owner" '
    $1 == "PENDING" && !(($3 == 2 && index(fns, " " $4 " ")) || (o != "" && $3 == o && (o != 50 || $4 ~ /^06:/)))' "$OUT_DIR/calls.txt")
if [ -n "$other_pending" ]; then
    log_info "SCM call(s) of other kernel clients were still in flight when the trace stopped, not issued by this test: $(printf '%s\n' "$other_pending" | awk 'n < 3 { printf "%s%s", sep, $0; sep = "; "; n++ }')"
fi
if [ -n "$own_pending" ]; then
    test_result_record FAIL "SCM call(s) issued by this test never completed: $(printf '%s\n' "$own_pending" | awk 'n < 3 { printf "%s%s", sep, $0; sep = "; "; n++ }'), see calls.txt"
fi
if grep -q '^UNRESUMED ' "$OUT_DIR/calls.txt"; then
    test_result_record FAIL "SCM call(s) slept on the waitqueue and were never resumed: $(awk '/^UNRESUMED / && n < 3 { printf "%s%s", sep, $0; sep = "; "; n++ }' "$OUT_DIR/calls.txt")"
fi
log_info "SCM waitqueue: $(awk '$1 == "WAITQ" { print $2 " sleep(s), " $3 " resume(s), " $4 " resume request(s), " $5 " get-context request(s)" }' "$OUT_DIR/calls.txt")"

if [ -n "$mark" ] && kernel_log_since "$mark" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    qcom_scm_log_errors "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/scm-errors.log" || true
    # Hung tasks, lockups and stalls are fault blocks too: they count when
    # their stack is in the SCM path and are reported, not counted, otherwise.
    kernel_fault_report "$OUT_DIR/kernel-during-test.log" 'qcom_scm|qseecom|qcuefi|qcomtee' "$OUT_DIR" "the concurrent SCM calls"
    faults=$?
    if [ -s "$OUT_DIR/scm-errors.log" ]; then
        test_result_record FAIL "qcom_scm logged an error during the concurrent calls: $(head -n 1 "$OUT_DIR/scm-errors.log")"
    elif [ "$faults" -eq 0 ]; then
        test_result_record FAIL "The kernel faulted or a task hung in the SCM call path: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    elif [ "$faults" -eq 2 ]; then
        : # kernel_fault_report warned that the log could not be checked, no PASS
    else
        test_result_record PASS "The kernel logged no SCM error, and no fault or hung task in the SCM call path, during the concurrent calls"
    fi
else
    log_warn "Kernel log is unavailable, SCM errors during the concurrent calls were not checked"
fi

# Without overlapping calls the concurrency was not exercised, so the suite
# does not PASS; any recorded FAIL still decides the result.
if [ -n "$no_overlap" ] && [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
    test_result_finish SKIP "$no_overlap"
fi
test_result_finish
