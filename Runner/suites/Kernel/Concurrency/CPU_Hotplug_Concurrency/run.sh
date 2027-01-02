#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Cycle two hot-pluggable CPUs offline/online at the same time, one from this
# shell and one from a background worker, while a CPU-bound task pinned to
# every other CPU keeps running. Every request is time bounded; the suite
# checks each worker's cycles, that the load kept running on its CPUs, that no
# CPU was lost and that the kernel logged no hotplug fault.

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

TESTNAME="CPU_Hotplug_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ITERATIONS=10
SEL_CPUS=""
LOAD=1
TIMEOUT=600

usage() {
    cat <<EOF
Usage: $0 [--iterations N] [--cpus A,B] [--load 0|1] [--timeout S] [--help]

  --iterations N  Offline/online cycles each of the two workers runs,
                  1 to 1000 (default $ITERATIONS)
  --cpus A,B      The two hot-pluggable CPUs to cycle (default: two from
                  different clusters when possible, avoiding CPU0)
  --load 0|1      1 runs a CPU-bound task pinned to every other online CPU
                  during the cycles (default $LOAD)
  --timeout S     Bound for the whole run, 60 to 86400 (default $TIMEOUT)
EOF
}

# parse_args <args...>
# Parse the command line into the suite settings.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --iterations|--cpus|--load|--timeout)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --iterations) ITERATIONS=$2 ;;
                    --cpus) SEL_CPUS=$2 ;;
                    --load) LOAD=$2 ;;
                    --timeout) TIMEOUT=$2 ;;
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

# check_range <option> <value> <min> <max>
# FAIL the run when value is not a decimal within [min, max].
check_range() {
    case "$2" in
        ''|*[!0-9]*) test_result_finish FAIL "$1 must be a decimal number, got '$2'" ;;
    esac
    if [ "${#2}" -gt 6 ] || [ "$2" -lt "$3" ] || [ "$2" -gt "$4" ]; then
        test_result_finish FAIL "$1 must be between $3 and $4, got '$2'"
    fi
}

parse_args "$@"

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

check_range --iterations "$ITERATIONS" 1 1000
check_range --load "$LOAD" 0 1
check_range --timeout "$TIMEOUT" 60 86400

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr cat sort taskset wc date sleep kill readlink; then
    test_result_finish SKIP "Image-provided utilities for CPU hotplug are unavailable (awk grep sed tr cat sort taskset wc date sleep kill readlink)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

[ "$(id -u)" -eq 0 ] || test_result_finish FAIL "CPU hotplug needs root to write /sys/devices/system/cpu/cpuN/online"
BASE_ONLINE=$(read_first_line /sys/devices/system/cpu/online)
kernel_cpu_list_valid "$BASE_ONLINE" ||
    test_result_finish FAIL "/sys/devices/system/cpu/online is unreadable or malformed ('$BASE_ONLINE')"
ONLINE=$(expand_cpu_list "$BASE_ONLINE" | tr '\n' ' ')
online_count=$(printf '%s\n' "$ONLINE" | wc -w | tr -d '[:space:]')
[ "$online_count" -ge 3 ] ||
    test_result_finish SKIP "Only $online_count CPUs are online ($BASE_ONLINE), two CPUs cycling at once need at least three"
CAPABLE=$(cpu_hotplug_capable_cpus | tr '\n' ' ')
cap_count=$(printf '%s\n' "$CAPABLE" | wc -w | tr -d '[:space:]')
if [ "$cap_count" -lt 2 ]; then
    hp_cfg=$(kernel_config_state CONFIG_HOTPLUG_CPU 2>/dev/null || printf 'unknown\n')
    if [ "$hp_cfg" = y ] && [ "$cap_count" -eq 0 ]; then
        test_result_finish FAIL "CONFIG_HOTPLUG_CPU=y but no online CPU of $BASE_ONLINE has a writable cpuN/online"
    fi
    test_result_finish SKIP "Only $cap_count online CPU is hot-pluggable (${CAPABLE:-none}, CONFIG_HOTPLUG_CPU=$hp_cfg), concurrent hotplug needs two"
fi

