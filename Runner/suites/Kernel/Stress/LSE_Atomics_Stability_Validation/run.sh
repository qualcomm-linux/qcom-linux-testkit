#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate atomics stability: repeat a mixed round, in which workers pinned to
# every online CPU increment one shared counter with LSE LDADDAL and CASAL,
# LL/SC LDAXR/STLXR and the kernel's FUTEX_WAKE_OP add, for ITERATIONS or
# DURATION. Every iteration needs the exact total. Every HOTPLUG_EVERY
# iterations a secondary CPU is taken offline for one round and brought back
# for another. File handles, unreclaimable slab, tasks and the kernel log are
# checked across the run, and the first failing iteration is reported.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_kernel_hardening.sh"

TESTNAME="LSE_Atomics_Stability_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ITERATIONS=0
DURATION=180
ROUND_ITERATIONS=300000
FUTEX_ITERATIONS=20000
HOTPLUG_EVERY=0
HEALTH_EVERY=5
MAX_FILE_GROWTH=256
MAX_SLAB_GROWTH_KB=16384
MAX_TASK_GROWTH=32
TIMEOUT=300

usage() {
    cat <<EOF
Usage: $0 [options]

  --iterations N          Iterations to run, 0 for no limit (default $ITERATIONS)
  --duration S            Seconds to run, 0 for no limit (default $DURATION).
                          The run stops at whichever limit comes first, at
                          least one must be set.
  --round-iterations N    LDADDAL, CASAL and LL/SC increments per worker batch
                          (default $ROUND_ITERATIONS)
  --futex-iterations N    FUTEX_WAKE_OP increments per worker batch (default $FUTEX_ITERATIONS)
  --hotplug-every N       Every N iterations take the highest secondary CPU
                          offline for one round and online for another, 0
                          disables CPU hotplug (default $HOTPLUG_EVERY)
  --health-every N        Check resources and the kernel log every N iterations (default $HEALTH_EVERY)
  --max-file-growth N     Allowed growth of allocated file handles (default $MAX_FILE_GROWTH)
  --max-slab-growth-kb N  Allowed growth of unreclaimable slab (default $MAX_SLAB_GROWTH_KB)
  --max-task-growth N     Allowed growth of the task count (default $MAX_TASK_GROWTH)
  --timeout S             Limit for each round (default $TIMEOUT)
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --iterations|--duration|--round-iterations|--futex-iterations|--hotplug-every|--health-every|\
            --max-file-growth|--max-slab-growth-kb|--max-task-growth|--timeout)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --iterations) ITERATIONS=$2 ;;
                    --duration) DURATION=$2 ;;
                    --round-iterations) ROUND_ITERATIONS=$2 ;;
                    --futex-iterations) FUTEX_ITERATIONS=$2 ;;
                    --hotplug-every) HOTPLUG_EVERY=$2 ;;
                    --health-every) HEALTH_EVERY=$2 ;;
                    --max-file-growth) MAX_FILE_GROWTH=$2 ;;
                    --max-slab-growth-kb) MAX_SLAB_GROWTH_KB=$2 ;;
                    --max-task-growth) MAX_TASK_GROWTH=$2 ;;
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

parse_args "$@"

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

for spec in "iterations:$ITERATIONS:0" "duration:$DURATION:0" "round-iterations:$ROUND_ITERATIONS:1" \
            "futex-iterations:$FUTEX_ITERATIONS:1" "hotplug-every:$HOTPLUG_EVERY:0" "health-every:$HEALTH_EVERY:1" \
            "max-file-growth:$MAX_FILE_GROWTH:0" "max-slab-growth-kb:$MAX_SLAB_GROWTH_KB:0" \
            "max-task-growth:$MAX_TASK_GROWTH:0" "timeout:$TIMEOUT:10"; do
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
    test_result_finish FAIL "--iterations and --duration are both 0, set at least one limit"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort uniq tr cat uname wc; then
    test_result_finish SKIP "Image-provided utilities for atomics stability validation are unavailable (awk grep sed sort uniq tr cat uname wc)"
