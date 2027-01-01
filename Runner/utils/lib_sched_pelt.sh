#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Shared helpers of the Sched_PELT_* suites. Source after functestlib.sh.
# Workloads run in sched_pelt_client.py, which prints key=value lines.

PELT_SS_PATH="${PELT_SS_PATH:-/proc/sys/kernel/sched_schedstats}"
PELT_SS_ORIG=""
PELT_SS_CHANGED=0
PELT_BG_PIDS=""
PELT_CLIENT=""
PELT_LOG_MARK=""

# pelt_kv <file> <key>
# Print the value of the first "key=value" line, empty when absent.
pelt_kv() {
    awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$1" 2>/dev/null
}

# pelt_is_number <value>
# Return 0 for a plain decimal number.
pelt_is_number() {
    case "$1" in
        ''|*[!0-9.-]*|*.*.*|-|*-*-*|?*-*) return 1 ;;
    esac
    return 0
}

# pelt_cmp <a> <op> <b>
# Compare two decimals with awk (op: ge, le, gt, lt). Non-numbers fail.
pelt_cmp() {
    pelt_is_number "$1" || return 1
    pelt_is_number "$3" || return 1
    awk -v a="$1" -v b="$3" -v op="$2" 'BEGIN {
        if (op == "ge") r = (a + 0 >= b + 0)
        else if (op == "le") r = (a + 0 <= b + 0)
        else if (op == "gt") r = (a + 0 > b + 0)
        else r = (a + 0 < b + 0)
        exit !r
    }'
}

# pelt_sleep_err_pct <mean-ms> <expected-ms>
# Print |mean - expected| / expected * 100 with two decimals.
pelt_sleep_err_pct() {
    awk -v m="$1" -v e="$2" 'BEGIN { d = m - e; if (d < 0) d = -d; printf "%.2f\n", d * 100 / e }'
}

# pelt_stats <value>...
# Print "median min max count" of the numbers given.
pelt_stats() {
    printf '%s\n' "$@" | sort -n | awk '
        { v[NR] = $1 }
        END {
            if (NR == 0) { print "- - - 0"; exit }
            m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
            printf "%.4f %.4f %.4f %d\n", m, v[1], v[NR], NR
        }'
}

# pelt_prepare
# Locate the client and check python3 and /proc/<pid>/schedstat. Sets
# PELT_CLIENT and PELT_CPUS (online CPUs in the affinity mask, one line each
# joined with commas). Finishes with SKIP when a provider is absent.
pelt_prepare() {
    PELT_CLIENT="$TOOLS/sched_pelt_client.py"
    if ! command -v python3 >/dev/null 2>&1; then
        test_result_finish SKIP "python3 not available; cannot run the scheduler workload client"
    fi
    if [ ! -f "$PELT_CLIENT" ]; then
        test_result_finish FAIL "workload client missing: $PELT_CLIENT"
    fi
    if [ ! -r /proc/self/schedstat ]; then
        test_result_finish SKIP "/proc/<pid>/schedstat missing (CONFIG_SCHED_INFO not enabled)"
    fi
    PELT_CPUS=$(python3 -c 'import os; print(",".join(str(c) for c in sorted(os.sched_getaffinity(0))))' 2>/dev/null)
    case "$PELT_CPUS" in
        ''|*[!0-9,]*) test_result_finish FAIL "cannot read the CPU affinity mask of the test process" ;;
    esac
    log_info "Selection: CPUs usable by this process: $PELT_CPUS kernel=$(uname -r) nproc=$(online_cpu_count)"
}

# pelt_last_cpu
# Print the highest CPU index usable by this process.
pelt_last_cpu() {
    printf '%s\n' "$PELT_CPUS" | tr ',' '\n' | tail -n 1
}

