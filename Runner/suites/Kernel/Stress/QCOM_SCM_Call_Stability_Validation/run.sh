#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate SCM calls over a bounded run: every iteration drives the
# download_mode SCM calls from each online CPU in turn, and the QSEECOM calls
# of an EFI variable read where uefisecapp serves efivarfs, and checks the
# call trace of that iteration. qcom_scm must stay bound, download_mode
# unchanged and system resources stable, and the first failing iteration is
# reported.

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

TESTNAME="QCOM_SCM_Call_Stability_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ITERATIONS=0
DURATION=180
HEALTH_EVERY=10
MAX_FILE_GROWTH=256
MAX_SLAB_GROWTH_KB=16384
MAX_TASK_GROWTH=32
MAX_KERNEL_MEM_GROWTH_KB=65536
DLOAD_ORIG=""

# usage
# Print the supported options.
usage() {
    cat <<USAGE
Usage: $0 [options]

  --iterations N          Iterations to run, 0 for no limit (default $ITERATIONS).
  --duration S            Seconds to run, 0 for no limit (default $DURATION).
                          At least one of the two must be set.
  --health-every N        Record resource counters every N iterations (default $HEALTH_EVERY).
  --max-file-growth N     Allowed growth of allocated file handles (default $MAX_FILE_GROWTH).
  --max-slab-growth-kb N  Allowed growth of slab memory in kB (default $MAX_SLAB_GROWTH_KB).
  --max-task-growth N     Allowed growth of the task count (default $MAX_TASK_GROWTH).
  --max-kernel-mem-growth-kb N
                          Allowed growth of kernel stack and page table memory
                          in kB (default $MAX_KERNEL_MEM_GROWTH_KB).

Each iteration writes the current qcom_scm download_mode back unchanged once
from every online CPU, and reads one EFI variable where uefisecapp serves
efivarfs. Needs root. The download mode is never changed.
USAGE
}

# parse_args <arguments...>
# Parse the command line into the option variables, FAIL on invalid input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --iterations|--duration|--health-every|--max-file-growth|--max-slab-growth-kb|--max-task-growth|--max-kernel-mem-growth-kb)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --iterations) ITERATIONS=$2 ;;
                    --duration) DURATION=$2 ;;
                    --health-every) HEALTH_EVERY=$2 ;;
                    --max-file-growth) MAX_FILE_GROWTH=$2 ;;
                    --max-slab-growth-kb) MAX_SLAB_GROWTH_KB=$2 ;;
                    --max-task-growth) MAX_TASK_GROWTH=$2 ;;
                    --max-kernel-mem-growth-kb) MAX_KERNEL_MEM_GROWTH_KB=$2 ;;
                esac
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
}

# cleanup
# Remove the trace instance and put download_mode back if it changed.
cleanup() {
    if ! qcom_scm_trace_teardown "$DLOAD_ORIG"; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}

parse_args "$@"
for spec in "iterations:$ITERATIONS:0" "duration:$DURATION:0" "health-every:$HEALTH_EVERY:1" \
            "max-file-growth:$MAX_FILE_GROWTH:0" "max-slab-growth-kb:$MAX_SLAB_GROWTH_KB:0" \
            "max-task-growth:$MAX_TASK_GROWTH:0" "max-kernel-mem-growth-kb:$MAX_KERNEL_MEM_GROWTH_KB:0"; do
    name=${spec%%:*}
    val=${spec#*:}
    min=${val#*:}
    val=${val%:*}
    case "$val" in
        ''|*[!0-9]*) test_result_finish FAIL "--$name must be a number, got '$val'" ;;
    esac
    [ "$val" -ge "$min" ] || test_result_finish FAIL "--$name must be at least $min, got $val"
done
if [ "$ITERATIONS" -eq 0 ] && [ "$DURATION" -eq 0 ]; then
    test_result_finish FAIL "--iterations and --duration are both 0, the run would not end"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed cat mkdir rmdir head sort tr; then
    test_result_finish SKIP "Image-provided utilities for SCM call stability validation are unavailable (awk grep sed cat mkdir rmdir head sort tr)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
# Settle the wall clock once before the first measurement (RTC, then the
# kernel build time, then a running time sync); durations stay on the
# monotonic clock, since the wall clock can still step at NTP sync.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "SCM call stability test interrupted"' HUP INT TERM

qcom_scm_trace_setup "testkit-scm-stab-$$" 1024
case $? in
    0) ;;
    2) test_result_finish SKIP "$QCOM_SCM_REASON" ;;
    *) test_result_finish FAIL "$QCOM_SCM_REASON" ;;
