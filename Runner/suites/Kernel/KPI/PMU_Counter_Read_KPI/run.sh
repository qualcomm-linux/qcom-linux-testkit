#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# KPI: latency of reading an enabled Arm PMU cycle counter via read(2),
# microseconds per read (1000 reads per sample), median/min/max after warm-up.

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

TESTNAME="PMU_Counter_Read_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

SAMPLES=7
WARMUP=1
MAX_READ_US=""
CLIENT="$SCRIPT_DIR/../../Baseport/PMU_Counter_Validation/pmu_client.py"
PMU_ROOT=${PMU_ROOT:-/sys/bus/event_source/devices}

usage() {
    cat <<EOF
Usage: $0 [options]

  --samples N     Measured samples (default $SAMPLES)
  --warmup N      Warm-up samples (default $WARMUP)
  --max-read-us N Optional goal for median us of a counter read(2), measured over 1000 reads per sample
EOF
}

trap 'test_result_finish FAIL "interrupted"' HUP INT TERM

while [ "$#" -gt 0 ]; do
    case "$1" in
        --samples|--warmup|--max-read-us)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$2" in
                ''|*[!0-9]*) test_result_finish FAIL "$1 must be a positive number, got '$2'" ;;
            esac
            if [ "$1" != "--warmup" ] && [ "$2" -eq 0 ] 2>/dev/null; then
                test_result_finish FAIL "$1 must be greater than 0, got '$2'"
            fi
            case "$1" in
                --samples) SAMPLES=$2 ;;
                --warmup) WARMUP=$2 ;;
                *) MAX_READ_US=$2 ;;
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
log_info "Evidence: $OUT_DIR samples=$SAMPLES warmup=$WARMUP goal=${MAX_READ_US:-none} pmu_root=$PMU_ROOT"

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
SAMPLES=$SAMPLES WARMUP=$WARMUP MAX_READ_US=$MAX_READ_US python3 "$CLIENT" kpi >"$LOG" 2>&1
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