# pelt_schedstats_enable
# Turn kernel.sched_schedstats on, remembering the old value for pelt_cleanup.
# Return 0 when it reads back 1, 1 when the sysctl is absent or refuses.
pelt_schedstats_enable() {
    [ -r "$PELT_SS_PATH" ] || return 1
    ps_cur=$(cat "$PELT_SS_PATH" 2>/dev/null)
    if [ "$ps_cur" = 1 ]; then
        log_info "kernel.sched_schedstats already 1"
        return 0
    fi
    [ -z "$PELT_SS_ORIG" ] && PELT_SS_ORIG="$ps_cur"
    if ! printf '1\n' 2>/dev/null >"$PELT_SS_PATH"; then
        log_warn "cannot write 1 to $PELT_SS_PATH (was '$ps_cur')"
        return 1
    fi
    PELT_SS_CHANGED=1
    ps_cur=$(cat "$PELT_SS_PATH" 2>/dev/null)
    log_info "kernel.sched_schedstats ${PELT_SS_ORIG} -> $ps_cur"
    [ "$ps_cur" = 1 ]
}

# pelt_cleanup
# Restore kernel.sched_schedstats and stop test-owned background tasks.
# Registered as TEST_RESULT_CLEANUP. A missing task is already clean.
pelt_cleanup() {
    pc_rc=0
    for pc_pid in $PELT_BG_PIDS; do
        kill "$pc_pid" 2>/dev/null || true
        wait "$pc_pid" 2>/dev/null || true
    done
    PELT_BG_PIDS=""
    if [ "$PELT_SS_CHANGED" -eq 1 ]; then
        if printf '%s\n' "$PELT_SS_ORIG" 2>/dev/null >"$PELT_SS_PATH" &&
           [ "$(cat "$PELT_SS_PATH" 2>/dev/null)" = "$PELT_SS_ORIG" ]; then
            log_info "kernel.sched_schedstats restored to $PELT_SS_ORIG"
            PELT_SS_CHANGED=0
        else
            log_error "could not restore kernel.sched_schedstats to $PELT_SS_ORIG"
            pc_rc=1
        fi
    fi
    return "$pc_rc"
}

# pelt_on_signal
# HUP/INT/TERM handler: publish FAIL "interrupted" after cleanup.
pelt_on_signal() {
    test_result_finish FAIL "$TESTNAME interrupted by signal before the verdict"
}

# pelt_init <testname>
# Common start: result init, trap, cleanup registration.
pelt_init() {
    TESTNAME="$1"
    RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
    test_result_init "$TESTNAME" "$RES_FILE" || exit 1
    # shellcheck disable=SC2034 # Read by test_result_finalize.
    TEST_RESULT_CLEANUP=pelt_cleanup
    trap pelt_on_signal HUP INT TERM
}

# pelt_outdir
# Create the evidence directory below $PWD/results/$TESTNAME.
pelt_outdir() {
    OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
        test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
    log_info "Evidence: $OUT_DIR"
}

# pelt_need_uint <option> <value> [min]
# Finish with FAIL unless <value> is an unsigned integer >= min (default 1).
pelt_need_uint() {
    if ! is_unsigned_number "$2" || [ "$2" -lt "${3:-1}" ]; then
        test_result_finish FAIL "invalid value '$2' for $1 (need an integer >= ${3:-1})"
    fi
}

# pelt_need_num <option> <value>
# Finish with FAIL unless <value> is a non-negative decimal.
pelt_need_num() {
    case "$2" in
        ''|*[!0-9.]*|*.*.*|.) test_result_finish FAIL "invalid value '$2' for $1 (need a decimal number)" ;;
    esac
}

# pelt_run_client <outfile> <args...>
# Run the client, keep stdout in <outfile> and echo it to the console.
# Return the client exit code (0 OK, 3 unavailable, other error).
pelt_run_client() {
    prc_out="$1"
    shift
    python3 "$PELT_CLIENT" "$@" >"$prc_out" 2>"$prc_out.err"
    prc_rc=$?
    sed 's/^/    client: /' "$prc_out"
    if [ -s "$prc_out.err" ]; then
        sed 's/^/    client-stderr: /' "$prc_out.err"
    fi
    return "$prc_rc"
}

# pelt_fairness_run <tag> <cpus> <tasks> <nice-list> <seconds>
# Run the fairness client into $OUT_DIR/<tag>.kv. Return its exit code.
pelt_fairness_run() {
    log_info "fairness[$1]: cpus=$2 tasks/cpu=$3 nice=$4 window=${5}s"
    pelt_run_client "$OUT_DIR/$1.kv" fairness --cpus "$2" --tasks "$3" --nice "$4" --seconds "$5"
}

