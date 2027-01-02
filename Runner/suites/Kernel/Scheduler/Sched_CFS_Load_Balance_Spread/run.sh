#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Sched_CFS_Load_Balance_Spread: CPU-bound CFS tasks stacked on one CPU must
# be spread by the load balancer to one task per CPU once their affinity
# allows every CPU, without a long wait for any further CPU, keep a full
# CPU each, and every migration must be one the kernel accounts for
# (se.nr_migrations, sched_migrate_task and the /proc/schedstat
# load-balance counters agree).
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

TESTNAME="Sched_CFS_Load_Balance_Spread"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=3
TASKS=""
DURATION_MS=4000
STALL_MS=1000
SHARE_MIN=0.75
STEADY_MIN=0.80
QUIET_MAX=50
FOREIGN_MAX=0.50
TRACE_DIR=""
COMM="tkspread$$"
SCHEDSTAT=/proc/schedstat
LLC_MAP=""
LLC_KNOB=""

usage() {
    cat <<EOF
Usage: $0 [--iterations N] [--tasks N] [--duration-ms MS] [--stall-ms MS]
          [--share-min R] [--steady-min R] [--quiet-max PCT]

  --iterations N          judged rounds, each from another start CPU, 1 to 20
                          (default $ITERATIONS)
  --tasks N               CPU-bound tasks, 1 to the number of allowed CPUs
                          (default: allowed CPUs - 1, at least 2, so one CPU
                          stays for the system)
  --duration-ms MS        time after the affinity is widened, 1000 to 60000
                          (default $DURATION_MS); the measured window is its
                          second half, or the MS / 2 after a later spread, so
                          a round lasts up to 2 x MS
  --stall-ms MS           until the tasks occupy distinct CPUs, each further
                          distinct CPU must follow the previous one within
                          this time, 100 to 60000 (default $STALL_MS); the
                          total spread time is a KPI
  --share-min R           every task must get at least this CPU share in the
                          measured window, 0.1 to 1.0 (default $SHARE_MIN)
  --steady-min R          fraction of the measured window's samples with the
                          tasks on distinct CPUs, 0.1 to 1.0 (default $STEADY_MIN)
  --quiet-max PCT         before each round wait (up to 10 s) for a 0.5 s window
                          with every CPU at most PCT busy, 1 to 100 (default $QUIET_MAX)

The share and steady checks are judged only when other tasks used at most
$FOREIGN_MAX CPUs worth of time during the measured window. A round whose tasks
ended with fewer allowed CPUs than given (a cpuset or affinity change by
another agent) is not judged. Needs root for the sched_schedstats sysctl and
tracefs, which are restored on exit. With cache-aware load balancing
(debugfs sched/llc_balancing, CONFIG_SCHED_CACHE) enabled, a failed spread or
steady check is followed by one round from the same CPU with it disabled;
the setting is restored right after. When that round meets the checks, the
verdict says the spread recovered with it disabled (one round, so this is
consistent with, not proof of, cache-aware balancing holding the tasks).
EOF
}

# parse_args <args...>: read the options. Returns 1 on bad input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h)
                usage
                exit 0
                ;;
            --iterations|--tasks|--duration-ms|--stall-ms|--share-min|--steady-min|--quiet-max)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --iterations) ITERATIONS="$2" ;;
                    --tasks) TASKS="$2" ;;
                    --duration-ms) DURATION_MS="$2" ;;
                    --stall-ms) STALL_MS="$2" ;;
                    --share-min) SHARE_MIN="$2" ;;
                    --steady-min) STEADY_MIN="$2" ;;
                    *) QUIET_MAX="$2" ;;
                esac
                shift 2
                ;;
            *)
                return 1
                ;;
        esac
    done
    is_decimal_in_range "$ITERATIONS" 1 20 || return 1
    [ -z "$TASKS" ] || is_decimal_in_range "$TASKS" 1 256 || return 1
    is_decimal_in_range "$DURATION_MS" 1000 60000 || return 1
    is_decimal_in_range "$STALL_MS" 100 60000 || return 1
    is_decimal_in_range "$QUIET_MAX" 1 100 || return 1
    decimal_compare "$SHARE_MIN" ge 0.1 && decimal_compare "$SHARE_MIN" le 1 || return 1
    decimal_compare "$STEADY_MIN" ge 0.1 && decimal_compare "$STEADY_MIN" le 1 || return 1
}

