#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate pointer authentication for many tasks at once: separately executed
# workers homed on every online CPU, under a background exec and context-
# switch load, sign and authenticate pointers while migrating through every
# CPU, check that fork inherits and PR_PAC_RESET_KEYS replaces their keys, and
# expect a forged pointer and a corrupted signed return address to trap in
# child processes. The workers keep migrating for as long as the load runs.
# Every executed worker must have its own keys.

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

TESTNAME="PAuth_Concurrency_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

WORKERS_PER_CPU=1
PASSES=3
LOAD_SECONDS=30
TIMEOUT=300

usage() {
    cat <<EOF
Usage: $0 [options]

  --workers-per-cpu N  Workers homed on each online CPU (default $WORKERS_PER_CPU)
  --passes N           Minimum migrations of every worker through all online CPUs (default $PASSES)
  --load-seconds S     Background exec and context-switch load, during which the
                       workers keep migrating, 0 disables it (default $LOAD_SECONDS)
  --timeout S          Limit for the workers, at least --load-seconds + 10
                       (default $TIMEOUT)
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --workers-per-cpu|--passes|--load-seconds|--timeout)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --workers-per-cpu) WORKERS_PER_CPU=$2 ;;
                    --passes) PASSES=$2 ;;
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

for spec in "workers-per-cpu:$WORKERS_PER_CPU:1" "passes:$PASSES:1" "load-seconds:$LOAD_SECONDS:0" "timeout:$TIMEOUT:10"; do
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
    test_result_finish FAIL "--timeout $TIMEOUT must be at least --load-seconds + 10 ($((LOAD_SECONDS + 10))), the workers run for --load-seconds"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed sort uniq tr cat uname wc; then
    test_result_finish SKIP "Image-provided utilities for pointer authentication concurrency validation are unavailable (awk grep sed sort uniq tr cat uname wc)"
fi
[ "$(uname -m)" = "aarch64" ] ||
    test_result_finish SKIP "Pointer authentication validation applies to arm64 kernels, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
hardening_native_ready "$OUT_DIR" || test_result_finish SKIP "$HARDENING_REASON"
log_info "Client probe: $HARDENING_PROBE"
if [ "$(hardening_kv "$HARDENING_PROBE" paca)" != 1 ]; then
    hardening_feature_absence pauth || true
    test_result_finish SKIP "No Armv8.3 address authentication for user space (no paca hwcap): $HARDENING_REASON. The pointer authentication workers cannot run"
fi
level=$(hardening_kv "$HARDENING_PROBE" pauth_level)
field=$(hardening_kv "$HARDENING_PROBE" pauth_field)
case "$level" in
    [4-9]) log_info "Address authentication level $level (${field:-ID_AA64ISAR1_EL1}): FPAC, a failed AUT instruction traps itself" ;;
    *) log_info "Address authentication level $level (${field:-ID_AA64ISAR1_EL1}): a failed AUT instruction corrupts the pointer, which then faults" ;;
esac
for exe in python3 cat; do
    path=$(command -v "$exe" 2>/dev/null) || continue
    log_info "Image binary marking: $(hardening_native elfnote "$path" 2>&1)"
done

cleanup() {
    hardening_workers_stop
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Pointer authentication concurrency validation interrupted"' HUP INT TERM

CPUS=$(hardening_online_cpus)
NCPU=$(printf '%s\n' "$CPUS" | tr ',' '\n' | grep -c .)
LOG_MARK=$(kernel_log_mark || printf '0\n')
RDIR="$OUT_DIR/round"
mkdir -p "$RDIR" || test_result_finish FAIL "Cannot create $RDIR"
if [ "$LOAD_SECONDS" -gt 0 ]; then
    hardening_load_start "$LOAD_SECONDS" "$NCPU" "$OUT_DIR/load.log"
    log_info "Background load: $NCPU exec loops and, when installed, stress-ng --switch $NCPU for ${LOAD_SECONDS}s"
fi
log_info "$((NCPU * WORKERS_PER_CPU)) workers on CPUs $CPUS, at least $PASSES migration passes each, repeated for ${LOAD_SECONDS}s"
if hardening_worker_round "$RDIR" "$CPUS" "$WORKERS_PER_CPU" "$TIMEOUT" pac-worker --cpus "$CPUS" --passes "$PASSES" \
        --seconds "$LOAD_SECONDS"; then
    # shellcheck disable=SC2086 # The log list is split on purpose.
    traps=$(sed -n 's/^result ok .*forged_pointer=\([^ ]*\) corrupted_return=\([^ ]*\).*/forged pointer \1, corrupted return \2/p' $HARDENING_WORKER_LOGS | sort -u | tr '\n' ';' | sed 's/;$//')
    test_result_record PASS "$HARDENING_ROUND_SUMMARY: each signed, authenticated and stripped 8 pointers with identical signatures on every CPU, kept its keys across fork, got new keys from PR_PAC_RESET_KEYS and trapped ($traps)"
    # shellcheck disable=SC2086 # The log list is split on purpose.
    sed -n 's/^keys cpu=[0-9]* //p' $HARDENING_WORKER_LOGS >"$OUT_DIR/keys.txt"
    nkeys=$(wc -l <"$OUT_DIR/keys.txt" | tr -d ' ')
    dups=$(sort "$OUT_DIR/keys.txt" | uniq -d | wc -l | tr -d ' ')
    if [ "$dups" -ne 0 ]; then
        test_result_record FAIL "$dups signature sets repeat across the $nkeys executed workers, exec did not give each process its own pointer authentication keys, see $OUT_DIR/keys.txt"
    else
        test_result_record PASS "The $nkeys executed workers produced $nkeys different signature sets, every process got its own pointer authentication keys"
    fi
else
    test_result_record FAIL "Pointer authentication workers on CPUs $CPUS: $HARDENING_REASON, see $RDIR"
fi
if [ "$LOAD_SECONDS" -gt 0 ]; then
    wait_pids_bounded $((LOAD_SECONDS + 60)) "$OUT_DIR/load-status.txt" "$HARDENING_LOAD_PID"
    load_rc=$(awk '{ print $2 }' "$OUT_DIR/load-status.txt")
    if [ "$load_rc" != 0 ]; then
        test_result_record FAIL "The background load failed (status $load_rc), see $OUT_DIR/load.log: $(tail -n 1 "$OUT_DIR/load.log")"
    else
        test_result_record PASS "The background load ran $(awk '$1 == "exec-loop" { s += $2 } END { print s + 0 }' "$OUT_DIR/load.log") process executions alongside the workers without a failure"
    fi
fi

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if hardening_scan_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log"; then
        test_result_record FAIL "Kernel logged faults in pointer authentication, signal or user fault handling during the run, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    else
        test_result_record PASS "Kernel log is free of faults in pointer authentication, signal and user fault handling during the run"
    fi
else
    log_warn "Kernel log is unavailable, messages during the run were not checked"
fi

test_result_finish
