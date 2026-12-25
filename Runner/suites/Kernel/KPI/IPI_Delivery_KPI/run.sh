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

TESTNAME="IPI_Delivery_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
SAMPLES=5
WARMUP=1
ROUNDS=1000
TIMEOUT=300
SEL_CPUS=""
INCLUDE_ISOLATED=0
MAX_MEDIAN_US=""
MAX_P99_US=""

usage() {
    cat <<EOF2
Usage: $0 [--samples N] [--warmup N] [--rounds N] [--cpus LIST] [--timeout S] [--max-median-us U] [--max-p99-us U] [--include-isolated]

  --samples N         Measured passes over all ordered CPU pairs, 3 to 100 (default $SAMPLES)
  --warmup N          Discarded passes first, 0 to 10 (default $WARMUP)
  --rounds N          Round trips per ordered pair and pass, 100 to 100000 (default $ROUNDS)
  --cpus LIST         CPUs to measure (default: online CPUs without isolated and nohz_full)
  --timeout S         Bound for each pass, 30 to 86400 s (default $TIMEOUT)
  --max-median-us U   Optional goal for the worst pair median round trip, microseconds
  --max-p99-us U      Optional goal for the worst pair p99 round trip, microseconds
  --include-isolated  Also measure isolated and nohz_full CPUs

Workload: a pinned waker and sleeper pass one byte through two pipes, so each
round trip is two cross-CPU wakeups. No goal is applied unless supplied.
EOF2
}

# parse_args <args...>: read the options. Returns 1 on bad input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --include-isolated) INCLUDE_ISOLATED=1; shift ;;
            --samples|--warmup|--rounds|--cpus|--timeout|--max-median-us|--max-p99-us)
                [ "$#" -ge 2 ] || return 1
                case "$1" in
                    --samples) SAMPLES="$2" ;;
                    --warmup) WARMUP="$2" ;;
                    --rounds) ROUNDS="$2" ;;
                    --cpus) SEL_CPUS="$2" ;;
                    --timeout) TIMEOUT="$2" ;;
                    --max-median-us) MAX_MEDIAN_US="$2" ;;
                    *) MAX_P99_US="$2" ;;
                esac
                shift 2
                ;;
            *) return 1 ;;
        esac
    done
    is_decimal_in_range "$SAMPLES" 3 100 && is_decimal_in_range "$ROUNDS" 100 100000 &&
        is_decimal_in_range "$TIMEOUT" 30 86400 &&
        { [ "$WARMUP" = 0 ] || is_decimal_in_range "$WARMUP" 1 10; } &&
        { [ -z "$MAX_MEDIAN_US" ] || is_decimal_in_range "$MAX_MEDIAN_US" 1 100000000; } &&
        { [ -z "$MAX_P99_US" ] || is_decimal_in_range "$MAX_P99_US" 1 100000000; }
}

# cleanup: the client restores its own affinity; nothing else is changed.
cleanup() {
    return 0
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

if ! parse_args "$@"; then
    usage
    test_result_finish FAIL "invalid command line option: $* (--samples 3..100, --warmup 0..10, --rounds 100..100000, --timeout 30..86400, goals are positive integers)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "cannot create the evidence directory under $PWD/results/$TESTNAME"
log_info "Evidence: $OUT_DIR"

command -v python3 >/dev/null 2>&1 ||
    test_result_finish SKIP "python3 is not available; the pinned ping-pong client needs it (image: python3)"
CLIENT="$TOOLS/ipi_client.py"
[ -r "$CLIENT" ] || test_result_finish FAIL "client $CLIENT is missing from the checkout"

ipi_select_cpus "$SEL_CPUS" "$INCLUDE_ISOLATED"
python3 "$CLIENT" inventory --cpus "${IPI_CPUS:-0}" >"$OUT_DIR/inventory.txt" 2>"$OUT_DIR/inventory.err" ||
    test_result_finish FAIL "IPI inventory failed: $(read_last_line "$OUT_DIR/inventory.err")"
grep -q '^INV-ROW ' "$OUT_DIR/inventory.txt" ||
    test_result_finish SKIP "/proc/interrupts has no IPI<n> rows; the kernel does not expose arm64 genirq IPIs"
[ "$IPI_NCPU" -ge 2 ] ||
    test_result_finish SKIP "only $IPI_NCPU eligible CPU (${IPI_CPUS:-none}); a cross-CPU latency needs two"
pairs=$((IPI_NCPU * (IPI_NCPU - 1)))
log_info "Workload: cross-CPU wakeup round trip over $pairs ordered pairs of CPUs $IPI_CPUS, $ROUNDS round trips per pair and pass, warmup=$WARMUP samples=$SAMPLES, build=$(uname -r)"

TABLE="$OUT_DIR/ipi_kpi.csv"
printf 'sample,a,b,min_us,median_us,p99_us,max_us\n' >"$TABLE"
pass=0
total=$((WARMUP + SAMPLES))
while [ "$pass" -lt "$total" ]; do
    pass=$((pass + 1))
    pf="$OUT_DIR/pass-$pass.txt"
    run_with_bounded_timeout $((TIMEOUT + 30)) python3 "$CLIENT" pingpong --cpus "$IPI_CPUS" \
        --rounds "$ROUNDS" --timeout "$TIMEOUT" >"$pf" 2>"$OUT_DIR/pass-$pass.err"
    prc=$?
    okn=$(grep -c '^PP .* status=ok ' "$pf")
    if [ "$prc" -ne 0 ] || [ "$okn" -ne "$pairs" ]; then
        log_file_tail_with_label "PASS-$pass" "$pf" 8
        test_result_finish FAIL "invalid measurement: pass $pass completed $okn of $pairs ordered pairs (rc=$prc, bound ${TIMEOUT}s): $(read_last_line "$OUT_DIR/pass-$pass.err")"
    fi
    if [ "$pass" -le "$WARMUP" ]; then
        log_info "warm-up pass $pass discarded: $(grep '^PP-SUMMARY ' "$pf")"
        continue
    fi
    s=$((pass - WARMUP))
    while IFS= read -r line; do
        case "$line" in PP\ *) ;; *) continue ;; esac
        printf '%s,%s,%s,%s,%s,%s,%s\n' "$s" "$(system_resource_field "$line" a)" "$(system_resource_field "$line" b)" \
            "$(system_resource_field "$line" min_us)" "$(system_resource_field "$line" median_us)" \
            "$(system_resource_field "$line" p99_us)" "$(system_resource_field "$line" max_us)" >>"$TABLE"
    done <"$pf"
    log_info "sample $s: $(grep '^PP-SUMMARY ' "$pf")"