# cleanup: remove the trace instance, restore sched_schedstats and the
# cache-aware balancing switch, and release a debugfs mount this run made.
cleanup() {
    bounded_timeout_cancel >/dev/null 2>&1 || true
    if [ -n "$TRACE_DIR" ]; then
        tracefs_instance_remove "$TRACE_DIR" >/dev/null 2>&1 ||
            log_warn "Could not remove the trace instance $TRACE_DIR"
        TRACE_DIR=""
    fi
    sysfs_saved_restore
    debugfs_release_owned_mount || log_warn "Could not unmount the debugfs this test mounted"
}

# run_round <output> <start-cpu>: one spread workload run, bounded and
# logged (sched_load_client_run), stderr next to <output> (.err). Returns
# the client's exit status.
run_round() {
    sched_load_client_run "$BOUND" "$1" "${1%.txt}.err" spread \
        --tasks "$TASKS" --start-cpu "$2" --cpus "$CPUS_ARG" --duration-ms "$DURATION_MS" \
        --comm "$COMM" --quiet-max "$QUIET_MAX" \
        ${TRACE_DIR:+--trace-on "$TRACE_DIR/tracing_on"}
}

# tasks_narrowed <output>: print "pid:allowed" for every TASK line of a round
# whose Cpus_allowed_list at the end lacks a CPU of $CPUS_ARG. Returns 1 when
# none does.
tasks_narrowed() {
    tn_out=$(sed -n 's/^TASK .* pid=\([0-9]*\) .* allowed=\([^ ]*\).*/\1:\2/p' "$1" |
        while IFS= read -r tn_line; do
            case "${tn_line#*:}" in ""|-) continue ;; esac
            cpu_list_missing "$CPUS_ARG" "${tn_line#*:}" >/dev/null || printf '%s ' "$tn_line"
        done)
    [ -n "$tn_out" ] || return 1
    printf '%s\n' "${tn_out% }"
}

# spread_progress_ok <SPREAD-line>: the tasks reached the target and no wait
# for one more distinct CPU before that exceeded $STALL_MS.
spread_progress_ok() {
    decimal_compare "$(system_resource_field "$1" spread_ms)" ge 0 &&
        decimal_compare "$(system_resource_field "$1" stall_ms)" le "$STALL_MS"
}

