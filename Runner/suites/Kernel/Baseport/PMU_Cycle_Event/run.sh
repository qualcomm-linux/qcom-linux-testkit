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
. "$TOOLS/lib_pmu.sh"

TESTNAME="PMU_Cycle_Event"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
MAX_CPUS="${PMU_CYCLE_MAX_CPUS:-0}"
LOG_FILE="$SCRIPT_DIR/$TESTNAME.log"

# Keep the console output in a suite-owned transcript from here onward. The
# re-run exits with the status of the inner run.
if [ -z "${PMU_TRANSCRIPT_ACTIVE:-}" ]; then
    pmu_reexec_with_transcript "$LOG_FILE" "$0" "$@" || true
fi

# usage
# Describe supported options. No side effects.
usage() {
    echo "Usage: $0 [--max-cpus N] [--iterations N] [--timeout SECONDS]"
    echo "  --max-cpus N      Test at most N online CPUs (0 = all, default 0)"
    echo "  --iterations N    Busy-loop iterations per measurement (default $PMU_CPU_ITERS)"
    echo "  --timeout SECONDS Per perf invocation timeout (default $PMU_PERF_TIMEOUT)"
}

# parse_args <arguments...>
# Validate options before running perf. Return nonzero on invalid input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h)
                usage
                exit 0
                ;;
            --max-cpus)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" || return 1
                MAX_CPUS="$2"
                shift 2
                ;;
            --iterations)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                PMU_CPU_ITERS="$2"
                shift 2
                ;;
            --timeout)
                [ "$#" -ge 2 ] || return 1
                is_unsigned_number "$2" && [ "$2" -gt 0 ] || return 1
                PMU_PERF_TIMEOUT="$2"
                shift 2
                ;;
            *)
                return 1
                ;;
        esac
    done
    is_unsigned_number "$MAX_CPUS" || return 1
    is_unsigned_number "$PMU_CPU_ITERS" && [ "$PMU_CPU_ITERS" -gt 0 ] || return 1
    is_unsigned_number "$PMU_PERF_TIMEOUT" && [ "$PMU_PERF_TIMEOUT" -gt 0 ]
}

# report_measure_failure <label> <return-code> <output-file>
# Record a FAIL for a failed cycle measurement with the reason in the log.
report_measure_failure() {
    pmu_replay_output "$3"
    case "$2" in
        2)
            test_result_record FAIL "$1: event is not supported although a PMU is present"
            ;;
        3)
            test_result_record FAIL "$1: event was not counted"
            ;;
        *)
            test_result_record FAIL "$1: perf stat failed, see $3"
            ;;
    esac
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
parse_args "$@" || test_result_finish FAIL "Invalid PMU cycle options"
trap 'test_result_finish FAIL "PMU cycle validation interrupted"' HUP INT TERM

pmu_check_prereqs
prereq_rc=$?
case "$prereq_rc" in
    0) ;;
    1) test_result_finish FAIL "$PMU_FAIL_REASON" ;;
    *) test_result_finish SKIP "$PMU_SKIP_REASON" ;;
esac

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence directory"
online_cpus="$(get_online_cpus)"
[ -n "$online_cpus" ] || test_result_finish FAIL "Cannot determine online CPUs"

# 1. Generic cycles event on each online CPU. Without taskset one unpinned run.
scale_cpu=""
if command -v taskset >/dev/null 2>&1; then
    tested=0
    for cpu in $online_cpus; do
        if [ "$MAX_CPUS" -gt 0 ] && [ "$tested" -ge "$MAX_CPUS" ]; then
            break
        fi
        if ! cpu_is_schedulable "$cpu"; then
            log_warn "CPU$cpu cannot be scheduled, not testing it"
            continue
        fi
        [ -n "$scale_cpu" ] || scale_cpu="$cpu"
        out="$OUT_DIR/cycles_cpu$cpu.csv"
        pmu_measure cycles "$out" cpu "$cpu"
        rc=$?
        tested=$((tested + 1))
        if [ "$rc" -eq 0 ] && [ "$PMU_COUNT" -gt 0 ]; then
            test_result_record PASS "cycles on CPU$cpu counted $PMU_COUNT"
        elif [ "$rc" -eq 0 ]; then
            pmu_replay_output "$out"
            test_result_record FAIL "cycles on CPU$cpu counted zero under a busy workload"
        else
            report_measure_failure "cycles on CPU$cpu" "$rc" "$out"
        fi
    done
    [ "$tested" -gt 0 ] || test_result_record FAIL "No schedulable online CPU to measure"