esac
log_info "qcom_scm device: ${QCOM_SCM_DEV##*/}, trace clock ${QCOM_SCM_TRACE_CLOCK:-unknown}"
DLOAD_ORIG=$(cat "$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null)
EXPECTED=$(qcom_scm_download_mode_calls "$QCOM_SCM_NODE" | tr '\n' ' ')
CPUS=$(get_online_cpus 2>/dev/null | tr '\n' ' ')
NCPU=$(printf '%s\n' "$CPUS" | awk '{ n += NF } END { print n + 0 }')
[ "$NCPU" -ge 1 ] || test_result_finish FAIL "No online CPU was listed in /sys/devices/system/cpu/online"
PIN=1
command -v taskset >/dev/null 2>&1 || PIN=0
[ "$PIN" -eq 1 ] || log_warn "taskset is unavailable, the writes are not pinned and the per-CPU check is not made"
efivar_sel=0
EFIVAR=$(qcom_uefisecapp_efivar 2>/dev/null) || efivar_sel=$?
[ "$efivar_sel" -eq 2 ] && log_info "qcom_qseecom_uefisecapp is bound but efivarfs lists no variable, the QSEECOM path is not exercised"
log_info "Each iteration: download_mode '$DLOAD_ORIG' rewritten from CPUs $CPUS(expected calls $EXPECTED)${EFIVAR:+, one read of $EFIVAR}"
# Each iteration runs these commands, in this order, between the trace
# start and stop; a subshell pinned with "taskset -pc <cpu> <pid>" runs each
# write, which is the same operation as the taskset -c form printed here.
log_info "[CMD] per iteration: echo > $QCOM_SCM_TRACE_INSTANCE/trace; echo 1 > $QCOM_SCM_TRACE_INSTANCE/tracing_on"
for cpu in $CPUS; do
    if [ "$PIN" -eq 1 ]; then
        log_info "[CMD] per iteration: $(qcom_scm_download_mode_rewrite_cmd "$cpu")"
    else
        log_info "[CMD] per iteration (CPU $cpu, not pinned): $(qcom_scm_download_mode_rewrite_cmd)"
    fi
done
[ -z "$EFIVAR" ] || log_info "[CMD] per iteration: cat $EFIVAR > /dev/null"
log_info "[CMD] per iteration: echo 0 > $QCOM_SCM_TRACE_INSTANCE/tracing_on; cat $QCOM_SCM_TRACE_INSTANCE/trace"
# The calls this test makes, as owner/svc:cmd keys: SIP (owner 2) download
# mode calls and, with an EFI variable, every QSEECOM (owner 48) call. Other
# kernel users trace into the same window (a remoteproc stop or restart makes
# PAS calls, owner 2 service 0x02); their calls are logged, not judged.
OWN_KEYS=$(qcom_scm_download_mode_keys "$QCOM_SCM_NODE" "${EFIVAR:+qseecom}")
log_info "Calls judged: $OWN_KEYS; calls of other SCM users in the window are logged only"

LOG_MARK=$(kernel_log_mark 2>/dev/null || true)
BASE=$(system_resource_snapshot)
log_info "Resources at start: $BASE"
printf 'iteration\tcalls\tcpus\tqseecom\tfile_handles\tslab_kb\tkernel_kb\tmem_available_kb\ttasks\n' >"$OUT_DIR/iterations.tsv"
START=$(get_monotonic_seconds)
FIRST_FAIL=""
FOREIGN_PENDING_LOGGED=0
TOTAL_CALLS=0
i=0
while :; do
    [ "$ITERATIONS" -gt 0 ] && [ "$i" -ge "$ITERATIONS" ] && break
    [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - START)) -ge "$DURATION" ] && break
    i=$((i + 1))
    : >"$QCOM_SCM_TRACE_INSTANCE/trace"
    : >"$OUT_DIR/ops.log"
    printf '1\n' >"$QCOM_SCM_TRACE_INSTANCE/tracing_on"
    for cpu in $CPUS; do
        (
            if [ "$PIN" -eq 1 ]; then
                # A child's PPID is this subshell; $$ would be the test's PID.
                # shellcheck disable=SC2016 # Expanded by the child shell.
                self=$(sh -c 'echo "$PPID"')
                taskset -pc "$cpu" "$self" >/dev/null 2>&1 || echo "CPU $cpu: pinning with taskset failed"
            fi
            qcom_scm_download_mode_rewrite >/dev/null || echo "CPU $cpu: download_mode rewrite failed with rc $?"
        ) >>"$OUT_DIR/ops.log" 2>&1
    done
    if [ -n "$EFIVAR" ]; then
        cat "$EFIVAR" >/dev/null 2>&1 || echo "EFI variable $EFIVAR read failed" >>"$OUT_DIR/ops.log"
    fi
    printf '0\n' >"$QCOM_SCM_TRACE_INSTANCE/tracing_on"
    cat "$QCOM_SCM_TRACE_INSTANCE/trace" >"$OUT_DIR/trace.txt" 2>/dev/null || true
    qcom_scm_trace_calls "$OUT_DIR/trace.txt" >"$OUT_DIR/calls.txt"
    ncalls=$(grep -c '^CALL ' "$OUT_DIR/calls.txt")
    TOTAL_CALLS=$((TOTAL_CALLS + ncalls))
    overruns=$(tracefs_instance_overruns "$QCOM_SCM_TRACE_INSTANCE" 2>/dev/null || printf '0\n')
    # shellcheck disable=SC2086 # OWN_KEYS is a list of keys.
    qcom_scm_calls_filter match "$OUT_DIR/calls.txt" $OWN_KEYS >"$OUT_DIR/calls-own.txt"
    # shellcheck disable=SC2086 # OWN_KEYS is a list of keys.
    qcom_scm_calls_filter other "$OUT_DIR/calls.txt" $OWN_KEYS >"$OUT_DIR/calls-foreign.txt"
    foreign_pending=$(grep -c '^PENDING ' "$OUT_DIR/calls-foreign.txt")
    if [ "$foreign_pending" -gt 0 ] && [ "$FOREIGN_PENDING_LOGGED" -lt 3 ]; then
        FOREIGN_PENDING_LOGGED=$((FOREIGN_PENDING_LOGGED + 1))
        log_info "[iteration-$i] $foreign_pending SCM call(s) of another kernel user were still in flight when tracing stopped (not judged): $(grep -m 1 '^PENDING ' "$OUT_DIR/calls-foreign.txt")"
    fi
    problem=""
    if [ -s "$OUT_DIR/ops.log" ]; then
        problem="$(head -n 1 "$OUT_DIR/ops.log")"
    elif [ "${overruns:-0}" -gt 0 ]; then
        problem="the trace instance dropped $overruns events, the call record is incomplete"
    elif grep -q '^PENDING ' "$OUT_DIR/calls-own.txt"; then
        problem="SCM call never completed: $(grep -m 1 '^PENDING ' "$OUT_DIR/calls-own.txt")"
    elif own_bad=$(awk '$1 == "CALL" && ($6 != 0 || $7 != "0") { print $4 "/" $5 " ret " $6 " status " $7; exit }' "$OUT_DIR/calls-own.txt") && [ -n "$own_bad" ]; then
        # Kernel result or firmware status: scm_smc_done is traced before the
        # firmware result is turned into an error, so a rejected call shows
        # ret 0 and a nonzero status.
        problem="SCM call of this test failed ($own_bad)"
    elif [ "$foreign_pending" -eq 0 ] && grep -q '^UNRESUMED ' "$OUT_DIR/calls.txt"; then
        # An UNRESUMED record names only a call context; with another user's
        # call in flight at the stop, a sleep can be that call's.
        problem="SCM call slept on the waitqueue and was never resumed: $(grep -m 1 '^UNRESUMED ' "$OUT_DIR/calls.txt")"
    fi
    for fnid in $EXPECTED; do
        [ -z "$problem" ] || break
        # Failed own calls were judged above; these count and place them.
        n=$(awk -v f="$fnid" '$1 == "CALL" && $5 == f' "$OUT_DIR/calls-own.txt" | grep -c .)
        if [ "$n" -lt "$NCPU" ]; then
            problem="only $n SCM calls $fnid completed for $NCPU download_mode writes"
        elif [ "$PIN" -eq 1 ]; then
            missing=$(awk -v f="$fnid" -v cpus="$CPUS" '
                $1 == "CALL" && $5 == f { seen[$2] = 1 }
                END {
                    n = split(cpus, c, " ")
                    for (k = 1; k <= n; k++)
                        if (!(c[k] in seen))
                            printf "%s ", c[k]
                }' "$OUT_DIR/calls-own.txt")
            [ -z "$missing" ] || problem="no SCM call $fnid was issued on CPU(s) ${missing% } although a write was pinned there"
        fi
    done
    qsee=0
    if [ -z "$problem" ] && [ -n "$EFIVAR" ]; then
        qsee=$(awk '$1 == "CALL" && $4 == 48' "$OUT_DIR/calls-own.txt" | grep -c .)
        [ "$qsee" -ge 1 ] || problem="the EFI variable read made no QSEECOM SCM call"
    fi
    if [ -z "$problem" ] && [ "$(cat "$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null)" != "$DLOAD_ORIG" ]; then
        problem="download_mode changed from '$DLOAD_ORIG' to '$(cat "$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null)'"
    fi
    if [ -z "$problem" ] && ! qcom_scm_device >/dev/null; then
        problem="the qcom,scm device is no longer bound to qcom_scm"
    fi
    if [ "$i" -le 3 ] || [ $((i % HEALTH_EVERY)) -eq 0 ] || [ -n "$problem" ]; then
        log_info "[ITERATION] $i calls=$ncalls expected_per_fn=$NCPU qseecom_calls=$qsee overruns=${overruns:-0} ${problem:+FAIL: $problem}"
    fi
    if [ -n "$problem" ]; then
        log_file_with_label "iteration-$i-ops" "$OUT_DIR/ops.log" 20
        log_file_with_label "iteration-$i-calls" "$OUT_DIR/calls.txt" 40
        log_file_with_label "iteration-$i-calls-foreign" "$OUT_DIR/calls-foreign.txt" 20
        FIRST_FAIL="iteration $i: $problem"
        cp "$OUT_DIR/trace.txt" "$OUT_DIR/trace-iteration-$i.txt" 2>/dev/null || true
        cp "$OUT_DIR/calls.txt" "$OUT_DIR/calls-iteration-$i.txt" 2>/dev/null || true
        break
    fi
    if [ "$i" -eq 1 ] || [ $((i % HEALTH_EVERY)) -eq 0 ]; then
        snap=$(system_resource_snapshot)
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$i" "$ncalls" "$NCPU" "$qsee" \
            "$(system_resource_field "$snap" file_handles)" "$(system_resource_field "$snap" slab_kb)" "$(system_resource_field "$snap" kernel_kb)" \
            "$(system_resource_field "$snap" mem_available_kb)" "$(system_resource_field "$snap" tasks)" >>"$OUT_DIR/iterations.tsv"
        [ "$i" -eq 1 ] && cp "$OUT_DIR/calls.txt" "$OUT_DIR/calls-iteration-1.txt" 2>/dev/null &&
            log_file_with_label iteration-1-calls "$OUT_DIR/calls.txt" 40
    fi