fi
[ "$(uname -m)" = "aarch64" ] ||
    test_result_finish SKIP "Atomics stability validation applies to arm64 kernels, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
hardening_native_ready "$OUT_DIR" || test_result_finish SKIP "$HARDENING_REASON"
log_info "Client probe: $HARDENING_PROBE"

cpu_hotplug_reset_registry
cleanup() {
    hardening_workers_stop
    cpu_hotplug_cleanup_registered
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Atomics stability validation interrupted"' HUP INT TERM

if [ "$(hardening_kv "$HARDENING_PROBE" atomics)" != 1 ]; then
    hardening_feature_absence lse || true
    test_result_finish SKIP "No Armv8.1 LSE atomics for user space (no atomics hwcap): $HARDENING_REASON. LSE atomics stability cannot be validated"
fi
CPUS=$(hardening_online_cpus)
OPS="ldadd cas llsc futex"
HOTPLUG_CPU=""
if [ "$HOTPLUG_EVERY" -gt 0 ]; then
    if HOTPLUG_CPU=$(hardening_hotplug_candidate); then
        log_info "CPU$HOTPLUG_CPU goes offline and online every $HOTPLUG_EVERY iterations"
    else
        test_result_record SKIP "No secondary CPU has a writable online control, the CPU hotplug rounds do not run"
        HOTPLUG_CPU=""
    fi
fi
log_info "Mixed rounds ($OPS) on CPUs $CPUS, limits: iterations=$ITERATIONS duration=${DURATION}s"

BASE=$(system_resource_snapshot)
log_info "Resources at start: $BASE"
printf 'iteration\tresult\tseconds\tfile_handles\tsunreclaim_kb\ttasks\tnote\n' >"$OUT_DIR/iterations.tsv"
LOG_MARK=$(kernel_log_mark || printf '0\n')
START=$(get_monotonic_seconds)
FIRST_FAIL=""
HOTPLUG_CYCLES=0
i=0
while :; do
    if [ "$ITERATIONS" -gt 0 ] && [ "$i" -ge "$ITERATIONS" ]; then
        break
    fi
    if [ "$DURATION" -gt 0 ] && [ $(($(get_monotonic_seconds) - START)) -ge "$DURATION" ]; then
        break
    fi
    i=$((i + 1))
    t0=$(get_monotonic_seconds)
    idir="$OUT_DIR/iteration-$i"
    reason=""
    note="all CPUs"
    if [ -n "$HOTPLUG_CPU" ] && [ $((i % HOTPLUG_EVERY)) -eq 0 ]; then
        note="CPU$HOTPLUG_CPU offline, then online"
        if ! hardening_cpu_set_online "$HOTPLUG_CPU" 0 "$OUT_DIR"; then
            reason=$HARDENING_REASON
        else
            rest=$(hardening_online_cpus)
            hardening_atomic_round "$idir/offline" "$rest" 1 "$OPS" "$ROUND_ITERATIONS" "$FUTEX_ITERATIONS" "$TIMEOUT" ||
                reason="with CPU$HOTPLUG_CPU offline: $HARDENING_REASON"
            if ! hardening_cpu_set_online "$HOTPLUG_CPU" 1 "$OUT_DIR"; then
                reason="${reason:+$reason, }$HARDENING_REASON"
            fi
        fi
        HOTPLUG_CYCLES=$((HOTPLUG_CYCLES + 1))
        if [ -z "$reason" ]; then
            hardening_atomic_round "$idir/online" "$CPUS" 1 "$OPS" "$ROUND_ITERATIONS" "$FUTEX_ITERATIONS" "$TIMEOUT" ||
                reason="after CPU$HOTPLUG_CPU came back online: $HARDENING_REASON"
        fi
    else
        hardening_atomic_round "$idir" "$CPUS" 1 "$OPS" "$ROUND_ITERATIONS" "$FUTEX_ITERATIONS" "$TIMEOUT" ||
            reason=$HARDENING_REASON
    fi
    snap=""
    if [ -z "$reason" ] && [ $((i % HEALTH_EVERY)) -eq 0 ]; then
        snap=$(system_resource_snapshot)
        fb=$(system_resource_field "$BASE" file_handles)
        fn=$(system_resource_field "$snap" file_handles)
        if [ "$fb" -ge 0 ] && [ $((fn - fb)) -gt "$MAX_FILE_GROWTH" ]; then
            reason="allocated file handles grew from $fb to $fn"
        elif kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-so-far.log" &&
             hardening_scan_kernel_faults "$OUT_DIR/kernel-so-far.log" "$OUT_DIR/kernel-faults.log"; then
            reason="the kernel logged a fault: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
        fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$i" "${reason:+FAIL}${reason:-ok}" "$(($(get_monotonic_seconds) - t0))" \
        "$(system_resource_field "$snap" file_handles)" "$(system_resource_field "$snap" sunreclaim_kb)" \
        "$(system_resource_field "$snap" tasks)" "$note" >>"$OUT_DIR/iterations.tsv"
    if [ -n "$reason" ]; then
        FIRST_FAIL=$i
        test_result_record FAIL "First failing iteration $i ($note): $reason, see $idir"
        break
    fi
    if [ $((i % HEALTH_EVERY)) -eq 0 ]; then
        log_info "Iteration $i ok ($note), $snap"
    fi
    # Keep only the evidence of failing iterations.
    rm -rf "$idir"
done
ELAPSED=$(($(get_monotonic_seconds) - START))

END_SNAP=$(system_resource_snapshot)
log_info "Resources at end: $END_SNAP"
if [ -z "$FIRST_FAIL" ]; then
    if [ "$i" -eq 0 ]; then
        test_result_record FAIL "No iteration ran within the limits"
    else
        test_result_record PASS "$i mixed atomic rounds ($OPS) in ${ELAPSED}s on CPUs $CPUS, $HOTPLUG_CYCLES with CPU hotplug${HOTPLUG_CPU:+ of CPU$HOTPLUG_CPU}: every shared counter reached its exact total"
    fi
    fb=$(system_resource_field "$BASE" file_handles)
    fe=$(system_resource_field "$END_SNAP" file_handles)
    ub=$(system_resource_field "$BASE" sunreclaim_kb)
    ue=$(system_resource_field "$END_SNAP" sunreclaim_kb)
    tb=$(system_resource_field "$BASE" tasks)
    te=$(system_resource_field "$END_SNAP" tasks)
    health=""
    if [ "$fb" -ge 0 ] && [ $((fe - fb)) -gt "$MAX_FILE_GROWTH" ]; then
        health="$health allocated file handles $fb -> $fe (limit +$MAX_FILE_GROWTH);"
    fi
    if [ "$ub" -ge 0 ] && [ $((ue - ub)) -gt "$MAX_SLAB_GROWTH_KB" ]; then
        health="$health unreclaimable slab $ub -> $ue kB (limit +$MAX_SLAB_GROWTH_KB);"
    fi
    if [ "$tb" -ge 0 ] && [ $((te - tb)) -gt "$MAX_TASK_GROWTH" ]; then
        health="$health tasks $tb -> $te (limit +$MAX_TASK_GROWTH);"
    fi
    if [ -n "$health" ]; then
        test_result_record FAIL "Resources grew across the run:$health see $OUT_DIR/iterations.tsv"
    else
        test_result_record PASS "Resources stable across the run: file handles $fb -> $fe, unreclaimable slab $ub -> $ue kB, tasks $tb -> $te"
    fi
fi
if [ "$(hardening_online_cpus)" != "$CPUS" ]; then
    test_result_record FAIL "The online CPUs changed from $CPUS to $(hardening_online_cpus) during the run"
fi
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if hardening_scan_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log"; then
        test_result_record FAIL "Kernel logged faults in futex code, user fault signal generation or frame setup, or CPU feature or hotplug code during the run, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    else
        test_result_record PASS "Kernel log is free of faults in futex code, user fault signal generation and frame setup, and CPU feature and hotplug code during the run"
    fi
else
    log_warn "Kernel log is unavailable, messages during the run were not checked"
fi

test_result_finish
