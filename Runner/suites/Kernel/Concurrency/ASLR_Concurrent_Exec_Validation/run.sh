#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate userspace ASLR under concurrent execution: workers pinned to every
# online CPU start together and execute fresh processes in parallel, while a
# reader drains the kernel CRNG through /dev/urandom. Each worker's samples
# must be complete and run on its CPU, and across all samples no region and
# no full layout may repeat more often than a uniform source of the kernel's
# randomization width allows. No new kernel errors may be logged.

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
. "$TOOLS/functestlib.sh"

TESTNAME="ASLR_Concurrent_Exec_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

WORKERS_PER_CPU=2
LAUNCHES=256
RNG_LOAD=1
FALLBACK_MIN_BITS=8
ASLR_LOG_REGEX='binfmt_elf|vdso'
ASLR_FAULT_REGEX='binfmt_elf|vdso|load_elf_binary|arch_setup_additional_pages|arch_mmap_rnd|arch_randomize_brk|randomize_page|randomize_stack_top|setup_arg_pages'

usage() {
    cat <<EOF
Usage: $0 [--workers-per-cpu N] [--launches N] [--rng-load 0|1] [--help]

  --workers-per-cpu  Concurrent workers per online CPU, 1 to 8, at most 128
                     in total (default $WORKERS_PER_CPU).
  --launches         Fresh executions per worker, 8 to 512 (default $LAUNCHES).
  --rng-load         1 reads /dev/urandom in the background during the run,
                     sharing the kernel CRNG with exec randomization
                     (default $RNG_LOAD).
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --workers-per-cpu|--launches|--rng-load)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --workers-per-cpu) WORKERS_PER_CPU=$2 ;;
                    --launches) LAUNCHES=$2 ;;
                    --rng-load) RNG_LOAD=$2 ;;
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

parse_args "$@"

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

if ! is_unsigned_number "$WORKERS_PER_CPU" || [ "$WORKERS_PER_CPU" -lt 1 ] || [ "$WORKERS_PER_CPU" -gt 8 ]; then
    test_result_finish FAIL "--workers-per-cpu must be an integer from 1 to 8, got '$WORKERS_PER_CPU'"
fi
if ! is_unsigned_number "$LAUNCHES" || [ "$LAUNCHES" -lt 8 ] || [ "$LAUNCHES" -gt 512 ]; then
    test_result_finish FAIL "--launches must be an integer from 8 to 512, got '$LAUNCHES'"
fi
case "$RNG_LOAD" in
    0|1) ;;
    *) test_result_finish FAIL "--rng-load must be 0 or 1, got '$RNG_LOAD'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr cat od readlink sort head wc grep mkfifo; then
    test_result_finish SKIP "Image-provided utilities for concurrent ASLR validation are unavailable (awk sed tr cat od readlink sort head wc grep mkfifo)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

WORKER_PIDS=""
RNG_PID=""

# cleanup
# Stop workers and the CRNG reader and close the start barrier.
cleanup() {
    for pid in $WORKER_PIDS $RNG_PID; do
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done
    WORKER_PIDS=""
    RNG_PID=""
    worker_barrier_close
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Concurrent ASLR validation interrupted"' HUP INT TERM

aslr_sampling_context
case $? in
    0) ;;
    2) test_result_finish SKIP "$ASLR_REASON" ;;
    *) test_result_finish FAIL "$ASLR_REASON" ;;
esac
if [ "$ASLR_LEVEL" -eq 0 ]; then
    test_result_finish FAIL "kernel.randomize_va_space is 0, userspace ASLR is disabled"
fi
log_info "Kernel $(uname -r 2>/dev/null), randomize_va_space=$ASLR_LEVEL, $ASLR_RND_FILE=${ASLR_RND_BITS:-unreadable}, page shift ${ASLR_PAGE_SHIFT:-unknown}"
log_info "Sampling program: $ASLR_PROGRAM -> $ASLR_PROGRAM_REAL (ELF type $ASLR_PROGRAM_TYPE)"

CPUS=$(get_online_cpus | tr '\n' ' ')
NCPU=$(printf '%s\n' "$CPUS" | wc -w | tr -d ' ')
[ "$NCPU" -gt 0 ] || test_result_finish FAIL "Cannot read the online CPU list from /sys/devices/system/cpu/online"
PIN=1
if ! command -v taskset >/dev/null 2>&1; then
    PIN=0
    log_warn "taskset is unavailable, workers run unpinned and CPU coverage is not checked"
fi
WORKERS=$((NCPU * WORKERS_PER_CPU))
[ "$WORKERS" -gt 128 ] && WORKERS=128
TOTAL=$((WORKERS * LAUNCHES))
log_info "Online CPUs: $CPUS workers: $WORKERS launches per worker: $LAUNCHES total: $TOTAL CRNG reader: $RNG_LOAD"