done
ELAPSED=$(($(get_monotonic_seconds) - START))

if [ -n "$FIRST_FAIL" ]; then
    test_result_record FAIL "First failure after $((i - 1)) good iterations in ${ELAPSED}s, $FIRST_FAIL, see $OUT_DIR"
elif [ "$i" -eq 0 ]; then
    test_result_record FAIL "No iteration ran within the limits"
else
    test_result_record PASS "$i iterations in ${ELAPSED}s with $TOTAL_CALLS traced SCM calls: every download_mode write from each of $NCPU CPUs made its SCM calls ($EXPECTED) with kernel and firmware result 0$( [ -n "$EFIVAR" ] && printf ', every EFI variable read made QSEECOM calls with result 0'), none of its calls was left pending and download_mode stayed '$DLOAD_ORIG'"
fi

END_SNAP=$(system_resource_snapshot)
log_info "Resources at end: $END_SNAP"
printf 'start %s\nend %s\n' "$BASE" "$END_SNAP" >"$OUT_DIR/resources.log"
if growth=$(system_resource_growth "$BASE" "$END_SNAP" "$MAX_FILE_GROWTH" "$MAX_TASK_GROWTH" "$MAX_SLAB_GROWTH_KB" "$MAX_KERNEL_MEM_GROWTH_KB"); then
    test_result_record PASS "Resources stable across the run: $(system_resource_summary "$BASE" "$END_SNAP"), MemAvailable $(system_resource_field "$BASE" mem_available_kb) -> $(system_resource_field "$END_SNAP" mem_available_kb) kB"