# pelt_fairness_judge <tag> <cpu> <min-ratio>
# Print the per-CPU table line and return 0 when ratio >= min-ratio.
pelt_fairness_judge() {
    pj_f="$OUT_DIR/$1.kv"
    pj_ratio=$(pelt_kv "$pj_f" "cpu.$2.ratio")
    log_info "fairness[$1] cpu$2 pids=$(pelt_kv "$pj_f" "cpu.$2.pids") runtime_ns=$(pelt_kv "$pj_f" "cpu.$2.runtime_ns") end_cpu=$(pelt_kv "$pj_f" "cpu.$2.end_cpu") ratio=$pj_ratio steady_ratio=$(pelt_kv "$pj_f" "cpu.$2.steady_ratio") per_second=$(pelt_kv "$pj_f" "cpu.$2.interval_ratios") min_ratio=$3"
    pelt_cmp "$pj_ratio" ge "$3"
}

# pelt_periodic_run <tag> <args...>
# Run the periodic client into $OUT_DIR/<tag>.kv. Return its exit code.
pelt_periodic_run() {
    ppr_tag="$1"
    shift
    log_info "periodic[$ppr_tag]: $*"
    pelt_run_client "$OUT_DIR/$ppr_tag.kv" periodic "$@"
}

# pelt_client_status <tag> <rc> <what>
# Record FAIL (error) or SKIP (unavailable) from a client exit code and show
# the reason it printed. Return 0 when the code was OK.
pelt_client_status() {
    pcs_reason=$(pelt_kv "$OUT_DIR/$1.kv" reason)
    case "$2" in
        0) return 0 ;;
        3) test_result_record SKIP "$3: evidence unavailable: ${pcs_reason:-no reason printed}" ;;
        *) test_result_record FAIL "$3: client failed rc=$2: ${pcs_reason:-$(head -n 3 "$OUT_DIR/$1.kv.err" 2>/dev/null | tr '\n' ' ')}" ;;
    esac
    return 1
}

# pelt_sleep_check <tag> <expected-ms> <tolerance-pct> <periods> <run-ms> [cpu]
# One sleep-tracking measurement. Kernel mean sleep (from /proc/self/sched
# sum_sleep_runtime or the sched_stat_sleep tracepoint) must be within the
# tolerance of the programmed sleep, and the event count must cover the
# periods. Return 0 PASS, 1 FAIL recorded, 2 SKIP recorded.
pelt_sleep_check() {
    psc_tag="$1"
    psc_exp="$2"
    psc_tol="$3"
    psc_cpu="${6:--1}"
    if ! pelt_schedstats_enable; then
        test_result_record SKIP "sleep tracking: kernel.sched_schedstats unavailable (CONFIG_SCHEDSTATS off or sysctl not writable)"
        return 2
    fi
    pelt_periodic_run "$psc_tag" --run-ms "$5" --sleep-ms "$psc_exp" --periods "$4" --cpu "$psc_cpu" --need-sleep-stats
    psc_rc=$?
    if ! pelt_client_status "$psc_tag" "$psc_rc" "sleep tracking $psc_tag"; then
        [ "$psc_rc" -eq 3 ] && return 2
        return 1
    fi
    psc_f="$OUT_DIR/$psc_tag.kv"
    psc_mean=$(pelt_kv "$psc_f" kernel_sleep_mean_ms)
    psc_ev=$(pelt_kv "$psc_f" kernel_sleep_events)
    psc_self=$(pelt_kv "$psc_f" self_sleep_mean_ms)
    if ! pelt_is_number "$psc_mean"; then
        test_result_record FAIL "sleep tracking $psc_tag: kernel reported no sleep samples (source=$(pelt_kv "$psc_f" sleep_source) events=${psc_ev:-?})"
        return 1
    fi
    psc_err=$(pelt_sleep_err_pct "$psc_mean" "$psc_exp")
    log_info "sleep[$psc_tag] source=$(pelt_kv "$psc_f" sleep_source) programmed=${psc_exp}ms kernel_mean=${psc_mean}ms self_mean=${psc_self}ms err=${psc_err}% (limit ${psc_tol}%) kernel_events=$psc_ev periods=$4"
    if ! pelt_cmp "$psc_err" le "$psc_tol"; then
        test_result_record FAIL "sleep tracking $psc_tag: kernel mean sleep ${psc_mean}ms is ${psc_err}% from the programmed ${psc_exp}ms (limit ${psc_tol}%)"
        return 1
    fi
    if is_unsigned_number "$psc_ev" && [ "$psc_ev" -ge 0 ] && [ "$psc_ev" -lt $(($4 * 9 / 10)) ]; then
        test_result_record FAIL "sleep tracking $psc_tag: only $psc_ev kernel sleep events for $4 periods"
        return 1
    fi
    return 0
}

