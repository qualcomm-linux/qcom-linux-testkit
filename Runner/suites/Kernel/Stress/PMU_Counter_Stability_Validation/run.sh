#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Stability: repeated perf_event_open/count/close cycles on the Arm PMU with
# per-iteration count checks, fd leak and SUnreclaim trend checks. No cycle
# that could end past --time-budget is started, so the verdict is always
# published.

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

TESTNAME="PMU_Counter_Stability_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

LOOPS=2000000
ITERATIONS=50
MIN_COUNT=100000
TIME_BUDGET=840
CLIENT="$SCRIPT_DIR/../../Baseport/PMU_Counter_Validation/pmu_client.py"
PMU_ROOT=${PMU_ROOT:-/sys/bus/event_source/devices}

usage() {
    cat <<EOF
Usage: $0 [options]

  --iterations N  Open/count/close cycles (default $ITERATIONS)
  --loops N       Busy-loop iterations per measurement (default $LOOPS)
  --min-count N   Minimum cycle/instruction count expected (default $MIN_COUNT)
  --time-budget S Do not start a cycle that could end past S seconds of run
                  time (default $TIME_BUDGET)
EOF
}

trap 'test_result_finish FAIL "interrupted"' HUP INT TERM
START_S=$(get_monotonic_seconds)

while [ "$#" -gt 0 ]; do
    case "$1" in
        --loops|--min-count|--iterations|--time-budget)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$2" in
                ''|*[!0-9]*) test_result_finish FAIL "$1 must be a positive number, got '$2'" ;;
            esac
            if [ "$2" -eq 0 ] 2>/dev/null; then
                test_result_finish FAIL "$1 must be greater than 0, got '$2'"
            fi
            case "$1" in
                --loops) LOOPS=$2 ;;
                --iterations) ITERATIONS=$2 ;;
                --time-budget) TIME_BUDGET=$2 ;;
                *) MIN_COUNT=$2 ;;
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

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies python3 uname grep; then
    test_result_finish SKIP "python3 is not available for the perf_event_open client"
fi
[ "$(uname -m)" = "aarch64" ] ||
    test_result_finish SKIP "Arm PMU validation applies to arm64, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR iterations=$ITERATIONS loops=$LOOPS min_count=$MIN_COUNT time_budget=${TIME_BUDGET}s pmu_root=$PMU_ROOT"

found=0
for d in "$PMU_ROOT"/armv8_*; do
    if [ -d "$d" ]; then
        found=1
    fi
done
if [ "$found" -eq 0 ]; then
    test_result_finish SKIP "No armv8_* PMU under $PMU_ROOT: kernel without ARM_PMUV3 or no PMU DT node"
fi

BASE_DMESG="$OUT_DIR/dmesg_before.log"
dmesg >"$BASE_DMESG" 2>/dev/null || : >"$BASE_DMESG"
LOG="$OUT_DIR/pmu_client.log"
# The client gets what is left of the budget after setup.
LEFT_S=$((TIME_BUDGET - ($(get_monotonic_seconds) - START_S)))
[ "$LEFT_S" -gt 0 ] || LEFT_S=1
LOOPS=$LOOPS MIN_COUNT=$MIN_COUNT ITERATIONS=$ITERATIONS TIME_BUDGET=$LEFT_S python3 "$CLIENT" stability >"$LOG" 2>&1
rc=$?
cat "$LOG"
ncase=$(grep -c '^CASE ' "$LOG")
if [ "$ncase" -eq 0 ]; then
    test_result_finish FAIL "pmu_client.py reported no cases"
fi

while IFS= read -r line; do
    case "$line" in
        "CASE "*)
            rest=${line#CASE }
            name=${rest%% *}
            rest=${rest#* }
            st=${rest%% *}
            detail=${rest#* }
            test_result_record "$st" "$name: $detail"
            ;;
    esac
done <"$LOG"
if [ "$rc" -ne 0 ]; then
    test_result_record FAIL "pmu_client.py exited with rc=$rc after $ncase case(s), see log above"
fi

scan_dmesg_errors "$OUT_DIR" "pmu|perf|armv8" || true
log_info "dmesg access: ${DMESG_ACCESS_STATUS:-unknown}"
NEW_ERRORS="$OUT_DIR/dmesg_new_errors.log"
grep -vxFf "$BASE_DMESG" "$OUT_DIR/dmesg_errors.log" >"$NEW_ERRORS" 2>/dev/null || true
if [ "${DMESG_ACCESS_STATUS:-}" = "ok" ] && [ -s "$NEW_ERRORS" ]; then
    head -20 "$NEW_ERRORS"
    test_result_record FAIL "kernel log gained PMU/perf errors during the run, see above"
fi

test_result_finish