if [ -n "$SEL_CPUS" ]; then
    CPU_A=${SEL_CPUS%%,*}
    CPU_B=${SEL_CPUS#*,}
    for hp_cpu in "$CPU_A" "$CPU_B"; do
        case " $CAPABLE " in
            *" $hp_cpu "*) ;;
            *) test_result_finish FAIL "--cpus '$SEL_CPUS' must name two online hot-pluggable CPUs (hot-pluggable: $CAPABLE)" ;;
        esac
    done
    [ "$CPU_A" != "$CPU_B" ] || test_result_finish FAIL "--cpus '$SEL_CPUS' must name two different CPUs"
else
    # Keep the boot CPU, which serves most interrupts, out of the cycles when
    # two other CPUs can be cycled.
    pool=$CAPABLE
    if [ "$(printf '%s\n' "$CAPABLE" | tr ' ' '\n' | grep -c '^[1-9][0-9]*$')" -ge 2 ]; then
        pool=$(printf '%s\n' "$CAPABLE" | tr ' ' '\n' | grep '^[1-9][0-9]*$' | tr '\n' ' ')
    fi
    CPU_A=$(printf '%s\n' "$pool" | tr ' ' '\n' | grep . | tail -n 1)
    key_a=$(cpu_cluster_key "$CPU_A")
    CPU_B=""
    for hp_cpu in $pool; do
        [ "$hp_cpu" != "$CPU_A" ] || continue
        [ -n "$CPU_B" ] || CPU_B=$hp_cpu
        if [ "$(cpu_cluster_key "$hp_cpu")" != "$key_a" ]; then
            CPU_B=$hp_cpu
            break
        fi
    done
fi
LOAD_CPUS=""
for hp_cpu in $ONLINE; do
    [ "$hp_cpu" = "$CPU_A" ] || [ "$hp_cpu" = "$CPU_B" ] || LOAD_CPUS="$LOAD_CPUS $hp_cpu"
done
log_info "Kernel: $(uname -r) online: $BASE_ONLINE hot-pluggable: $CAPABLE"
log_info "Cycling CPU$CPU_A ($(cpu_cluster_key "$CPU_A")) from this shell and CPU$CPU_B ($(cpu_cluster_key "$CPU_B")) from a worker, $ITERATIONS cycles each, CPU-bound load: $([ "$LOAD" -eq 1 ] && printf 'CPUs%s' "$LOAD_CPUS" || printf 'off')"

GO_FLAG="$OUT_DIR/go"
WORKER_PID=""
LOAD_PIDS=""
# stop_workers
# Stop the background hotplug worker and the load tasks and wait for them.
stop_workers() {
    rm -f "$GO_FLAG"
    for sw_pid in $WORKER_PID $LOAD_PIDS; do
        kill "$sw_pid" 2>/dev/null || true
    done
    for sw_pid in $WORKER_PID $LOAD_PIDS; do
        wait "$sw_pid" 2>/dev/null || true
    done
    WORKER_PID=""
    LOAD_PIDS=""
}