# spread_numbers <SPREAD-line>: the spread, progress and placement numbers of
# a round for the console.
spread_numbers() {
    printf 'spread_ms=%s longest_wait_ms=%s (from %s ms at %s distinct) steady=%s min_share=%s other_tasks_cpu=%s' \
        "$(system_resource_field "$1" spread_ms)" "$(system_resource_field "$1" stall_ms)" \
        "$(system_resource_field "$1" stall_from_ms)" "$(system_resource_field "$1" stall_distinct)" \
        "$(system_resource_field "$1" steady_ratio)" "$(system_resource_field "$1" min_share)" \
        "$(system_resource_field "$1" foreign_cpu)"
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $*, see --help for the ranges"
fi
# Seed the wall clock before the first step, so the evidence directory name
# and the console timestamps are not 1970; all durations stay monotonic.
CLOCK_BEFORE=$(date -u '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null)
ensure_reasonable_clock || log_warn "System clock is still before 2020 (no usable RTC or kernel build time); durations stay monotonic"
log_info "Clock: before seeding ${CLOCK_BEFORE:-unreadable}, now $(date -u '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"

command -v python3 >/dev/null 2>&1 ||
    test_result_finish SKIP "python3 is not available: the workload (Runner/utils/sched_load_client.py) forks the CPU-bound tasks and samples their CPU, runtime and nr_migrations"
ALLOWED=$(cpu_allowed_online_list) ||
    test_result_finish FAIL "cannot determine the CPUs this test may use: Cpus_allowed_list in /proc/self/status or /sys/devices/system/cpu/online is unreadable"
NCPU=$(printf '%s\n' "$ALLOWED" | wc -w | tr -d ' ')
log_info "Kernel $(uname -r), CPUs allowed (online, not isolated, Cpus_allowed_list): $ALLOWED"
[ "$NCPU" -ge 2 ] ||
    test_result_finish SKIP "only cpu$ALLOWED is online, allowed and not isolated: load balancing needs at least two CPUs"
if [ -z "$TASKS" ]; then
    TASKS=$((NCPU - 1))
    [ "$TASKS" -ge 2 ] || TASKS=2
fi
if [ "$TASKS" -gt "$NCPU" ]; then
    usage
    test_result_finish FAIL "invalid --tasks $TASKS: more tasks than the $NCPU allowed CPUs ($ALLOWED) cannot each get a CPU, so the spread and share checks would not hold"
fi
TARGET=$TASKS
# shellcheck disable=SC2086 # one argument per CPU
CAPS=$(sched_capacity_map $ALLOWED 2>/dev/null) || CAPS=""
STARTS=""
if [ -n "$CAPS" ]; then
    SUMMARY=$(sched_capacity_summary "$CAPS")
    log_info "CPU capacity (cpu:capacity): $CAPS -> $SUMMARY"
    [ "$(system_resource_field "$SUMMARY" classes)" = 1 ] ||
        log_info "Capacity classes differ, but the target stays one task per CPU: whether a task fits a CPU (util_fits_cpu(), 25% headroom) depends on its utilization at that moment, which its placement changes (a CPU-bound task alone fits no CPU, two sharing a big CPU fit it but not a small one), so no fixed set of fitting CPUs follows from cpu_capacity"
    STARTS="$(system_resource_field "$SUMMARY" min_cpus | cut -d, -f1) $(system_resource_field "$SUMMARY" max_cpus | cut -d, -f1)"
else
    log_info "No cpu_capacity in sysfs, the CPUs are treated as one capacity class"
fi
# shellcheck disable=SC2086 # one argument per CPU
if LLC_MAP=$(sched_llc_map $ALLOWED 2>/dev/null); then
    log_info "Last-level cache groups (cpu*/cache shared_cpu_list): $(sched_llc_groups "$LLC_MAP")"
else
    LLC_MAP=""
    log_info "No cache shared_cpu_list in sysfs: migrations are not split into cross- and intra-LLC moves"
fi
if [ "$(id -u 2>/dev/null)" = 0 ] && debugfs_root_mount_owned && [ -d "$DEBUGFS_ROOT/sched/llc_balancing" ]; then
    llc_conf=""
    for k in enabled aggr_tolerance epoch_period epoch_affinity_timeout overaggr_pct imb_pct; do
        llc_conf="$llc_conf $k=$(read_first_line "$DEBUGFS_ROOT/sched/llc_balancing/$k" 2>/dev/null)"
    done
    log_info "Cache-aware load balancing (CONFIG_SCHED_CACHE, $DEBUGFS_ROOT/sched/llc_balancing):$llc_conf; while a task keeps a preferred last-level cache, regular balancing may refuse to pull it to another one without counting a balance failure"
    [ "$(read_first_line "$DEBUGFS_ROOT/sched/llc_balancing/enabled")" != 1 ] || LLC_KNOB="$DEBUGFS_ROOT/sched/llc_balancing/enabled"
fi
SHELL_CG=$(sed -n 's/^0:://p' /proc/self/cgroup 2>/dev/null)
STARTS="$STARTS ${ALLOWED%% *} ${ALLOWED##* }"
START_LIST=""
for c in $STARTS; do
    case " $START_LIST " in
        *" $c "*) ;;
        *) START_LIST="${START_LIST:+$START_LIST }$c" ;;
    esac
done
log_info "Selection: $TASKS CPU-bound tasks, distinct-CPU target $TARGET, start CPUs in turn: $START_LIST, ${DURATION_MS} ms per round (up to $((DURATION_MS * 2)) ms after a late spread), each further distinct CPU within ${STALL_MS} ms, share >= $SHARE_MIN, steady >= $STEADY_MIN"