scan_dmesg_errors "$OUT_DIR/kernel-before" "$ASLR_LOG_REGEX" "" "$ASLR_FAULT_REGEX" >/dev/null 2>&1 || true
mkdir -p "$OUT_DIR/samples" || test_result_finish FAIL "Cannot create $OUT_DIR/samples"
worker_barrier_create "$OUT_DIR/start.fifo" ||
    test_result_finish FAIL "Cannot create the worker start barrier $OUT_DIR/start.fifo"

w=0
for cpu in $CPUS; do
    k=0
    while [ "$k" -lt "$WORKERS_PER_CPU" ] && [ "$w" -lt "$WORKERS" ]; do
        if [ "$PIN" -eq 1 ] && ! cpu_is_schedulable "$cpu"; then
            test_result_finish FAIL "taskset cannot run a task on online CPU $cpu"
        fi
        printf '%s\n' "$cpu" >"$OUT_DIR/samples/w$w.cpu"
        (
            worker_barrier_wait
            t0=$(awk '{ print $1 }' /proc/uptime)
            if [ "$PIN" -eq 1 ]; then
                aslr_sample_layouts "$ASLR_PROGRAM" "$OUT_DIR/samples/w$w" "$LAUNCHES" taskset -c "$cpu"
            else
                aslr_sample_layouts "$ASLR_PROGRAM" "$OUT_DIR/samples/w$w" "$LAUNCHES"
            fi
            rc=$?
            t1=$(awk '{ print $1 }' /proc/uptime)
            printf '%s %s %s\n' "$t0" "$t1" "$rc" >"$OUT_DIR/samples/w$w.time"
        ) &
        WORKER_PIDS="$WORKER_PIDS $!"
        w=$((w + 1))
        k=$((k + 1))
    done
done
if [ "$RNG_LOAD" -eq 1 ]; then
    cat /dev/urandom >/dev/null 2>&1 &
    RNG_PID=$!
fi
worker_barrier_release "$WORKERS"
failed=0
for pid in $WORKER_PIDS; do
    wait "$pid" || failed=$((failed + 1))
done
WORKER_PIDS=""
if [ -n "$RNG_PID" ]; then
    kill "$RNG_PID" 2>/dev/null || true
    wait "$RNG_PID" 2>/dev/null || true
    RNG_PID=""
fi
worker_barrier_close
[ "$failed" -eq 0 ] || test_result_record FAIL "$failed of $WORKERS worker processes exited with an error"

# Per-worker correctness.
TABLE="$OUT_DIR/layouts.tsv"
: >"$TABLE"
bad=""
bad_count=0
w=0
while [ "$w" -lt "$WORKERS" ]; do
    cpu=$(cat "$OUT_DIR/samples/w$w.cpu")
    why=""
    rc=$(awk '{ print $3 }' "$OUT_DIR/samples/w$w.time" 2>/dev/null)
    if [ "${rc:-1}" != 0 ]; then
        why="sampling failed, see $OUT_DIR/samples/w$w-*.err"
    elif ! aslr_layout_table "$OUT_DIR/samples/w$w" "$LAUNCHES" >"$OUT_DIR/samples/w$w.tsv"; then
        why="layouts cannot be parsed"
    else
        rows=$(grep -c . "$OUT_DIR/samples/w$w.tsv" || true)
        pids=$(awk '{ print $2 }' "$OUT_DIR/samples/w$w.tsv" | sort -u | grep -c . || true)
        missing=$(awk '$4 == "-" { n++ } END { print n + 0 }' "$OUT_DIR/samples/w$w.tsv")
        offcpu=$(awk -v c="$cpu" '$3 != c { n++ } END { print n + 0 }' "$OUT_DIR/samples/w$w.tsv")
        if [ "$rows" -ne "$LAUNCHES" ] || [ "$pids" -ne "$LAUNCHES" ]; then
            why="$rows samples from $pids processes, expected $LAUNCHES"
        elif [ "$missing" -ne 0 ]; then
            why="$missing samples lack the stack address"
        elif [ "$PIN" -eq 1 ] && [ "$offcpu" -ne 0 ]; then
            why="$offcpu samples ran outside CPU $cpu"
        fi
        cat "$OUT_DIR/samples/w$w.tsv" >>"$TABLE"
    fi
    if [ -n "$why" ]; then
        bad_count=$((bad_count + 1))
        [ "$bad_count" -le 3 ] && bad="$bad worker $w (CPU $cpu): $why;"
    fi
    w=$((w + 1))
done
pinned_text=""
[ "$PIN" -eq 1 ] && pinned_text=" on their pinned CPUs"
if [ "$bad_count" -eq 0 ]; then
    test_result_record PASS "All $WORKERS workers executed $LAUNCHES fresh processes each, from distinct processes$pinned_text"
else
    test_result_record FAIL "$bad_count of $WORKERS workers produced incomplete samples:$bad"
fi

