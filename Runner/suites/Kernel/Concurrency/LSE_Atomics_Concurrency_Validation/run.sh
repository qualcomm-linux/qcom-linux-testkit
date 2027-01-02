#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate atomics under contention on every CPU: workers pinned one per
# online CPU increment one shared counter together with LSE LDADDAL, LSE
# CASAL, LL/SC LDAXR/STLXR and the kernel's FUTEX_WAKE_OP add, then all of
# them mixed under a background exec and context-switch load, which the mixed
# workers keep incrementing through. Every round must end with the exact
# total, and every read-returning increment must have read a distinct previous
# value. CPUs without LSE atomics (no atomics hwcap) SKIP.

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

TESTNAME="LSE_Atomics_Concurrency_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

WORKERS_PER_CPU=1
ITERATIONS=1000000
FUTEX_ITERATIONS=50000
LOAD_SECONDS=20
TIMEOUT=300

usage() {
    cat <<EOF
Usage: $0 [options]

  --workers-per-cpu N   Workers pinned to each online CPU (default $WORKERS_PER_CPU)
  --iterations N        Increments per worker batch in the LDADDAL, CASAL and LL/SC
                        rounds (default $ITERATIONS)
  --futex-iterations N  FUTEX_WAKE_OP increments per worker batch (default $FUTEX_ITERATIONS)
  --load-seconds S      Background exec and context-switch load during the
                        mixed round, whose workers keep incrementing for as
                        long, 0 runs it without load (default $LOAD_SECONDS)
  --timeout S           Limit for each round, at least --load-seconds + 10
                        (default $TIMEOUT)
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --workers-per-cpu|--iterations|--futex-iterations|--load-seconds|--timeout)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --workers-per-cpu) WORKERS_PER_CPU=$2 ;;
                    --iterations) ITERATIONS=$2 ;;
                    --futex-iterations) FUTEX_ITERATIONS=$2 ;;
                    --load-seconds) LOAD_SECONDS=$2 ;;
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

for spec in "workers-per-cpu:$WORKERS_PER_CPU:1" "iterations:$ITERATIONS:1" "futex-iterations:$FUTEX_ITERATIONS:1" \
            "load-seconds:$LOAD_SECONDS:0" "timeout:$TIMEOUT:10"; do
    name=${spec%%:*}
    val=${spec#*:}
    min=${val#*:}
    val=${val%:*}
    case "$val" in
        ''|*[!0-9]*) test_result_finish FAIL "--$name must be a number, got '$val'" ;;
    esac
    [ "$val" -ge "$min" ] || test_result_finish FAIL "--$name must be at least $min, got $val"
done
[ "$TIMEOUT" -ge $((LOAD_SECONDS + 10)) ] ||
    test_result_finish FAIL "--timeout $TIMEOUT must be at least --load-seconds + 10 ($((LOAD_SECONDS + 10))), the mixed round runs for --load-seconds"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort uniq tr cat uname wc; then
    test_result_finish SKIP "Image-provided utilities for atomics concurrency validation are unavailable (awk grep sed sort uniq tr cat uname wc)"
fi
[ "$(uname -m)" = "aarch64" ] ||
    test_result_finish SKIP "Atomics concurrency validation applies to arm64 kernels, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
hardening_native_ready "$OUT_DIR" || test_result_finish SKIP "$HARDENING_REASON"
log_info "Client probe: $HARDENING_PROBE"

cleanup() {
    hardening_workers_stop
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Atomics concurrency validation interrupted"' HUP INT TERM

if [ "$(hardening_kv "$HARDENING_PROBE" atomics)" != 1 ]; then
    hardening_feature_absence lse || true
    test_result_finish SKIP "No Armv8.1 LSE atomics for user space (no atomics hwcap): $HARDENING_REASON. LSE atomics concurrency cannot be validated"
fi
CPUS=$(hardening_online_cpus)
NCPU=$(printf '%s\n' "$CPUS" | tr ',' '\n' | grep -c .)
ROUNDS="ldadd cas llsc futex mixed"
MIX_OPS="ldadd cas llsc futex"
log_info "$((NCPU * WORKERS_PER_CPU)) workers on CPUs $CPUS, rounds: $ROUNDS"
LOG_MARK=$(kernel_log_mark || printf '0\n')

for round in $ROUNDS; do
    rdir="$OUT_DIR/$round"
    ops=$round
    busy=0
    [ "$round" = mixed ] && ops=$MIX_OPS
    if [ "$round" = mixed ] && [ "$LOAD_SECONDS" -gt 0 ]; then
        mkdir -p "$rdir" || test_result_finish FAIL "Cannot create $rdir"
        hardening_load_start "$LOAD_SECONDS" "$NCPU" "$rdir/load.log"
        busy=$LOAD_SECONDS
        log_info "Round mixed ($ops) runs under $NCPU exec loops and, when installed, stress-ng --switch $NCPU for ${LOAD_SECONDS}s, its workers increment for ${busy}s"
    fi
    round_ok=0
    hardening_atomic_round "$rdir" "$CPUS" "$WORKERS_PER_CPU" "$ops" "$ITERATIONS" "$FUTEX_ITERATIONS" "$TIMEOUT" "$busy" && round_ok=1
    reason=$HARDENING_REASON
    if [ "$round" = mixed ] && [ "$LOAD_SECONDS" -gt 0 ]; then
        wait_pids_bounded $((LOAD_SECONDS + 60)) "$rdir/load-status.txt" "$HARDENING_LOAD_PID"
        load_rc=$(awk '{ print $2 }' "$rdir/load-status.txt")
        if [ "$load_rc" != 0 ]; then
            test_result_record FAIL "Round mixed: the background load failed (status $load_rc), see $rdir/load.log: $(tail -n 1 "$rdir/load.log")"
        else
            log_info "The background load ran $(awk '$1 == "exec-loop" { s += $2 } END { print s + 0 }' "$rdir/load.log") execs"
        fi
    fi
    if [ "$round_ok" -eq 1 ]; then
        test_result_record PASS "Round $round on CPUs $CPUS: $HARDENING_ROUND_SUMMARY"
    else
        test_result_record FAIL "Round $round on CPUs $CPUS: $reason, see $rdir"
    fi
done

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if hardening_scan_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log"; then
        test_result_record FAIL "Kernel logged faults in futex code, user fault signal generation or frame setup, or CPU feature or hotplug code during the rounds, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    else
        test_result_record PASS "Kernel log is free of faults in futex code, user fault signal generation and frame setup, and CPU feature and hotplug code during the rounds"
    fi
else
    log_warn "Kernel log is unavailable, messages during the rounds were not checked"
fi

test_result_finish
