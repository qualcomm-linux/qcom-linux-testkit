#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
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
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_ipi.sh"

TESTNAME="IPI_Delivery_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ITERATIONS=5
DURATION=0
ROUNDS=200
CALLS=200
MIN_GROWTH=10
TIMEOUT=300
SEL_CPUS=""
INCLUDE_ISOLATED=0

usage() {
    cat <<EOF2
Usage: $0 [--iterations N] [--duration S] [--cpus LIST] [--rounds N] [--calls M] [--min-growth G] [--timeout S] [--include-isolated]

  --iterations N      Iterations, 1 to 10000 (default $ITERATIONS)
  --duration S        Keep iterating until S seconds passed, 0 to 86400 (default $DURATION);
                      the run lasts for the longer of the two
  --cpus LIST         CPUs to test (default: online CPUs without isolated and nohz_full)
  --rounds N          Round trips per ordered pair and iteration, 100 to 100000 (default $ROUNDS)
  --calls M           membarrier calls per issuer and iteration, 100 to 100000 (default $CALLS)
  --min-growth G      Least IPI growth on a targeted CPU per iteration, 1 to 100000 (default $MIN_GROWTH)
  --timeout S         Bound for each client run, 30 to 86400 s (default $TIMEOUT)
  --include-isolated  Also test isolated and nohz_full CPUs
EOF2
}

# parse_args <args...>: read the options. Returns 1 on bad input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --include-isolated) INCLUDE_ISOLATED=1; shift ;;
            --iterations|--duration|--cpus|--rounds|--calls|--min-growth|--timeout)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --iterations) ITERATIONS="$2" ;;
                    --duration) DURATION="$2" ;;
                    --cpus) SEL_CPUS="$2" ;;
                    --rounds) ROUNDS="$2" ;;
                    --calls) CALLS="$2" ;;
                    --min-growth) MIN_GROWTH="$2" ;;
                    *) TIMEOUT="$2" ;;
                esac
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
    is_decimal_in_range "$ITERATIONS" 1 10000 && is_decimal_in_range "$ROUNDS" 100 100000 &&
        is_decimal_in_range "$CALLS" 100 100000 && is_decimal_in_range "$MIN_GROWTH" 1 100000 &&
        is_decimal_in_range "$TIMEOUT" 30 86400 &&
        { [ "$DURATION" = 0 ] || is_decimal_in_range "$DURATION" 1 86400; }
}