# Every worker must run alongside all the others for most of its work, not
# only for the moment between the last start and the first finish: the
# common window must cover at least half of the shortest worker runtime.
window=$(worker_time_window "$OUT_DIR"/samples/w*.time) || window=""
if [ -n "$window" ] && [ "${window%% *}" -eq "$WORKERS" ]; then
    # shellcheck disable=SC2086 # Fixed-format numeric fields.
    set -- $window
    last_start=$2 first_end=$3 common=$4 min_run=$5 max_run=$6 spread=$7
    log_info "Worker timing (uptime s): last start $last_start, first end $first_end, common window ${common}s, runtime ${min_run}s to ${max_run}s, start spread ${spread}s"
    if awk -v c="$common" -v m="$min_run" 'BEGIN { exit !(c > 0 && c * 2 >= m) }'; then
        test_result_record PASS "All $WORKERS workers executed together for ${common}s, at least half of the shortest worker runtime of ${min_run}s (last start ${last_start}s, first end ${first_end}s uptime)"
    else
        test_result_record FAIL "Workers ran together for only ${common}s, less than half of the shortest worker runtime of ${min_run}s (last start ${last_start}s, first end ${first_end}s, start spread ${spread}s), the executions were mostly not concurrent, raise --launches"
    fi
else
    test_result_record FAIL "Not every worker recorded its start and end time in $OUT_DIR/samples/w*.time"
fi

if [ "$PIN" -eq 1 ]; then
    seen=$(awk '{ print $3 }' "$TABLE" | sort -un | tr '\n' ' ')
    unseen=""
    for cpu in $CPUS; do
        case " $seen " in
            *" $cpu "*) ;;
            *) unseen="$unseen $cpu" ;;
        esac
    done
    if [ -z "$unseen" ]; then
        test_result_record PASS "Fresh processes were executed on every online CPU: $seen"
    else
        test_result_record FAIL "No sample ran on online CPU(s):$unseen"
    fi
fi

# Across all samples, no region repeats beyond what its randomization width allows.
n_all=$(grep -c . "$TABLE" || true)
if [ "$n_all" -lt 2 ]; then
    test_result_finish FAIL "Only $n_all samples were collected"
fi
REGIONS=$(aslr_table_regions "$TABLE")
tuple_bits=0
tuple_cols=""
for region in $REGIONS; do
    if ! stats=$(aslr_region_stats "$TABLE" "$region"); then
        test_result_record FAIL "$region is missing from some samples, see $TABLE"
        continue
    fi
    # shellcheck disable=SC2086 # Fixed-format numeric fields.
    set -- $stats
    n=$1 distinct=$2 varying=$3 pairs=$6 expected=$9
    shift 9
    allowed=$2
    if [ "$expected" = - ]; then
        expected=$FALLBACK_MIN_BITS
        allowed=$(values_uniform_bounds "$n" "$expected" | awk '{ print $2 }')
        need=$FALLBACK_MIN_BITS
    else
        need=$expected
    fi
    case "$region" in
        vdso) ;;
        *)
            tuple_bits=$((tuple_bits + expected))
            tuple_cols="$tuple_cols $(aslr_region_column "$region")"
            ;;
    esac
    if [ "$pairs" -le "$allowed" ] && [ "$varying" -ge "$need" ]; then
        test_result_record PASS "$region: $distinct distinct of $n concurrent samples, $pairs repeated pairs (at most $allowed for $expected random bits), $varying varying bits"
    else
        test_result_record FAIL "$region under concurrency: $pairs repeated pairs (at most $allowed for $expected random bits) and $varying varying bits (at least $need) in $n samples"
    fi
done

# Full layouts combine independently randomized regions (vDSO follows the
# mmap base), so a repeated full layout means a repeated random draw.
if [ -n "$tuple_cols" ]; then
    full_pairs=$(awk -v cols="$tuple_cols" 'BEGIN { m = split(cols, c, " ") } { k = ""; for (i = 1; i <= m; i++) k = k " " $(c[i]); print k }' "$TABLE" | lines_equal_pairs)
    full_allowed=$(values_uniform_bounds "$n_all" "$tuple_bits" | awk '{ print $2 }')
    if [ "$full_pairs" -le "$full_allowed" ]; then
        test_result_record PASS "No full layout repeated beyond expectation: $full_pairs repeated pairs in $n_all samples (at most $full_allowed for $tuple_bits combined bits)"
    else
        test_result_record FAIL "$full_pairs pairs of concurrent executions got the same full layout, at most $full_allowed expected for $tuple_bits combined random bits, see $TABLE"
    fi
fi

kernel_log_new_errors "$OUT_DIR/kernel-before" "$OUT_DIR/kernel-after" "$ASLR_LOG_REGEX" "$OUT_DIR/kernel-new-errors.log" "$ASLR_FAULT_REGEX"
case $? in
    0)
        log_file_with_label "kernel" "$OUT_DIR/kernel-new-errors.log" 20
        test_result_record FAIL "New kernel errors were logged during the concurrent executions, see $OUT_DIR/kernel-new-errors.log"
        ;;
    1)
        test_result_record PASS "No new exec or vDSO errors and no kernel faults in the ELF loader or address randomization code were logged"
        ;;
    *)
        test_result_record SKIP "The kernel log is unavailable, new kernel errors cannot be checked"
        ;;
esac

test_result_finish
