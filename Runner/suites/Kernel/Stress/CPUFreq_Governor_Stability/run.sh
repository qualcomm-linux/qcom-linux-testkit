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

TESTNAME="CPUFreq_Governor_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "CPUFreq stability run interrupted, policy restored by the helper"' HUP INT TERM

ITERATIONS="${ITERATIONS:-20}"

# usage
# Print supported invocation, no mutation.
usage() {
    echo "Usage: $0 [--iterations N] [--help]"
    echo "  --iterations N  governor/frequency cycles per policy (default 20)"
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
            --iterations)
                if [ "$#" -lt 2 ]; then
                    test_result_finish FAIL "--iterations needs a value"
                fi
                ITERATIONS=$2
                shift
                ;;
            *)
                test_result_finish FAIL "Unsupported CPUFreq stability option: $1"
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

if ! is_unsigned_number "$ITERATIONS" || [ "$ITERATIONS" -lt 1 ]; then
    test_result_finish FAIL "ITERATIONS must be a positive integer, got '$ITERATIONS'"
fi

OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR" || test_result_finish FAIL "Cannot create evidence directory $OUT_DIR"
log_info "CPUFreq stability evidence: $OUT_DIR iterations=$ITERATIONS root=$(cpufreq_cpu_root)"

# Kernel log baseline, so only new cpufreq errors count.
scan_dmesg_errors "$OUT_DIR/dmesg_before" 'cpufreq|cpu-freq|scmi|opp|qcom-cpufreq' >/dev/null 2>&1
before_status=$DMESG_ACCESS_STATUS
before_errors=$(wc -l <"$OUT_DIR/dmesg_before/dmesg_errors.log" 2>/dev/null | tr -d '[:space:]')
before_errors=${before_errors:-0}
log_info "kernel log baseline: access=$before_status cpufreq_error_lines=$before_errors"

policy_count=0
for policy_dir in "$(cpufreq_cpu_root)"/cpufreq/policy*; do
    [ -d "$policy_dir" ] || continue
    policy_count=$((policy_count + 1))
    policy_name=${policy_dir##*/}
    mkdir "$OUT_DIR/$policy_name" || test_result_finish FAIL "Cannot create evidence for $policy_name"
    cpufreq_stress_policy "$policy_dir" "$OUT_DIR/$policy_name" "$ITERATIONS" >"$OUT_DIR/$policy_name/stress.log" 2>&1
    policy_rc=$?
    cat "$OUT_DIR/$policy_name/stress.log"
    case "$policy_rc" in
        0)
            test_result_record PASS "$policy_name survived $ITERATIONS governor/frequency cycles and was restored"
            ;;
        4)
            test_result_record SKIP "$policy_name has nothing to cycle (no non-userspace governor and no frequency table)"
            ;;
        *)
            test_result_record FAIL "$policy_name stress failed: $(grep -m1 '^FAIL' "$OUT_DIR/$policy_name/stress.log" || echo 'helper failed, see stress.log')"
            ;;
    esac
done

if [ "$policy_count" -eq 0 ]; then
    if dt_cpu=$(cpufreq_dt_expected_cpu); then
        test_result_record FAIL "No CPUFreq policy registered, but devicetree ${dt_cpu%% *} declares DVFS (${dt_cpu#* }), cpufreq driver missing or not probed"
    else
        test_result_record SKIP "No CPUFreq policy and no devicetree DVFS declaration, feature absent on this image"
    fi
elif [ "$before_status" = available ]; then
    scan_dmesg_errors "$OUT_DIR/dmesg_after" 'cpufreq|cpu-freq|scmi|opp|qcom-cpufreq' >/dev/null 2>&1
    after_errors=$(wc -l <"$OUT_DIR/dmesg_after/dmesg_errors.log" 2>/dev/null | tr -d '[:space:]')
    after_errors=${after_errors:-0}
    log_info "kernel log after: access=$DMESG_ACCESS_STATUS cpufreq_error_lines=$after_errors"
    if [ "$DMESG_ACCESS_STATUS" = available ] && [ "$after_errors" -gt "$before_errors" ]; then
        tail -n 20 "$OUT_DIR/dmesg_after/dmesg_errors.log"
        test_result_record FAIL "Kernel log gained $((after_errors - before_errors)) cpufreq error line(s) during the run"
    else
        test_result_record PASS "No new cpufreq kernel errors during the run"
    fi
else
    log_warn "Kernel log not readable ($before_status), kernel error check not performed"
fi

test_result_finish