# cleanup: the clients restore their own affinity; nothing else is changed.
cleanup() {
    return 0
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $* (--iterations 1..10000, --duration 0..86400, --rounds/--calls 100..100000, --min-growth 1..100000, --timeout 30..86400)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"

command -v python3 >/dev/null 2>&1 ||
    test_result_finish SKIP "python3 is not available; the pinned ping-pong and membarrier clients need it (image: python3)"
CLIENT="$TOOLS/ipi_client.py"
[ -r "$CLIENT" ] || test_result_finish FAIL "client $CLIENT is missing from the checkout"

ipi_select_cpus "$SEL_CPUS" "$INCLUDE_ISOLATED"
python3 "$CLIENT" inventory --cpus "${IPI_CPUS:-0}" >"$OUT_DIR/inventory.txt" 2>"$OUT_DIR/inventory.err" ||
    test_result_finish FAIL "IPI inventory failed: $(read_last_line "$OUT_DIR/inventory.err")"
log_file_with_label INV "$OUT_DIR/inventory.txt"
grep -q '^INV-ROW ' "$OUT_DIR/inventory.txt" ||
    test_result_finish SKIP "/proc/interrupts has no IPI<n> rows; the kernel does not expose arm64 genirq IPIs"
[ "$IPI_NCPU" -ge 2 ] ||
    test_result_finish SKIP "only $IPI_NCPU eligible CPU (${IPI_CPUS:-none}); a cross-CPU IPI check needs two"
if grep -q '^INV-MISSING ' "$OUT_DIR/inventory.txt"; then
    test_result_finish FAIL "online CPUs without IPI counters in /proc/interrupts: $(grep '^INV-MISSING ' "$OUT_DIR/inventory.txt" | tr '\n' ';')"
fi
idle_drv="$(read_first_line "$IPI_SYS_CPU/cpuidle/current_driver")"
[ "$idle_drv" != haltpoll ] ||
    test_result_finish SKIP "cpuidle driver is haltpoll: a polling idle CPU is woken without an IPI, so wakeup IPI delivery cannot be judged"
pairs=$((IPI_NCPU * (IPI_NCPU - 1)))
log_info "Selection: cpus=$IPI_CPUS pairs=$pairs iterations=$ITERATIONS duration=${DURATION}s rounds=$ROUNDS calls=$CALLS min_growth=$MIN_GROWTH"
MARK=$(kernel_log_mark 2>/dev/null || printf '0\n')
RES0=$(system_resource_snapshot)
log_info "Resources before: $RES0"

start=$(date +%s)
iter=0
mb_unsup=0
while :; do
    now=$(date +%s)
    if [ "$iter" -ge "$ITERATIONS" ] && [ $((now - start)) -ge "$DURATION" ]; then
        break
    fi
    iter=$((iter + 1))
    idir="$OUT_DIR/iter-$iter"
    mkdir -p "$idir" || test_result_finish FAIL "cannot create $idir"
    fails_before=${TEST_RESULT_FAIL_COUNT:-0}
    run_with_bounded_timeout $((TIMEOUT + 30)) python3 "$CLIENT" pingpong --cpus "$IPI_CPUS" \
        --rounds "$ROUNDS" --timeout "$TIMEOUT" >"$idir/pingpong.txt" 2>"$idir/pingpong.err"
    prc=$?
    ipi_judge_pingpong "$idir/pingpong.txt" "$ROUNDS" "$MIN_GROWTH" "iteration $iter: "
    if [ "$prc" -ne 0 ] || [ "$IPI_PP_OK" -ne "$pairs" ]; then
        [ "$IPI_PP_BAD" -gt 0 ] ||
            test_result_record FAIL "iteration $iter: ping-pong ended rc=$prc with $IPI_PP_OK of $pairs ordered pairs completed within ${TIMEOUT}s: $(read_last_line "$idir/pingpong.err")"
    fi
    mrc=0
    if [ "$mb_unsup" -eq 0 ]; then
        run_with_bounded_timeout $((TIMEOUT + 30)) python3 "$CLIENT" membarrier --cpus "$IPI_CPUS" \
            --calls "$CALLS" --timeout "$TIMEOUT" >"$idir/membarrier.txt" 2>"$idir/membarrier.err"
        mrc=$?
    fi
    if [ "$mrc" -eq 3 ]; then
        mb_unsup=1
        test_result_record SKIP "membarrier PRIVATE_EXPEDITED is not offered ($(grep '^MB-UNSUPPORTED ' "$idir/membarrier.txt")); only the wakeup IPIs are judged"
    elif [ "$mrc" -ne 0 ]; then
        test_result_record FAIL "iteration $iter: membarrier client rc=$mrc: $(read_last_line "$idir/membarrier.err")"
    elif [ "$mb_unsup" -eq 0 ]; then
        ipi_judge_membarrier "$idir/membarrier.txt" "$CALLS" "$MIN_GROWTH" "iteration $iter: "
        if [ "$IPI_MB_BAD" -eq 0 ] && [ "$IPI_MB_OK" -ne "$IPI_NCPU" ]; then
            test_result_record FAIL "iteration $iter: membarrier results cover $IPI_MB_OK of $IPI_NCPU CPUs, see $idir/membarrier.txt"
        fi
    fi
    left="$(ipi_client_leftovers | tr '\n' ' ')"
    [ -z "$left" ] || test_result_record FAIL "iteration $iter: client processes still running after the iteration: $left"
    ONLINE_NOW="$(read_first_line "$IPI_SYS_CPU/online")"
    log_info "iteration $iter: pingpong ok=$IPI_PP_OK/$pairs $(grep '^PP-SUMMARY ' "$idir/pingpong.txt") membarrier ok=${IPI_MB_OK:-0}/$IPI_NCPU online=$ONLINE_NOW $(system_resource_snapshot)"
    if [ "${TEST_RESULT_FAIL_COUNT:-0}" -gt "$fails_before" ]; then
        log_fail "first failing iteration: $iter, evidence in $idir"
        break
    fi
done

RES1=$(system_resource_snapshot)
log_info "Resources after $iter iterations: $(system_resource_summary "$RES0" "$RES1") (logged, not judged: system-wide counters are not a leak gate)"
if kernel_log_window_faults "$MARK" "$OUT_DIR/kernel-during-test.log" \
        'ipi_handler|handle_IPI|membarrier|arch/arm64/kernel/smp' 'Unknown IPI|rcu.*(stall|self-detected)|detected stalls'; then
    test_result_record FAIL "kernel logged IPI or RCU faults during the run, see $OUT_DIR/kernel-during-test.log.faults: $(head -n 1 "$OUT_DIR/kernel-during-test.log.faults")"
else
    klrc=$?
    if [ "$klrc" -eq 2 ]; then
        log_warn "Kernel log is unavailable; messages during the run were not checked"
    else
        test_result_record PASS "no Unknown IPI, RCU stall or IPI-path fault in the kernel log across $iter iterations"
    fi
fi
if [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
    test_result_record PASS "$iter iterations: every ordered pair of CPUs $IPI_CPUS delivered wakeup IPIs (>= $MIN_GROWTH per $ROUNDS round trips) and membarrier raised the Function call count on each CPU, no client process left behind"
fi
test_result_finish