else
    out="$OUT_DIR/cycles_unpinned.csv"
    pmu_measure cycles "$out" cpu
    rc=$?
    if [ "$rc" -eq 0 ] && [ "$PMU_COUNT" -gt 0 ]; then
        test_result_record PASS "cycles (unpinned, taskset missing) counted $PMU_COUNT"
    elif [ "$rc" -eq 0 ]; then
        pmu_replay_output "$out"
        test_result_record FAIL "cycles (unpinned) counted zero under a busy workload"
    else
        report_measure_failure "cycles (unpinned)" "$rc" "$out"
    fi
fi

# 2. Architected cpu_cycles event addressed through each PMU instance. The
# workload is pinned to a schedulable online CPU of that PMU, so an isolated CPU
# cannot fail a PMU that has a usable one. Without taskset only a single PMU
# instance can be measured, since an unpinned run proves nothing about a
# specific instance.
pmu_total=$(pmu_list_devices | awk 'NF { n++ } END { print n+0 }')
for dev in $(pmu_list_devices); do
    if [ ! -r "$PMU_SYSFS_ROOT/$dev/events/cpu_cycles" ]; then
        test_result_record FAIL "$dev does not expose the architected cpu_cycles event"
        continue
    fi
    cpu="$(pmu_schedulable_cpu_of_device "$dev")"
    cpu_rc=$?
    if [ "$cpu_rc" -eq 2 ]; then
        if [ "$pmu_total" -gt 1 ]; then
            test_result_record SKIP "$dev cannot be pinned, taskset is missing"
            continue
        fi
        cpu=""
    elif [ "$cpu_rc" -ne 0 ]; then
        test_result_record SKIP "$dev has no schedulable online CPU to run on"
        continue
    fi
    out="$OUT_DIR/${dev}_cpu_cycles.csv"
    pmu_measure "$dev/cpu_cycles/" "$out" cpu "$cpu"
    rc=$?
    if [ "$rc" -eq 0 ] && [ "$PMU_COUNT" -gt 0 ]; then
        test_result_record PASS "$dev/cpu_cycles/ on CPU$cpu counted $PMU_COUNT"
    elif [ "$rc" -eq 0 ]; then
        pmu_replay_output "$out"
        test_result_record FAIL "$dev/cpu_cycles/ on CPU$cpu counted zero"
    else
        report_measure_failure "$dev/cpu_cycles/" "$rc" "$out"
    fi
done

# 3. Cycle count scales with work: doubling the loop must raise the count.
# Use a CPU that passed the schedulability check above, or run unpinned when
# taskset is absent, so an isolated first CPU cannot fail the PMU by itself.
if command -v taskset >/dev/null 2>&1 && [ -z "$scale_cpu" ]; then
    test_result_record SKIP "No schedulable CPU available for the scaling check"
else
    base_iters="$PMU_CPU_ITERS"
    pmu_measure cycles "$OUT_DIR/scale_1x.csv" cpu "$scale_cpu"
    rc1=$?
    c1="$PMU_COUNT"
    PMU_CPU_ITERS=$((base_iters * 2))
    pmu_measure cycles "$OUT_DIR/scale_2x.csv" cpu "$scale_cpu"
    rc2=$?
    c2="$PMU_COUNT"
    PMU_CPU_ITERS="$base_iters"
    if [ "$rc1" -eq 0 ] && [ "$rc2" -eq 0 ] && [ "$c1" -gt 0 ]; then
        if [ "$c2" -gt $((c1 + c1 / 4)) ]; then
            test_result_record PASS "cycles scale with work on CPU${scale_cpu:-any} ($c1 -> $c2 for 2x iterations)"
        else
            test_result_record FAIL "cycles did not scale with work on CPU${scale_cpu:-any} ($c1 -> $c2 for 2x iterations)"
        fi
    else
        pmu_replay_output "$OUT_DIR/scale_1x.csv"
        pmu_replay_output "$OUT_DIR/scale_2x.csv"
        test_result_record FAIL "Scaling measurements failed, see $OUT_DIR/scale_1x.csv and scale_2x.csv"
    fi
fi

test_result_finish
