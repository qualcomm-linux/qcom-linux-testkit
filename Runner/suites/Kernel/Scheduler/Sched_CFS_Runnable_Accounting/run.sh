#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Sched_CFS_Runnable_Accounting: the root cfs_rq of every CPU counts at most
# as many runnable tasks as queued ones (h_nr_runnable <= h_nr_queued in
# sched/debug) before and after a short fork, exec, sleep and exit workload
# on every allowed CPU. A dequeue that does not drop h_nr_runnable leaks the
# count: it only grows, and the PELT runnable_avg that follows it makes an
# idle CPU report full utilization to schedutil and load balancing.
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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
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
. "$TOOLS/lib_sched.sh"

TESTNAME="Sched_CFS_Runnable_Accounting"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
FORKS=200
CPU_ROOT="${CPUFREQ_SYS_CPU_ROOT:-/sys/devices/system/cpu}"
DEBUGFS_ROOT=""
WORKERS=""

usage() {
    cat <<EOF
Usage: $0 [--forks N]

Copies <debugfs>/sched/debug, runs N (default $FORKS, 10-10000) fork, exec
and exit cycles per allowed CPU (each cycle blocks the worker until its
child exits, so its task is dequeued and enqueued again), and copies
sched/debug again. Every root cfs_rq printed with h_nr_runnable must count
at most h_nr_queued tasks; a CPU above it in both copies FAILs as a
runnable accounting leak. Needs root and debugfs with sched/debug.
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --forks)
                [ "$#" -ge 2 ] && is_unsigned_number "$2" && [ "$2" -ge 10 ] && [ "$2" -le 10000 ] || return 1
                FORKS=$2
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
}

# fork_cycles <n>: fork and exec cat <n> times, waiting for each child.
fork_cycles() {
    fc_i=0
    while [ "$fc_i" -lt "$1" ]; do
        cat /dev/null
        fc_i=$((fc_i + 1))
    done
}

# cleanup: stop the workers and release a debugfs mount this run made.
cleanup() {
    for cl_w in $WORKERS; do
        kill "$cl_w" 2>/dev/null || true
    done
    WORKERS=""
    debugfs_release_owned_mount || log_warn "Could not unmount the debugfs this test mounted"
}

# snapshot <name>: copy sched/debug to $OUT_DIR/<name>.txt and summarize
# the root cfs_rq of every online CPU (sched_debug_cpu_summary) to
# $OUT_DIR/<name>-rq.txt. Returns 1 when either fails.
snapshot() {
    cp "$SCHED_DEBUG" "$OUT_DIR/$1.txt" 2>/dev/null || return 1
    sched_debug_cpu_summary "$OUT_DIR/$1.txt" "$ONLINE" >"$OUT_DIR/$1-rq.txt"
}

# excess <summary-file> <cpu>: print h_nr_runnable - h_nr_queued of the
# root cfs_rq of <cpu>, nothing when sched/debug did not print h_nr_runnable
# for it (a root cfs_rq off the leaf list, or a kernel without the field).
excess() {
    ex_l=$(grep "^rq cpu=$2 " "$1") || return 0
    ex_q=$(system_resource_field "$ex_l" cfs_queued)
    ex_r=$(system_resource_field "$ex_l" cfs_runnable)
    is_unsigned_number "$ex_q" && is_unsigned_number "$ex_r" || return 0
    printf '%s\n' $((ex_r - ex_q))
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

case "${1:-}" in
    --help|-h)
        usage
        exit 0
        ;;
esac
if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $*, see --help for the range"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"

[ "$(id -u 2>/dev/null)" = 0 ] ||
    test_result_finish SKIP "not root: <debugfs>/sched/debug, the only interface that prints the root cfs_rq h_nr_runnable and h_nr_queued, is root only"
debugfs_root_mount_owned ||
    test_result_finish SKIP "debugfs is not mounted and cannot be mounted on /sys/kernel/debug: sched/debug is unavailable"
SCHED_DEBUG="$DEBUGFS_ROOT/sched/debug"
[ -r "$SCHED_DEBUG" ] ||
    test_result_finish SKIP "no readable $SCHED_DEBUG (the kernel has no scheduler debugfs, CONFIG_SCHED_DEBUG before 6.16)"
