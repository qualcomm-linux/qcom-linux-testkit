#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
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
. "$TOOLS/lib_sched_pelt.sh"

ITERATIONS=3
FAIR_SECONDS=10
MIN_RATIO=0.80
RUN_MS=2
SLEEP_MS=14
SLEEP_TOL_PCT=20
SLEEP_PERIODS=100
STABLE_PERIOD_MS=20
STABLE_PERIODS=60
MAX_MIGRATIONS=5
CPU=auto

usage() {
    cat <<USAGE
Usage: $0 [--iterations N] [--fairness-seconds N] [--min-ratio R] [--cpu N|auto]
          [--run-ms N] [--sleep-ms N] [--sleep-tol-pct N] [--sleep-periods N]
          [--stable-period-ms N] [--stable-periods N] [--max-migrations N]
USAGE
}

# parse_args <arguments...>
# Reject unknown options with FAIL so the .res file is always published.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --iterations|--fairness-seconds|--min-ratio|--cpu|--run-ms|--sleep-ms|--sleep-tol-pct|--sleep-periods|--stable-period-ms|--stable-periods|--max-migrations)
                [ "$#" -ge 2 ] || test_result_finish FAIL "option $1 needs a value"
                case "$1" in
                    --iterations) ITERATIONS="$2" ;;
                    --fairness-seconds) FAIR_SECONDS="$2" ;;
                    --min-ratio) MIN_RATIO="$2" ;;
                    --cpu) CPU="$2" ;;
                    --run-ms) RUN_MS="$2" ;;
                    --sleep-ms) SLEEP_MS="$2" ;;
                    --sleep-tol-pct) SLEEP_TOL_PCT="$2" ;;
                    --sleep-periods) SLEEP_PERIODS="$2" ;;
                    --stable-period-ms) STABLE_PERIOD_MS="$2" ;;
                    --stable-periods) STABLE_PERIODS="$2" ;;
                    *) MAX_MIGRATIONS="$2" ;;
                esac
                shift 2
                ;;
            *)
                usage
                test_result_finish FAIL "Unsupported option: $1"
                ;;
        esac
    done
}

pelt_init Sched_PELT_CFS_Behaviour_Validation
parse_args "$@"
pelt_need_uint --iterations "$ITERATIONS"
pelt_need_uint --fairness-seconds "$FAIR_SECONDS" 2
pelt_need_num --min-ratio "$MIN_RATIO"
pelt_need_uint --run-ms "$RUN_MS"
pelt_need_uint --sleep-ms "$SLEEP_MS"
pelt_need_uint --sleep-tol-pct "$SLEEP_TOL_PCT"
pelt_need_uint --sleep-periods "$SLEEP_PERIODS" 10
pelt_need_uint --stable-period-ms "$STABLE_PERIOD_MS" 2
pelt_need_uint --stable-periods "$STABLE_PERIODS" 10
pelt_need_uint --max-migrations "$MAX_MIGRATIONS" 0
pelt_outdir
pelt_prepare
if [ "$CPU" = auto ]; then
    CPU=$(pelt_last_cpu)
fi
case ",$PELT_CPUS," in
    *",$CPU,"*) ;;
    *) test_result_finish FAIL "invalid --cpu $CPU: not usable by this process (usable: $PELT_CPUS)" ;;
esac
log_info "Selection: iterations=$ITERATIONS fairness cpu=$CPU window=${FAIR_SECONDS}s min_ratio=$MIN_RATIO sleep=${RUN_MS}ms run/${SLEEP_MS}ms sleep tol=${SLEEP_TOL_PCT}% periods=$SLEEP_PERIODS stable period=${STABLE_PERIOD_MS}ms x$STABLE_PERIODS max_migrations=$MAX_MIGRATIONS"
test_result_record PASS "prerequisites: python3, /proc/<pid>/schedstat and CPU$CPU available"

# Kernel log baseline before the workload, judged only for new lines.
pelt_dmesg_baseline "$OUT_DIR/dmesg-before"

i=0
sleep_skipped=0
while [ "$i" -lt "$ITERATIONS" ]; do
    i=$((i + 1))
    log_info "=== iteration $i/$ITERATIONS ==="
    # Case 1: two nice-0 busy tasks on one CPU share it fairly.
    pelt_fairness_run "fair-$i" "$CPU" 2 0,0 "$FAIR_SECONDS"
    rc=$?
    if pelt_client_status "fair-$i" "$rc" "fairness iteration $i"; then
        if pelt_fairness_judge "fair-$i" "$CPU" "$MIN_RATIO"; then
            test_result_record PASS "fairness iteration $i: runtime ratio $(pelt_kv "$OUT_DIR/fair-$i.kv" "cpu.$CPU.ratio") >= $MIN_RATIO on CPU$CPU"
        else
            test_result_record FAIL "fairness iteration $i: runtime ratio $(pelt_kv "$OUT_DIR/fair-$i.kv" "cpu.$CPU.ratio") < $MIN_RATIO on CPU$CPU (steady-state half $(pelt_kv "$OUT_DIR/fair-$i.kv" "cpu.$CPU.steady_ratio"), runtimes $(pelt_kv "$OUT_DIR/fair-$i.kv" "cpu.$CPU.runtime_ns") ns)"
        fi
    fi
    # Case 2: kernel sleep accounting follows the programmed sleep.
    if [ "$sleep_skipped" -eq 0 ]; then
        pelt_sleep_check "sleep-$i" "$SLEEP_MS" "$SLEEP_TOL_PCT" "$SLEEP_PERIODS" "$RUN_MS"
        src=$?
        if [ "$src" -eq 0 ]; then
            test_result_record PASS "sleep tracking iteration $i: kernel mean sleep $(pelt_kv "$OUT_DIR/sleep-$i.kv" kernel_sleep_mean_ms)ms within ${SLEEP_TOL_PCT}% of ${SLEEP_MS}ms"
        elif [ "$src" -eq 2 ]; then
            sleep_skipped=1
        fi
    fi
    # Case 3: a 50% duty task stays put once its load signal settles.
    if pelt_stable_check "stable-$i" "$STABLE_PERIOD_MS" "$STABLE_PERIODS" "$MAX_MIGRATIONS"; then
        test_result_record PASS "stable load iteration $i: $(pelt_kv "$OUT_DIR/stable-$i.kv" migrations_second_half) migrations in the steady-state half (limit $MAX_MIGRATIONS)"
    fi
done

pelt_dmesg_check "after workload" "$OUT_DIR/dmesg-after"
test_result_finish