# pelt_stable_check <tag> <period-ms> <periods> <max-migrations> [cpu]
# 50% duty task, unpinned unless cpu is given. nr_migrations delta in the
# second (steady-state) half must stay <= max. The duty cycle must really be
# near 50% for the workload to be valid; a machine so loaded that the task is
# preempted (PELT_DUTY_RETRIES attempts, default 3) leaves the measurement
# unverified and is recorded as SKIP with the measured duty and load average.
# Return 0 PASS, 1 FAIL recorded, 2 SKIP recorded.
pelt_stable_check() {
    pst_tag="$1"
    pst_half=$(($2 / 2))
    pst_try=0
    pst_max_try="${PELT_DUTY_RETRIES:-3}"
    while :; do
        pst_try=$((pst_try + 1))
        pelt_periodic_run "$pst_tag" --run-ms "$pst_half" --sleep-ms "$pst_half" --periods "$3" --cpu "${5:--1}" --warmup 0 --sleep-source none
        pst_rc=$?
        pelt_client_status "$pst_tag" "$pst_rc" "stable load $pst_tag" || return 1
        pst_f="$OUT_DIR/$pst_tag.kv"
        pst_duty=$(pelt_kv "$pst_f" duty_pct)
        if pelt_cmp "$pst_duty" ge 35 && pelt_cmp "$pst_duty" le 65; then
            break
        fi
        pst_load=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)
        log_info "stable[$pst_tag] attempt $pst_try/$pst_max_try: duty ${pst_duty}% is not near 50%, loadavg=$pst_load"
        if [ "$pst_try" -ge "$pst_max_try" ]; then
            test_result_record SKIP "stable load $pst_tag: workload not valid after $pst_try attempts, duty cycle ${pst_duty}% is not 35..65% (machine loaded, loadavg=$pst_load); migration assertion not judged"
            return 2
        fi
        sleep 1
    done
    pst_mig=$(pelt_kv "$pst_f" migrations_second_half)
    log_info "stable[$pst_tag] duty=${pst_duty}% periods=$3 migrations first_half=$(pelt_kv "$pst_f" migrations_first_half) steady_half=$pst_mig total=$(pelt_kv "$pst_f" migrations_total) util_avg=$(pelt_kv "$pst_f" util_avg) end_cpu=$(pelt_kv "$pst_f" end_cpu) (limit steady_half <= $4)"
    if ! is_unsigned_number "$pst_mig"; then
        test_result_record FAIL "stable load $pst_tag: no nr_migrations delta from /proc/self/sched"
        return 1
    fi
    if [ "$pst_mig" -gt "$4" ]; then
        test_result_record FAIL "stable load $pst_tag: $pst_mig migrations in the steady-state half (limit $4)"
        return 1
    fi
    return 0
}

# Whole-symbol regex of the scheduler paths the PELT/CFS workloads drive.
# Never the bare word "sched": it matches __schedule and schedule_timeout in
# the stack of every sleeping task (FF01).
PELT_FAULT_REGEX='(^|[^[:alnum:]_])(pick_next_task_fair|pick_eevdf|update_load_avg|enqueue_entity|dequeue_entity|put_prev_entity|set_next_entity|task_tick_fair|sched_balance[a-z_]*|load_balance|update_curr|enqueue_task_fair|dequeue_task_fair|attach_entity_load_avg|detach_entity_load_avg|migrate_task_rq_fair)\+'