LB_OK=0
if [ -r "$SCHEDSTAT" ] && [ "$(awk '$1 == "version" { print $2; exit }' "$SCHEDSTAT")" = 17 ]; then
    if [ -e /proc/sys/kernel/sched_schedstats ] &&
       sysfs_saved_write /proc/sys/kernel/sched_schedstats 1 "$OUT_DIR/schedstats.err"; then
        LB_OK=1
        log_info "sched_schedstats=1 for the test: /proc/schedstat lb_gained counts every load-balance pull"
    else
        log_warn "Cannot enable sched_schedstats ($(cat "$OUT_DIR/schedstats.err" 2>/dev/null)): the /proc/schedstat cross-check is skipped"
    fi
else
    log_warn "No /proc/schedstat version 17 (CONFIG_SCHEDSTATS off or another format: $(head -n 1 "$SCHEDSTAT" 2>/dev/null)): the load-balance counter cross-check is skipped"
fi
if [ "$(id -u 2>/dev/null)" = 0 ] &&
   TRACE_DIR=$(sched_trace_prepare "testkit-spread-$$" "$COMM" sched/sched_migrate_task 2>"$OUT_DIR/trace.err"); then
    log_info "Tracing sched_migrate_task of $COMM in $TRACE_DIR"
else
    TRACE_DIR=""
    log_warn "No sched_migrate_task trace ($(cat "$OUT_DIR/trace.err" 2>/dev/null || printf 'not root')): the trace cross-check is skipped"
fi