ONLINE=$(expand_cpu_list "$(read_first_line "$CPU_ROOT/online")" | tr '\n' ' ')
ALLOWED=$(cpu_allowed_online_list) ||
    test_result_finish FAIL "cannot determine the CPUs this test may use: Cpus_allowed_list in /proc/self/status or $CPU_ROOT/online is unreadable"
log_info "Kernel $(uname -r), online CPUs: $ONLINE, workers on: $ALLOWED, $FORKS fork/exec/exit cycles each"

MARK=$(kernel_log_mark 2>/dev/null || true)
snapshot before ||
    test_result_finish FAIL "cannot copy and summarize $SCHED_DEBUG (no cpu# section for the online CPUs $ONLINE)"
log_info "Root cfs_rq per CPU before the workload (h_nr_queued as cfs_queued, h_nr_runnable as cfs_runnable):"
log_file_with_label BEFORE "$OUT_DIR/before-rq.txt"
grep -q 'cfs_runnable=[0-9]' "$OUT_DIR/before-rq.txt" ||
    test_result_finish SKIP "sched/debug prints no h_nr_runnable for any root cfs_rq (the field exists from 6.14 on): the runnable accounting cannot be read"

# One worker per allowed CPU, pinned with taskset when available (from its
# first cycles on, its children inherit the affinity): each cycle
# forks and execs cat, and the worker blocks in wait until it exits.
pin=""
command -v taskset >/dev/null 2>&1 && pin=1
[ -n "$pin" ] || log_info "taskset is not available: the workers are not pinned, the scheduler spreads them"
for c in $ALLOWED; do
    fork_cycles "$FORKS" &
    WORKERS="$WORKERS $!"
    [ -z "$pin" ] || taskset -p -c "$c" "$!" >/dev/null 2>&1 ||
        log_warn "could not pin worker $! to cpu$c"
done
started=$(date +%s 2>/dev/null)
for w in $WORKERS; do
    wait "$w" || log_warn "worker $w exited with status $?"
done
WORKERS=""
log_info "Workload done in $(( $(date +%s 2>/dev/null) - ${started:-0} )) s"

snapshot after ||
    test_result_finish FAIL "cannot copy and summarize $SCHED_DEBUG after the workload"
log_info "Root cfs_rq per CPU after the workload:"
log_file_with_label AFTER "$OUT_DIR/after-rq.txt"

judged=0
for c in $ONLINE; do
    xb=$(excess "$OUT_DIR/before-rq.txt" "$c")
    xa=$(excess "$OUT_DIR/after-rq.txt" "$c")
    if [ -z "$xb" ] || [ -z "$xa" ]; then
        log_info "cpu$c: not judged, sched/debug did not print its root cfs_rq h_nr_runnable in both copies (an idle root cfs_rq leaves the leaf list)"
        continue
    fi
    judged=$((judged + 1))
    al=$(grep "^rq cpu=$c " "$OUT_DIR/after-rq.txt")
    if [ "$xb" -gt 0 ] && [ "$xa" -gt 0 ]; then
        test_result_record FAIL "cpu$c: $(sched_debug_runnable_leak "$al") in both copies (excess $xb before, $xa after $FORKS cycles per CPU; root cfs_rq runnable_avg $(system_resource_field "$al" cfs_runnable_avg), nr_running $(system_resource_field "$al" nr_running), tasks in state R $(system_resource_field "$al" runnable))"
    elif [ "$xb" -gt 0 ] || [ "$xa" -gt 0 ]; then
        log_warn "cpu$c: h_nr_runnable above h_nr_queued in one copy only (excess $xb before, $xa after): sched/debug reads the counters without the run queue lock, a transient"
        test_result_record PASS "cpu$c: root cfs_rq h_nr_runnable at most h_nr_queued in one of the two copies, not persistent"
    else
        test_result_record PASS "cpu$c: root cfs_rq h_nr_runnable $(system_resource_field "$al" cfs_runnable) <= h_nr_queued $(system_resource_field "$al" cfs_queued) before and after the workload"
    fi
done
[ "$judged" -gt 0 ] ||
    test_result_finish_skip_unless_failed "no online CPU's root cfs_rq printed h_nr_runnable in both copies"
sched_kernel_fault_check "$MARK" "$OUT_DIR" "scheduler" || true
test_result_finish
