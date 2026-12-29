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

TESTNAME="IPI_Delivery_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
ROUNDS=1000
CALLS=1000
MIN_GROWTH=10
TIMEOUT=600
SEL_CPUS=""
INCLUDE_ISOLATED=0

usage() {
    cat <<EOF2
Usage: $0 [--cpus LIST] [--rounds N] [--calls M] [--min-growth G] [--timeout S] [--include-isolated]

  --cpus LIST         Online CPUs to test, Linux CPU list (default: online CPUs
                      without isolated and nohz_full CPUs)
  --rounds N          Round trips per ordered CPU pair, 100 to 100000 (default $ROUNDS)
  --calls M           membarrier calls per issuer CPU, 100 to 100000 (default $CALLS)
  --min-growth G      Least IPI count growth required on a targeted CPU, 1 to
                      100000 (default $MIN_GROWTH)
  --timeout S         Bound for each client run, 60 to 86400 s (default $TIMEOUT)
  --include-isolated  Also test isolated and nohz_full CPUs
EOF2
}

# parse_args <args...>: read the options. Returns 1 on bad input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --include-isolated) INCLUDE_ISOLATED=1; shift ;;
            --cpus|--rounds|--calls|--min-growth|--timeout)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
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
    is_decimal_in_range "$ROUNDS" 100 100000 && is_decimal_in_range "$CALLS" 100 100000 &&
        is_decimal_in_range "$MIN_GROWTH" 1 100000 && is_decimal_in_range "$TIMEOUT" 60 86400
}