else
    test_result_record FAIL "Resources grew across the run: $(printf '%s' "$growth" | tr '\n' ',') see $OUT_DIR/resources.log"
fi

# Counted SCM error lines and fault blocks (hung tasks, lockups and stalls
# included) in the SCM call path fail the run; other faults are reported.
if [ -z "$LOG_MARK" ]; then
    test_result_record FAIL "No kernel log window could be started (kernel_log_mark: dmesg missing or unreadable), so SCM errors and faults during the run were not checked"
elif ! kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    test_result_record FAIL "The kernel log of the run could not be read (kernel_log_since after mark $LOG_MARK), so SCM errors and faults were not checked"
elif ! qcom_scm_kernel_log_scan "$OUT_DIR/kernel-during-test.log" "$OUT_DIR" "${KERNEL_LOG_SINCE_STATUS:-unknown}, after mark $LOG_MARK" "the SCM call path"; then
    test_result_record FAIL "The kernel log of the run could not be scanned ($OUT_DIR/kernel-during-test.log unreadable)"
elif [ "$QCOM_SCM_KLOG_ERRORS" -gt 0 ]; then
    test_result_record FAIL "qcom_scm logged $QCOM_SCM_KLOG_ERRORS error line(s) during the run, first: $QCOM_SCM_KLOG_FIRST_ERROR"
elif [ "$QCOM_SCM_KLOG_FAULTS" -gt 0 ]; then
    test_result_record FAIL "The kernel faulted or hung in the SCM call path ($QCOM_SCM_KLOG_FAULTS fault header line(s)), first: $QCOM_SCM_KLOG_FIRST_FAULT"
else
    test_result_record PASS "The kernel logged no SCM error, and no fault or hung task in the SCM call path, during the run"
fi

test_result_finish