# Let a pending NTP step land before the workload, not during it (the
# verdicts use monotonic time; this keeps the console timestamps steady).
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"
CPUS_ARG=$(printf '%s' "$ALLOWED" | tr ' ' ',')
MARK=$(kernel_log_mark 2>/dev/null || true)
BOUND=$((DURATION_MS * 2 / 1000 + 45))
judged=0
attempt=0
diag_start=""
diag_line=""
diag_round=""
ATTRIBUTED=""
: >"$OUT_DIR/kpi.txt"
while [ "$judged" -lt "$ITERATIONS" ] && [ "$attempt" -lt $((ITERATIONS * 2)) ]; do
    attempt=$((attempt + 1))
    idx=$(( (attempt - 1) % $(printf '%s\n' "$START_LIST" | wc -w) + 1 ))
    start=$(printf '%s\n' "$START_LIST" | tr ' ' '\n' | sed -n "${idx}p")
    out="$OUT_DIR/round$attempt.txt"
    [ -z "$TRACE_DIR" ] || : >"$TRACE_DIR/trace" 2>/dev/null || true
    [ "$LB_OK" -eq 0 ] || cat "$SCHEDSTAT" >"$OUT_DIR/round$attempt-schedstat-before.txt" 2>/dev/null
    log_info "Round $attempt: $TASKS tasks pinned to cpu$start, then allowed on cpus $CPUS_ARG"
    run_round "$out" "$start"
    rc=$?
    [ "$LB_OK" -eq 0 ] || cat "$SCHEDSTAT" >"$OUT_DIR/round$attempt-schedstat-after.txt" 2>/dev/null
    line=$(grep '^SPREAD ' "$out" | head -n 1)
    if [ "$rc" -ne 0 ] || [ -z "$line" ]; then
        log_file_tail_with_label CLIENT-ERR "$OUT_DIR/round$attempt.err" 5
        test_result_record FAIL "round $attempt: the spread workload failed (exit $rc): $(read_last_line "$OUT_DIR/round$attempt.err")"
        break
    fi
    quiet=$(grep '^QUIET ' "$out" | head -n 1)
    log_info "round $attempt: $quiet"
    log_info "round $attempt: $line"
    grep '^TASK ' "$out" >"$OUT_DIR/round$attempt-tasks.txt"
    log_file_with_label TASK "$OUT_DIR/round$attempt-tasks.txt"
    log_info "round $attempt placement samples (t_ms distinct cpu-of-each-task), every change:"
    awk '$1 == "SAMPLE" { if ($3 != last || NR == 1) print; last = $3 }' "$out" | head -n 40 >"$OUT_DIR/round$attempt-samples.txt"
    log_file_with_label SAMPLE "$OUT_DIR/round$attempt-samples.txt"
    if [ "$(system_resource_field "$quiet" ok)" = 0 ]; then
        log_warn "round $attempt not judged: no 0.5 s window with every CPU at most ${QUIET_MAX}% busy within 10 s ($(system_resource_field "$quiet" busy)); retrying"
        continue
    fi
    cgroups=$(sed -n 's/^TASK .* cgroup=\([^ ]*\).*/\1/p' "$out" | sort -u | tr '\n' ' ')
    cgroups=${cgroups% }
    if narrowed=$(tasks_narrowed "$out"); then
        log_warn "round $attempt not judged: tasks ended with fewer allowed CPUs than $CPUS_ARG (pid:Cpus_allowed_list $narrowed; cgroups $cgroups), a cpuset or affinity change by another agent; retrying"
        continue
    fi
    moved=$(sed -n 's/^TASK .* cgroup=\([^ ]*\).*/\1/p' "$out" | sort -u | grep -vxF -- "${SHELL_CG:-/}" | tr '\n' ' ')
    moved=${moved% }
    [ -z "$moved" ] || log_warn "round $attempt: tasks ended in cgroup(s) $moved, not the test's ${SHELL_CG:-unknown}: another agent moved them (their cpu.weight or limits then differ from other tasks')"
    if [ "$(system_resource_field "$line" stacked_ok)" != 1 ]; then
        test_result_record FAIL "round $attempt: the tasks pinned to cpu$start were not all on cpu$start before the affinity was widened (stacked CPUs: $(grep '^TASK ' "$out" | sed -n 's/.* stacked_cpu=\([0-9-]*\).*/\1/p' | tr '\n' ' ')): sched_setaffinity() was not honoured"
        judged=$((judged + 1))
        continue
    fi
    foreign=$(system_resource_field "$line" foreign_cpu)
    loaded=0
    decimal_compare "$foreign" le "$FOREIGN_MAX" || loaded=1
    spread_ms=$(system_resource_field "$line" spread_ms)
    stall_ms=$(system_resource_field "$line" stall_ms)

    # Spread: sched_balance_rq() (load_balance) from the idle CPUs, newly idle
    # and nohz idle balancing pull runnable tasks off the stacked CPU, so
    # every task gets its own CPU (one per CPU, group_overloaded to has_spare).
    # Each pull is a separate balancing decision, and the number of pulls in
    # turn grows with the CPUs and cache domains, so the progress between
    # them is judged and the total time is a KPI.
    if spread_progress_ok "$line"; then
        test_result_record PASS "round $attempt: $TASKS tasks stacked on cpu$start reached $TARGET distinct CPUs after $spread_ms ms, the longest wait for one more distinct CPU was $stall_ms ms (limit $STALL_MS)"
    elif [ "$loaded" -eq 1 ]; then
        log_warn "round $attempt not judged: the spread stalled ($(spread_numbers "$line")) while other tasks used $foreign CPUs ($(system_resource_field "$line" busy)); retrying"
        continue
    elif ! decimal_compare "$spread_ms" ge 0; then
        test_result_record FAIL "round $attempt: $TASKS tasks stacked on cpu$start never reached $TARGET distinct CPUs (at most $(system_resource_field "$line" stall_distinct), $(system_resource_field "$line" end_distinct) at the end; no further CPU for the last $stall_ms ms), with other tasks using only $foreign CPUs: the load balancer left runnable tasks stacked next to idle CPUs"
        [ -n "$diag_start" ] || { diag_start=$start; diag_round=$attempt; diag_line=$line; }
    else
        test_result_record FAIL "round $attempt: $TASKS tasks stacked on cpu$start waited $stall_ms ms (limit $STALL_MS) for one more distinct CPU, from $(system_resource_field "$line" stall_from_ms) ms at $(system_resource_field "$line" stall_distinct) distinct CPUs, and reached $TARGET only after $spread_ms ms, with other tasks using only $foreign CPUs: the load balancer left runnable tasks stacked next to idle CPUs"
        [ -n "$diag_start" ] || { diag_start=$start; diag_round=$attempt; diag_line=$line; }
    fi
    judged=$((judged + 1))

    steady=$(system_resource_field "$line" steady_ratio)
    min_share=$(system_resource_field "$line" min_share)
    if [ "$loaded" -eq 1 ]; then
        log_warn "round $attempt: steady placement and CPU share not judged, other tasks used $foreign CPUs (> $FOREIGN_MAX) in the measured window"
    else
        if decimal_compare "$steady" ge "$STEADY_MIN"; then
            test_result_record PASS "round $attempt: tasks stayed on $TARGET distinct CPUs in $steady of the measured window's samples"
        else
            test_result_record FAIL "round $attempt: tasks were on $TARGET distinct CPUs in only $steady of the measured window's samples (minimum $STEADY_MIN): the balanced placement did not hold"
            [ -n "$diag_start" ] || { diag_start=$start; diag_round=$attempt; diag_line=$line; }
        fi
        if ! decimal_compare "$min_share" ge 0; then
            sched_note_unavailable "CPU share unavailable: the runtime of a task could not be read from /proc/<pid>/schedstat, so the share check did not run"
        elif decimal_compare "$min_share" ge "$SHARE_MIN"; then
            test_result_record PASS "round $attempt: every task got at least $min_share of a CPU (median $(system_resource_field "$line" median_share)) over $(system_resource_field "$line" window_ms) ms"
        else
            test_result_record FAIL "round $attempt: a task got only $min_share of a CPU over $(system_resource_field "$line" window_ms) ms (minimum $SHARE_MIN, median $(system_resource_field "$line" median_share)): tasks still shared a CPU after the spread"
        fi
    fi

    # Migration accounting: set_task_cpu() counts se.nr_migrations once per
    # CPU change and emits sched_migrate_task just before; the CPU-bound tasks
    # never sleep, so every move is a load-balance pull (detach_tasks() or
    # detach_one_task(), both counted in lb_gained).
    migs=$(system_resource_field "$line" migrations)
    need=$((TARGET - 1))
    if ! decimal_compare "$migs" ge 0; then
        sched_note_unavailable "se.nr_migrations unavailable: it could not be read from /proc/<pid>/sched of every task, so the migration accounting checks did not run"
        migs="-"
    elif decimal_compare "$migs" ge "$need"; then
        test_result_record PASS "round $attempt: the tasks migrated $migs times (se.nr_migrations), at least the $need moves the spread needs"
    else
        test_result_record FAIL "round $attempt: se.nr_migrations of the tasks grew by $migs, fewer than the $need moves needed to spread them to $TARGET CPUs: migrations are not accounted"
    fi
    tr_count="-"
    if [ -n "$TRACE_DIR" ] && [ "$migs" != "-" ]; then
        cp "$TRACE_DIR/trace" "$OUT_DIR/round$attempt.trace" 2>/dev/null || true
        sched_trace_migrations "$OUT_DIR/round$attempt.trace" >"$OUT_DIR/round$attempt.migrations" 2>/dev/null || true
        tr_count=$(wc -l <"$OUT_DIR/round$attempt.migrations" | tr -d ' ')
        overruns=$(tracefs_instance_overruns "$TRACE_DIR" 2>/dev/null || printf '0')
        log_info "round $attempt sched_migrate_task of $COMM with orig_cpu != dest_cpu (timestamp pid orig dest), $tr_count events, overruns $overruns:"
        log_file_with_label TRACE "$OUT_DIR/round$attempt.migrations" 30
        if [ -n "$LLC_MAP" ]; then
            t_mid=$(system_resource_field "$line" window_ns)
            case "$t_mid" in ""|-*) t_mid=- ;; esac
            log_info "round $attempt migrations: before the measured window $(sched_trace_llc_moves "$OUT_DIR/round$attempt.migrations" "$LLC_MAP" - "$t_mid"), in it $(sched_trace_llc_moves "$OUT_DIR/round$attempt.migrations" "$LLC_MAP" "$t_mid" -) (a move between last-level caches takes a task off its preferred cache)"
        fi
        if [ "${overruns:-0}" != 0 ]; then
            log_warn "round $attempt: the trace buffer overran ($overruns), the event count is not compared"
        elif [ "$tr_count" = "$migs" ]; then
            test_result_record PASS "round $attempt: $tr_count sched_migrate_task events changed the CPU, equal to the se.nr_migrations growth"
        else
            test_result_record FAIL "round $attempt: $tr_count sched_migrate_task events changed the CPU of the tasks but se.nr_migrations grew by $migs: set_task_cpu() accounting and the tracepoint disagree"
        fi
    fi
    lb="-"
    if [ "$LB_OK" -eq 1 ] && [ "$migs" != "-" ]; then
        b=$(sched_schedstat_lb_totals "$OUT_DIR/round$attempt-schedstat-before.txt")
        a=$(sched_schedstat_lb_totals "$OUT_DIR/round$attempt-schedstat-after.txt")
        if [ -n "$a" ] && [ -n "$b" ]; then
            lb=$(( $(system_resource_field "$a" lb_gained) - $(system_resource_field "$b" lb_gained) ))
            log_info "round $attempt /proc/schedstat delta: lb_gained=$lb (busy $(( $(system_resource_field "$a" lb_gained_busy) - $(system_resource_field "$b" lb_gained_busy) )) idle $(( $(system_resource_field "$a" lb_gained_idle) - $(system_resource_field "$b" lb_gained_idle) )) newidle $(( $(system_resource_field "$a" lb_gained_newidle) - $(system_resource_field "$b" lb_gained_newidle) ))) alb_pushed=$(( $(system_resource_field "$a" alb_pushed) - $(system_resource_field "$b" alb_pushed) )) lb_count=$(( $(system_resource_field "$a" lb_count) - $(system_resource_field "$b" lb_count) )) over $(system_resource_field "$a" domains) domain lines"
            if decimal_compare "$lb" ge "$migs"; then
                test_result_record PASS "round $attempt: /proc/schedstat lb_gained grew by $lb, covering the $migs load-balance migrations of the tasks"
            else
                test_result_record FAIL "round $attempt: /proc/schedstat lb_gained grew by only $lb while the busy tasks migrated $migs times: load-balance pulls are not counted"
            fi
        else
            log_warn "round $attempt: /proc/schedstat could not be parsed, the counter cross-check is skipped"
        fi
    fi
    printf 'round=%s start_cpu=%s spread_ms=%s stall_ms=%s steady_ratio=%s min_share=%s migrations=%s trace=%s lb_gained=%s foreign_cpu=%s\n' \
        "$attempt" "$start" "$spread_ms" "$stall_ms" "$steady" "$min_share" "$migs" "$tr_count" "$lb" "$foreign" >>"$OUT_DIR/kpi.txt"
    leftover=$(system_resource_field "$line" leftover)
    [ "$leftover" = 0 ] || test_result_record FAIL "round $attempt: $leftover workload tasks were still present after SIGKILL and waitpid()"