done

# Per pair: median over samples of the per-pass median and p99 round trip.
SUMMARY="$OUT_DIR/ipi_kpi_pairs.txt"
awk -F, 'NR > 1 { k = $2 "->" $3; n[k]++; med[k, n[k]] = $5 + 0; p99[k, n[k]] = $6 + 0 }
    function middle(arr, k, n,    i, j, t, v) {
        for (i = 1; i <= n; i++) v[i] = arr[k, i]
        for (i = 2; i <= n; i++) { t = v[i]; for (j = i - 1; j >= 1 && v[j] > t; j--) v[j + 1] = v[j]; v[j + 1] = t }
        return v[int((n + 1) / 2)]
    }
    END { for (k in n) printf "%s samples=%d median_us=%.1f p99_us=%.1f\n", k, n[k], middle(med, k, n[k]), middle(p99, k, n[k]) }' "$TABLE" | sort -t- -k1,1n >"$SUMMARY"
log_info "Per ordered pair (median over $SAMPLES samples of each pass's median and p99, microseconds):"
log_file_with_label KPI "$SUMMARY"
worst_med=$(sed 's/.*median_us=\([0-9.]*\) .*/\1/' "$SUMMARY" | sort -n | tail -n 1)
best_med=$(sed 's/.*median_us=\([0-9.]*\) .*/\1/' "$SUMMARY" | sort -n | head -n 1)
worst_p99=$(sed 's/.*p99_us=\([0-9.]*\)$/\1/' "$SUMMARY" | sort -n | tail -n 1)
log_info "KPI cross_cpu_wakeup_round_trip: pair median min=$best_med us max=$worst_med us, worst pair p99=$worst_p99 us over $pairs pairs and $SAMPLES samples; table $TABLE"

verdict=PASS
if [ -z "$worst_med" ] || [ -z "$worst_p99" ]; then
    test_result_finish FAIL "invalid measurement: no latency values were collected"
fi
if [ -n "$MAX_MEDIAN_US" ] && [ "$(awk -v a="$worst_med" -v b="$MAX_MEDIAN_US" 'BEGIN { print (a > b) }')" = 1 ]; then
    verdict=FAIL
    test_result_record FAIL "worst pair median round trip $worst_med us exceeds the goal $MAX_MEDIAN_US us"
fi
if [ -n "$MAX_P99_US" ] && [ "$(awk -v a="$worst_p99" -v b="$MAX_P99_US" 'BEGIN { print (a > b) }')" = 1 ]; then
    verdict=FAIL
    test_result_record FAIL "worst pair p99 round trip $worst_p99 us exceeds the goal $MAX_P99_US us"
fi
if [ "$verdict" = PASS ]; then
    test_result_record PASS "cross-CPU wakeup round trip measured on $pairs pairs x $SAMPLES samples: pair median $best_med..$worst_med us, worst p99 $worst_p99 us (goals: median=${MAX_MEDIAN_US:-none} p99=${MAX_P99_US:-none})"
fi
test_result_finish
