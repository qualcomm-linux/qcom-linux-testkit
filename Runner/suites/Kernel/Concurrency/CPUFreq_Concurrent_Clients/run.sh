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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_performance.sh"

TESTNAME="CPUFreq_Concurrent_Clients"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "CPUFreq concurrency run interrupted, policies restored by the helper"' HUP INT TERM

DURATION="${DURATION:-10}"
LOADERS="${LOADERS:-}"

# usage
# Print supported invocation, no mutation.
usage() {
    echo "Usage: $0 [--duration SECONDS] [--loaders N] [--help]"
    echo "  --duration  overlap window in seconds (default 10)"
    echo "  --loaders   background busy loops (default min(nproc,4))"
}

# parse_args <arguments...>
# Reject unsupported options before any policy mutation.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h)
                usage
                exit 0
                ;;
            --duration|--loaders)
                if [ "$#" -lt 2 ]; then
                    test_result_finish FAIL "$1 needs a value"
                fi
                if [ "$1" = --duration ]; then
                    DURATION=$2
                else
                    LOADERS=$2
                fi
                shift
                ;;
            *)
                test_result_finish FAIL "Unsupported CPUFreq concurrency option: $1"
                ;;
        esac
        shift
    done
}
parse_args "$@"

# Seed the wall clock before the first step so the console timestamps
# are real; every duration below stays on the monotonic clock.
ensure_reasonable_clock || log_warn "System clock is still before 2020; durations stay monotonic"
wait_for_time_sync || log_info "System clock is not synchronized; durations stay monotonic"

if [ -z "$LOADERS" ]; then
    LOADERS=$(nproc 2>/dev/null || echo 1)
    [ "$LOADERS" -le 4 ] || LOADERS=4
fi
if ! is_unsigned_number "$DURATION" || [ "$DURATION" -lt 1 ] || ! is_unsigned_number "$LOADERS"; then
    test_result_finish FAIL "DURATION must be >= 1 and LOADERS an unsigned number, got '$DURATION' '$LOADERS'"
fi

OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR" || test_result_finish FAIL "Cannot create evidence directory $OUT_DIR"
log_info "CPUFreq concurrency evidence: $OUT_DIR duration=$DURATION loaders=$LOADERS root=$(cpufreq_cpu_root)"

scan_dmesg_errors "$OUT_DIR/dmesg_before" 'cpufreq|cpu-freq|scmi|opp|qcom-cpufreq' >/dev/null 2>&1
before_status=$DMESG_ACCESS_STATUS
before_errors=$(wc -l <"$OUT_DIR/dmesg_before/dmesg_errors.log" 2>/dev/null | tr -d '[:space:]')
before_errors=${before_errors:-0}
log_info "kernel log baseline: access=$before_status cpufreq_error_lines=$before_errors"

cpufreq_concurrency_run "$OUT_DIR" "$DURATION" "$LOADERS" >"$OUT_DIR/concurrency.log" 2>&1
run_rc=$?
cat "$OUT_DIR/concurrency.log"
case "$run_rc" in
    0)
        test_result_record PASS "All concurrent cpufreq clients completed without errors and policies were restored"
        ;;
    4)
        if dt_cpu=$(cpufreq_dt_expected_cpu); then
            test_result_record FAIL "No usable CPUFreq policy, but devicetree ${dt_cpu%% *} declares DVFS (${dt_cpu#* }), cpufreq driver missing or not probed"
        else
            test_result_record SKIP "No CPUFreq policy with at least two switchable non-userspace governors, contention cannot be exercised"
        fi
        ;;
    *)
        test_result_record FAIL "Concurrent cpufreq clients failed: $(grep -m1 -E 'rc=[1-9]|^FAIL|restore_rc=[1-9]' "$OUT_DIR/concurrency.log" || echo 'see concurrency.log')"
        ;;
esac

if [ "$run_rc" -ne 4 ]; then
    if [ "$before_status" = available ]; then
        scan_dmesg_errors "$OUT_DIR/dmesg_after" 'cpufreq|cpu-freq|scmi|opp|qcom-cpufreq' >/dev/null 2>&1
        after_errors=$(wc -l <"$OUT_DIR/dmesg_after/dmesg_errors.log" 2>/dev/null | tr -d '[:space:]')
        after_errors=${after_errors:-0}
        log_info "kernel log after: access=$DMESG_ACCESS_STATUS cpufreq_error_lines=$after_errors"
        if [ "$DMESG_ACCESS_STATUS" = available ] && [ "$after_errors" -gt "$before_errors" ]; then
            tail -n 20 "$OUT_DIR/dmesg_after/dmesg_errors.log"
            test_result_record FAIL "Kernel log gained $((after_errors - before_errors)) cpufreq error line(s) during the concurrent run"
        fi
    else
        log_warn "Kernel log not readable ($before_status), kernel error check not performed"
    fi
fi

test_result_finish