# pelt_dmesg_baseline <outdir>
# Open a kernel log window before the workload. Sets PELT_LOG_MARK (empty when
# the log cannot be read).
pelt_dmesg_baseline() {
    PELT_LOG_MARK=""
    if PELT_LOG_MARK=$(kernel_log_mark); then
        log_info "kernel log window opened: mark=$PELT_LOG_MARK"
    else
        PELT_LOG_MARK=""
        log_warn "kernel log not readable, scheduler faults will not be checked"
    fi
}

# pelt_dmesg_check <label> <outdir>
# Judge only the window since pelt_dmesg_baseline. FAIL, printing the blocks,
# when a fault block attributed to the exercised scheduler symbols appears;
# other faults are printed as a warning. An unreadable log is a warning.
# Console: [PELT-SCAN] parameters (source, window, regex), each counted block
# head with the rule that matched it ([PELT-FAULT]), each block left out with
# its rule ([PELT-BENIGN]) and a collected/benign/counted summary; the FAIL
# names the first counted line.
pelt_dmesg_check() {
    mkdir -p "$2" 2>/dev/null
    if [ -z "${PELT_LOG_MARK:-}" ] || ! kernel_log_since "$PELT_LOG_MARK" "$2/window.log"; then
        log_warn "$1: kernel log not readable, scheduler faults not checked"
        return 0
    fi
    pd_n=$(wc -l <"$2/window.log" 2>/dev/null | tr -d ' ')
    log_info "[PELT-SCAN] $1: source=dmesg window=after mark $PELT_LOG_MARK (${KERNEL_LOG_SINCE_STATUS:-unknown}) lines=$pd_n file=$2/window.log"
    log_info "[PELT-SCAN] count rule: fault block (kernel_log_filter_faults headers) whose stack, header or work function matches PELT_FAULT_REGEX=$PELT_FAULT_REGEX"
    log_info "[PELT-SCAN] benign rule: fault block not attributed to PELT_FAULT_REGEX (printed, not judged); non-fault lines are not collected"
    : >"$2/kernel-fault-heads.log"
    : >"$2/kernel-all-heads.log"
    kernel_log_filter_faults "$2/window.log" "$PELT_FAULT_REGEX" "" "" "" "$2/kernel-fault-heads.log" >"$2/kernel-faults.log" 2>/dev/null
    kernel_log_filter_faults "$2/window.log" '.*' "" "" "" "$2/kernel-all-heads.log" >"$2/kernel-all-faults.log" 2>/dev/null
    pd_all=$(wc -l <"$2/kernel-all-heads.log" 2>/dev/null | tr -d ' ')
    pd_cnt=$(wc -l <"$2/kernel-fault-heads.log" 2>/dev/null | tr -d ' ')
    pd_ben=0
    while IFS= read -r pd_head; do
        if grep -qxF -- "$pd_head" "$2/kernel-fault-heads.log" 2>/dev/null; then
            log_info "[PELT-FAULT] rule=PELT_FAULT_REGEX: $pd_head"
        else
            pd_ben=$((pd_ben + 1))
            log_info "[PELT-BENIGN] rule=not attributed to PELT_FAULT_REGEX: $pd_head"
        fi
    done <"$2/kernel-all-heads.log"
    log_info "[PELT-SCAN] $1: collected=${pd_all:-0} fault blocks, benign=$pd_ben, counted=${pd_cnt:-0}"
    if [ -s "$2/kernel-faults.log" ]; then
        pd_first=$(head -n 1 "$2/kernel-fault-heads.log" 2>/dev/null)
        log_info "kernel faults attributed to the scheduler paths in the window:"
        head -n 60 "$2/kernel-faults.log"
        test_result_record FAIL "$1: kernel fault block in scheduler paths during the run, first: ${pd_first:-see $2/kernel-faults.log} (window $pd_n lines)"
        return 0
    fi
    if [ "$pd_ben" -gt 0 ]; then
        log_warn "$1: fault blocks outside the scheduler paths (not judged):"
        head -n 20 "$2/kernel-all-faults.log"
    fi
    log_info "kernel log window $pd_n lines, no scheduler fault"
    test_result_record PASS "$1: no kernel fault in scheduler paths"
}