# cleanup: the clients restore their own affinity and reap their children;
# nothing else is changed on the target.
cleanup() {
    return 0
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $* (--rounds/--calls 100..100000, --min-growth 1..100000, --timeout 60..86400)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"

command -v python3 >/dev/null 2>&1 ||
    test_result_finish SKIP "python3 is not available; the pinned ping-pong and membarrier clients need it (image: python3)"
CLIENT="$TOOLS/ipi_client.py"
[ -r "$CLIENT" ] || test_result_finish FAIL "client $CLIENT is missing from the checkout"

ipi_select_cpus "$SEL_CPUS" "$INCLUDE_ISOLATED"
CPUS=$IPI_CPUS
ncpu=$IPI_NCPU

# ---- Inventory: IPI rows of /proc/interrupts ----
INV="$OUT_DIR/inventory.txt"
python3 "$CLIENT" inventory --cpus "${CPUS:-0}" >"$INV" 2>"$OUT_DIR/inventory.err"
irc=$?
log_file_with_label INV "$INV"
[ "$irc" -eq 0 ] || test_result_finish FAIL "IPI inventory failed (rc=$irc): $(read_last_line "$OUT_DIR/inventory.err")"
nrows=$(grep -c '^INV-ROW ' "$INV")
[ "$nrows" -gt 0 ] ||
    test_result_finish SKIP "/proc/interrupts has no IPI<n> rows; the kernel does not expose arm64 genirq IPIs"
[ "$ncpu" -ge 2 ] ||
    test_result_finish SKIP "only $ncpu eligible CPU (${CPUS:-none}); a cross-CPU IPI check needs two"

for kind in resched func; do
    if ! grep -q "^INV-ROW .* kind=$kind " "$INV"; then
        test_result_record FAIL "/proc/interrupts has no IPI row of kind $kind ($(grep '^INV-KINDS ' "$INV"))"
    fi
done
if grep -q '^INV-MISSING ' "$INV"; then
    test_result_record FAIL "online CPUs without IPI counters in /proc/interrupts: $(grep '^INV-MISSING ' "$INV" | tr '\n' ';')"
else
    test_result_record PASS "every selected CPU ($CPUS) has a counter in all $nrows IPI rows"
fi

# A polling idle driver wakes a CPU through TIF_POLLING_NRFLAG without an IPI.
idle_drv="$(read_first_line "$IPI_SYS_CPU/cpuidle/current_driver")"
log_info "cpuidle driver: ${idle_drv:-none}"
pairs=$((ncpu * (ncpu - 1)))
log_info "Selection: cpus=$CPUS ordered_pairs=$pairs rounds=$ROUNDS calls=$CALLS min_growth=$MIN_GROWTH timeout=${TIMEOUT}s"
MARK=$(kernel_log_mark 2>/dev/null || printf '0\n')

# ---- Wakeup IPIs: pinned ping-pong over every ordered pair ----
# try_to_wake_up() queues a wakeup of an idle remote CPU on its wakelist
# (ttwu_queue_cond(), kernel/sched/core.c) when the CPUs do not share a cache,
# which sends the call-function IPI, and otherwise enqueues remotely and
# resched_curr() sends the reschedule IPI. Either row proves the delivery, so
# the sleeper's Rescheduling + Function call growth is judged.
if [ "$idle_drv" = haltpoll ]; then
    test_result_record SKIP "cpuidle driver is haltpoll: a polling idle CPU is woken without an IPI, so wakeup IPI delivery cannot be judged"
else
    PP="$OUT_DIR/pingpong.txt"
    run_with_bounded_timeout $((TIMEOUT + 30)) python3 "$CLIENT" pingpong --cpus "$CPUS" \
        --rounds "$ROUNDS" --timeout "$TIMEOUT" >"$PP" 2>"$OUT_DIR/pingpong.err"
    prc=$?
    log_file_with_label PP "$PP"
    log_file_tail_with_label PP-ERR "$OUT_DIR/pingpong.err" 5
    ipi_judge_pingpong "$PP" "$ROUNDS" "$MIN_GROWTH" ""
    pp_ok=$IPI_PP_OK
    pp_bad=$IPI_PP_BAD
    if [ "$prc" -ne 0 ]; then
        test_result_record FAIL "ping-pong client exited rc=$prc: $(read_last_line "$OUT_DIR/pingpong.err")"
    elif [ "$pp_bad" -eq 0 ] && [ "$pp_ok" -eq "$pairs" ]; then
        test_result_record PASS "wakeup IPIs reached the sleeper CPU on all $pairs ordered pairs (>= $MIN_GROWTH IPIs per $ROUNDS round trips); $(grep '^PP-SUMMARY ' "$PP")"
    elif [ "$pp_bad" -eq 0 ]; then
        test_result_record FAIL "only $pp_ok of $pairs ordered pairs completed within ${TIMEOUT}s; lower --rounds or raise --timeout"
    fi
fi

# ---- Function call IPIs: membarrier(PRIVATE_EXPEDITED) ----
# membarrier_private_expedited() (kernel/sched/membarrier.c) sends
# smp_call_function IPIs to every CPU whose current task shares the mm.
MB="$OUT_DIR/membarrier.txt"
run_with_bounded_timeout $((TIMEOUT + 30)) python3 "$CLIENT" membarrier --cpus "$CPUS" \
    --calls "$CALLS" --timeout "$TIMEOUT" >"$MB" 2>"$OUT_DIR/membarrier.err"
mrc=$?
log_file_with_label MB "$MB"
log_file_tail_with_label MB-ERR "$OUT_DIR/membarrier.err" 5
if [ "$mrc" -eq 3 ]; then
    test_result_record SKIP "membarrier PRIVATE_EXPEDITED is not offered ($(grep '^MB-UNSUPPORTED ' "$MB")); CONFIG_MEMBARRIER or the syscall is absent"
elif [ "$mrc" -ne 0 ]; then
    test_result_record FAIL "membarrier client failed rc=$mrc: $(grep '^MB-REGISTER-FAILED' "$MB") $(read_last_line "$OUT_DIR/membarrier.err")"
else
    ipi_judge_membarrier "$MB" "$CALLS" "$MIN_GROWTH" ""
    mb_ok=$IPI_MB_OK
    mb_bad=$IPI_MB_BAD
    if [ "$mb_bad" -eq 0 ] && [ "$mb_ok" -eq "$ncpu" ]; then
        test_result_record PASS "membarrier IPIs raised the Function call count (>= $MIN_GROWTH) on all $ncpu selected CPUs over two issuer CPUs"
    elif [ "$mb_bad" -eq 0 ]; then
        test_result_record FAIL "membarrier results cover $mb_ok of $ncpu CPUs, see $MB"
    fi
fi

# ---- Kernel log ----
if kernel_log_window_faults "$MARK" "$OUT_DIR/kernel-during-test.log" \
        'ipi_handler|handle_IPI|membarrier|arch/arm64/kernel/smp' 'Unknown IPI|rcu.*(stall|self-detected)|detected stalls'; then
    test_result_record FAIL "kernel logged IPI or RCU faults during the run, see $OUT_DIR/kernel-during-test.log.faults: $(head -n 1 "$OUT_DIR/kernel-during-test.log.faults")"
else
    klrc=$?
    if [ "$klrc" -eq 2 ]; then
        log_warn "Kernel log is unavailable; messages during the run were not checked"
    else
        test_result_record PASS "no Unknown IPI, RCU stall or IPI-path fault in the kernel log during the run"
    fi
fi
test_result_finish