done

# A/B round for a failed spread or steady check: the same start CPU with
# cache-aware balancing disabled. While it is active, migrate_degrades_llc()
# refuses regular pulls out of a task's preferred LLC, and, on an
# asymmetric-capacity domain, pulls of a task that fits its source CPU but
# not the destination (task_misfits_asym_cpu()), setting LBF_LLC_PINNED,
# which does not count a balance failure. When the round without it meets
# the spread and steady checks, that logic held the tasks.
if [ -n "$diag_start" ] && [ -n "$LLC_KNOB" ]; then
    if sysfs_saved_write "$LLC_KNOB" 0 "$OUT_DIR/llc.err"; then
        out="$OUT_DIR/ab-llc-off.txt"
        [ -z "$TRACE_DIR" ] || : >"$TRACE_DIR/trace" 2>/dev/null || true
        log_info "A/B round: cache-aware balancing disabled ($LLC_KNOB=0), $TASKS tasks pinned to cpu$diag_start as in round $diag_round"
        run_round "$out" "$diag_start" || log_warn "the A/B round failed: $(read_last_line "$OUT_DIR/ab-llc-off.err")"
        sysfs_saved_write "$LLC_KNOB" 1 "$OUT_DIR/llc.err" ||
            log_warn "could not re-enable cache-aware balancing now ($(cat "$OUT_DIR/llc.err" 2>/dev/null)), it is restored on exit"
        dline=$(grep '^SPREAD ' "$out" | head -n 1)
        if [ -n "$dline" ]; then
            ab_on="round $diag_round, cache-aware balancing enabled: $(spread_numbers "$diag_line")"
            ab_off="A/B round, disabled: $(spread_numbers "$dline")"
            log_info "A/B from cpu$diag_start (limits: wait $STALL_MS ms, steady $STEADY_MIN): $ab_on; $ab_off; $(grep '^QUIET ' "$out" | head -n 1)"
            awk '$1 == "SAMPLE" { if ($3 != last || NR == 1) print; last = $3 }' "$out" | head -n 40 >"$OUT_DIR/ab-llc-off-samples.txt"
            log_file_with_label AB-SAMPLE "$OUT_DIR/ab-llc-off-samples.txt"
            if [ -n "$TRACE_DIR" ] && [ -n "$LLC_MAP" ]; then
                cp "$TRACE_DIR/trace" "$OUT_DIR/ab-llc-off.trace" 2>/dev/null || true
                sched_trace_migrations "$OUT_DIR/ab-llc-off.trace" >"$OUT_DIR/ab-llc-off.migrations" 2>/dev/null &&
                    log_info "A/B round migrations: $(sched_trace_llc_moves "$OUT_DIR/ab-llc-off.migrations" "$LLC_MAP" - -)"
            fi
            if ! decimal_compare "$(system_resource_field "$dline" foreign_cpu)" le "$FOREIGN_MAX"; then
                log_warn "A/B round inconclusive: other tasks used $(system_resource_field "$dline" foreign_cpu) CPUs (> $FOREIGN_MAX)"
            elif spread_progress_ok "$dline" &&
                 decimal_compare "$(system_resource_field "$dline" steady_ratio)" ge "$STEADY_MIN"; then
                ATTRIBUTED="spread recovered with cache-aware balancing disabled (one A/B round), consistent with it holding the tasks: from cpu$diag_start, $ab_on; $ab_off (limits: wait $STALL_MS ms, steady $STEADY_MIN)"
                log_fail "$ATTRIBUTED"
            else
                log_info "The A/B round failed the spread or steady check too: cache-aware balancing does not explain the failure"
            fi
        fi
    else
        log_warn "Cannot disable cache-aware balancing for an A/B round: $(cat "$OUT_DIR/llc.err" 2>/dev/null)"
    fi
fi

log_info "KPI per round:"
log_file_with_label KPI "$OUT_DIR/kpi.txt"
sched_kpi_summary "$OUT_DIR/kpi.txt" spread_ms stall_ms min_share
sched_kernel_fault_check "$MARK" "$OUT_DIR" scheduler || true

if [ "$judged" -eq 0 ]; then
    test_result_finish_skip_unless_failed "no round could be judged in $attempt attempts: other load kept the CPUs busy (see the round lines above)"
fi
[ "$judged" -ge "$ITERATIONS" ] || log_warn "only $judged of $ITERATIONS rounds were judged in $attempt attempts"
if [ -n "$ATTRIBUTED" ]; then
    test_result_finish FAIL "$TESTNAME FAIL: $ATTRIBUTED (passed=${TEST_RESULT_PASS_COUNT:-0} failed=${TEST_RESULT_FAIL_COUNT:-0} skipped=${TEST_RESULT_SKIP_COUNT:-0})"
fi
if [ -n "$SCHED_UNAVAILABLE" ]; then
    test_result_finish_skip_unless_failed "$SCHED_UNAVAILABLE"
fi
test_result_finish