cpu_hotplug_reset_registry
# cleanup
# Stop owned tasks, then bring both cycled CPUs back online.
cleanup() {
    stop_workers
    if ! cpu_hotplug_cleanup_registered; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Concurrent CPU hotplug interrupted"' HUP INT TERM
# Register both CPUs before any request, the worker's registry is its own.
cpu_hotplug_record_offlined_cpu "$CPU_A"
cpu_hotplug_record_offlined_cpu "$CPU_B"
deadline=$(($(get_monotonic_seconds) + TIMEOUT))
# shellcheck disable=SC2034 # Bound consumed by the shared hotplug helpers.
CPU_HOTPLUG_DEADLINE=$deadline
mark=$(kernel_log_mark 2>/dev/null || printf '0\n')

clk_tck=$(getconf CLK_TCK 2>/dev/null || printf '100\n')
is_unsigned_number "$clk_tck" && [ "$clk_tck" -gt 0 ] || clk_tck=100
LOAD_TABLE="$OUT_DIR/load.tsv"
: >"$LOAD_TABLE"
if [ "$LOAD" -eq 1 ]; then
    for hp_cpu in $LOAD_CPUS; do
        taskset -c "$hp_cpu" sh -c 'while :; do :; done' >/dev/null 2>&1 &
        LOAD_PIDS="$LOAD_PIDS $!"
        printf '%s %s\n' "$hp_cpu" "$!" >>"$LOAD_TABLE"
    done
fi

# Worker B: waits for the start flag, then runs its cycles and records one
# line per cycle with the uptime it finished at.
WORKER_LOG="$OUT_DIR/worker-cpu$CPU_B.tsv"
B_DIR="$OUT_DIR/writes-cpu$CPU_B"
A_DIR="$OUT_DIR/writes-cpu$CPU_A"
mkdir -p "$B_DIR" "$A_DIR" || test_result_finish FAIL "Cannot create request logs under $OUT_DIR"
(
    w=0
    while [ ! -e "$GO_FLAG" ] && [ "$w" -lt 30 ]; do
        sleep 1
        w=$((w + 1))
    done
    [ -e "$GO_FLAG" ] || exit 1
    n=1
    while [ "$n" -le "$ITERATIONS" ]; do
        if why=$(cpu_hotplug_cycle_once "$CPU_B" "$B_DIR"); then
            printf '%s\tPASS\t%s\n' "$n" "$(awk '{ print $1 }' /proc/uptime)"
        else
            printf '%s\tFAIL\t%s\t%s\n' "$n" "$(awk '{ print $1 }' /proc/uptime)" "$why"
            exit 1
        fi
        n=$((n + 1))
    done
) >"$WORKER_LOG" 2>"$OUT_DIR/worker-cpu$CPU_B.err" &
WORKER_PID=$!

# Sample the load tasks' CPU time when both workers start.
sleep 1
: >"$OUT_DIR/load-start.txt"
while read -r l_cpu l_pid; do
    printf '%s %s %s\n' "$l_cpu" "$l_pid" "$(awk '{ print $14 + $15 }' "/proc/$l_pid/stat" 2>/dev/null)" >>"$OUT_DIR/load-start.txt"
done <"$LOAD_TABLE"
t_start=$(get_monotonic_seconds)
up_start=$(awk '{ print $1 }' /proc/uptime)
: >"$GO_FLAG"

MAIN_LOG="$OUT_DIR/main-cpu$CPU_A.tsv"
: >"$MAIN_LOG"
a_ok=0
a_fail=""
n=1
while [ "$n" -le "$ITERATIONS" ]; do
    if [ "$(get_monotonic_seconds)" -ge "$deadline" ]; then
        a_fail="run deadline of $TIMEOUT s reached before cycle $n"
        break
    fi
    if why=$(cpu_hotplug_cycle_once "$CPU_A" "$A_DIR"); then
        printf '%s\tPASS\t%s\n' "$n" "$(awk '{ print $1 }' /proc/uptime)" >>"$MAIN_LOG"
        a_ok=$((a_ok + 1))
    else
        printf '%s\tFAIL\t%s\t%s\n' "$n" "$(awk '{ print $1 }' /proc/uptime)" "$why" >>"$MAIN_LOG"
        a_fail="cycle $n: $why"
        break
    fi
    n=$((n + 1))
done
up_end=$(awk '{ print $1 }' /proc/uptime)

# Wait for worker B within the run bound, a hang is a failure.
remaining=$((deadline - $(get_monotonic_seconds)))
[ "$remaining" -gt 0 ] || remaining=1
b_hung=0
wait_pids_bounded "$remaining" "$OUT_DIR/worker-wait.txt" "$WORKER_PID" || b_hung=1
b_rc=$(awk '{ print $2; exit }' "$OUT_DIR/worker-wait.txt")
WORKER_PID=""
t_end=$(get_monotonic_seconds)

# Load: every task still alive on its own CPU and it kept consuming CPU time.
load_bad=""
load_ok=0
elapsed=$((t_end - t_start))
[ "$elapsed" -gt 0 ] || elapsed=1
while read -r l_cpu l_pid l_t0; do
    if ! kill -0 "$l_pid" 2>/dev/null; then
        load_bad="$load_bad CPU$l_cpu(task $l_pid exited)"
        continue
    fi
    l_now=$(awk '{ print $39, $14 + $15 }' "/proc/$l_pid/stat" 2>/dev/null)
    l_ran=${l_now%% *}
    l_t1=${l_now#* }
    if [ "$l_ran" != "$l_cpu" ]; then
        load_bad="$load_bad CPU$l_cpu(task now on CPU$l_ran)"
    elif ! is_unsigned_number "$l_t0" || ! is_unsigned_number "$l_t1"; then
        load_bad="$load_bad CPU$l_cpu(CPU time unreadable: '$l_t0' '$l_t1')"
    elif [ $((l_t1 - l_t0)) -lt $((elapsed * clk_tck / 4)) ]; then
        load_bad="$load_bad CPU$l_cpu(only $((l_t1 - l_t0)) of $((elapsed * clk_tck)) ticks in ${elapsed}s)"
    else
        load_ok=$((load_ok + 1))
    fi
done <"$OUT_DIR/load-start.txt"
stop_workers

b_ok=$(awk -F '\t' '$2 == "PASS" { n++ } END { print n + 0 }' "$WORKER_LOG")
b_fail=$(awk -F '\t' '$2 == "FAIL" { print "cycle " $1 ": " $4; exit }' "$WORKER_LOG")
# Overlap: worker cycles that finished while this shell was cycling CPU A.
overlap=$(awk -F '\t' -v s="$up_start" -v e="$up_end" '$2 == "PASS" && $3 > s && $3 < e { n++ } END { print n + 0 }' "$WORKER_LOG")
log_info "CPU$CPU_A: $a_ok/$ITERATIONS cycles, CPU$CPU_B: $b_ok/$ITERATIONS cycles, $overlap worker cycles overlapped, load tasks ok: $load_ok, window ${elapsed}s"

if [ -n "$a_fail" ]; then
    test_result_record FAIL "CPU$CPU_A $a_fail while CPU$CPU_B was cycled concurrently, see $MAIN_LOG"
else
    test_result_record PASS "CPU$CPU_A completed $a_ok offline/online cycles while CPU$CPU_B was cycled concurrently"
fi
if [ "$b_hung" -eq 1 ]; then
    test_result_record FAIL "The worker cycling CPU$CPU_B did not finish within $TIMEOUT s, a hotplug request hung after cycle $b_ok, see $WORKER_LOG and $B_DIR"
elif [ -n "$b_fail" ]; then
    test_result_record FAIL "CPU$CPU_B $b_fail while CPU$CPU_A was cycled concurrently, see $WORKER_LOG"
elif [ "$b_ok" -ne "$ITERATIONS" ]; then
    test_result_record FAIL "The worker cycling CPU$CPU_B completed $b_ok of $ITERATIONS cycles (exit $b_rc), see $OUT_DIR/worker-cpu$CPU_B.err"
else
    test_result_record PASS "CPU$CPU_B completed $b_ok offline/online cycles while CPU$CPU_A was cycled concurrently"
fi
if [ -z "$a_fail" ] && [ -z "$b_fail" ] && [ "$b_hung" -eq 0 ] && [ "$overlap" -eq 0 ]; then
    test_result_record FAIL "No CPU$CPU_B cycle finished while CPU$CPU_A was cycling (window $up_start-$up_end s), the workers did not overlap"
fi
if [ "$LOAD" -eq 1 ]; then
    if [ -n "$load_bad" ]; then
        test_result_record FAIL "CPU-bound load did not keep running on its pinned CPUs:$load_bad"
    else
        test_result_record PASS "CPU-bound load kept running on CPUs$LOAD_CPUS through the concurrent hotplug"
    fi
fi

if ! cpu_hotplug_cleanup_registered; then
    test_result_record FAIL "CPU$CPU_A or CPU$CPU_B could not be brought back online"
fi
final_online=$(read_first_line /sys/devices/system/cpu/online)
if [ "$final_online" = "$BASE_ONLINE" ]; then
    test_result_record PASS "All CPUs are online again ($final_online)"
else
    test_result_record FAIL "Online CPUs are '$final_online' after the run, expected '$BASE_ONLINE', CPUs were lost"
fi
if kernel_log_since "$mark" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    if cpu_hotplug_scan_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-other-faults.log"; then
        log_file_with_label_escaped HOTPLUG-FAULT "$OUT_DIR/kernel-faults.log"
        test_result_record FAIL "The kernel logged hotplug faults during the concurrent cycles: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    else
        test_result_record PASS "No hotplug, PSCI, cpuidle, lockup or stall fault was logged"
    fi
    if [ -s "$OUT_DIR/kernel-other-faults.log" ]; then
        log_warn "The kernel logged $(wc -l <"$OUT_DIR/kernel-other-faults.log") fault lines whose stack is outside the hotplug and idle paths, not counted against hotplug: $(head -n 1 "$OUT_DIR/kernel-other-faults.log")"
        log_file_with_label_escaped KERNEL-OTHER "$OUT_DIR/kernel-other-faults.log" 10
    fi
else
    log_warn "The kernel log is unavailable, kernel faults during the run are not checked"
fi

test_result_finish
