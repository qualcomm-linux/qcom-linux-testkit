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

TESTNAME="PMU_Hardware_Cache_Events"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
FIXTURE_MB="${PMU_CACHE_FIXTURE_MB:-32}"

# usage
# Describe supported options. No side effects.
usage() {
    echo "Usage: $0 [--fixture-mb N] [--timeout SECONDS]"
    echo "  --fixture-mb N    Size of the file read by the workload (default $FIXTURE_MB)"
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
            --fixture-mb)
                [ "$#" -ge 2 ] || return 1
                FIXTURE_MB="$2"
                shift 2
                ;;
            --timeout)
                [ "$#" -ge 2 ] || return 1
                PMU_PERF_TIMEOUT="$2"
                shift 2
                ;;
            *)
                return 1
                ;;
        esac
    done
    for value in "$FIXTURE_MB" "$PMU_PERF_TIMEOUT"; do
        is_unsigned_number "$value" && [ "$value" -gt 0 ] || return 1
    done
}

# cleanup
# Remove the workload fixture owned by this run.
cleanup() {
    [ -z "${PMU_READ_FILE:-}" ] || rm -f "$PMU_READ_FILE"
    return 0
}

# measure_pair <pmu> <cpu> <required|optional> <access-event> <miss-event>
# Count an access event and its miss event as one counter group in a single
# workload run, so both values cover the same interval and cache residency or
# scheduling changes between runs cannot make a healthy PMU report more misses
# than accesses. Required pairs FAIL when unsupported, optional pairs SKIP.
measure_pair() {
    mp_dev="$1"
    mp_cpu="$2"
    mp_need="$3"
    mp_acc="$4"
    mp_miss="$5"
    mp_name=$(printf '%s' "$mp_acc" | tr '/' '_')
    mp_out="$OUT_DIR/${mp_dev}_${mp_name}_pair.csv"
    mp_where="$mp_dev on CPU${mp_cpu:-any}"
    pmu_measure "{$mp_acc,$mp_miss}" "$mp_out" read "$mp_cpu"
    mp_rc=$?
    mp_a="$(pmu_event_count "$mp_out" "$mp_acc")"
    mp_m="$(pmu_event_count "$mp_out" "$mp_miss")"
    if [ "$mp_rc" -eq 1 ]; then
        pmu_replay_output "$mp_out"
        test_result_record FAIL "$mp_where: perf stat of {$mp_acc,$mp_miss} failed, see $mp_out"
        return 0
    fi
    if [ "$mp_rc" -eq 0 ] && is_unsigned_number "$mp_a" && is_unsigned_number "$mp_m"; then
        if [ "$mp_a" -gt 0 ]; then
            if [ "$mp_m" -le "$mp_a" ]; then
                test_result_record PASS "$mp_where: $mp_miss ($mp_m) does not exceed $mp_acc ($mp_a) in the same run"
            else
                pmu_replay_output "$mp_out"
                test_result_record FAIL "$mp_where: $mp_miss ($mp_m) exceeds $mp_acc ($mp_a) in the same run"
            fi
        elif [ "$mp_need" = required ]; then
            pmu_replay_output "$mp_out"
            test_result_record FAIL "$mp_where: $mp_acc counted zero while reading $FIXTURE_MB MB"
        else
            test_result_record SKIP "$mp_where: $mp_acc counted zero, event may not apply on this CPU"
        fi
        return 0
    fi
    if [ "$mp_need" = required ]; then
        pmu_replay_output "$mp_out"
        test_result_record FAIL "$mp_where: {$mp_acc,$mp_miss} is not supported/counted although a PMU is present, see $mp_out"
    else
        test_result_record SKIP "$mp_where: {$mp_acc,$mp_miss} is not available on this platform"
    fi
}

# validate_pmu <pmu-name>
# Run every access/miss pair on a schedulable online CPU served by one PMU
# instance, so heterogeneous systems are covered per PMU. Without taskset a
# multi-PMU system cannot be exercised per instance, a single PMU runs unpinned.
validate_pmu() {
    vp_dev="$1"
    vp_cpu="$(pmu_schedulable_cpu_of_device "$vp_dev")"
    vp_rc=$?
    if [ "$vp_rc" -eq 2 ]; then
        if [ "$PMU_COUNT_DEVICES" -gt 1 ]; then
            test_result_record SKIP "$vp_dev: taskset is missing, cannot pin the workload to this PMU's CPUs"
            return 0
        fi
        vp_cpu=""
    elif [ "$vp_rc" -ne 0 ]; then
        test_result_record SKIP "$vp_dev: no schedulable online CPU, cannot exercise this PMU"
        return 0
    fi
    log_info "Measuring hardware cache events for $vp_dev on CPU${vp_cpu:-any}"

    # Data cache, the baseline for any Arm PMU with cache events.
    measure_pair "$vp_dev" "$vp_cpu" required L1-dcache-loads L1-dcache-load-misses
    # Optional cache hierarchy and translation events.
    measure_pair "$vp_dev" "$vp_cpu" optional L1-icache-loads L1-icache-load-misses
    measure_pair "$vp_dev" "$vp_cpu" optional LLC-loads LLC-load-misses
    measure_pair "$vp_dev" "$vp_cpu" optional dTLB-loads dTLB-load-misses
    measure_pair "$vp_dev" "$vp_cpu" optional iTLB-loads iTLB-load-misses
    measure_pair "$vp_dev" "$vp_cpu" optional branch-loads branch-load-misses
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
parse_args "$@" || test_result_finish FAIL "Invalid PMU cache event options"
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "PMU cache event validation interrupted"' HUP INT TERM

pmu_check_prereqs
prereq_rc=$?
case "$prereq_rc" in
    0) ;;
    1) test_result_finish FAIL "$PMU_FAIL_REASON" ;;
    *) test_result_finish SKIP "$PMU_SKIP_REASON" ;;
esac
command -v cksum >/dev/null 2>&1 || test_result_finish SKIP "cksum is not present in the image"

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence directory"
[ -n "$(get_online_cpus)" ] || test_result_finish FAIL "Cannot determine online CPUs"

PMU_READ_FILE="$OUT_DIR/read_fixture.bin"
pmu_make_read_file "$PMU_READ_FILE" "$FIXTURE_MB" || test_result_finish FAIL "Cannot create $FIXTURE_MB MB workload fixture"

# Every PMU instance is exercised on its own CPUs.
PMU_COUNT_DEVICES=$(pmu_list_devices | awk 'NF { n++ } END { print n+0 }')
for dev in $(pmu_list_devices); do
    validate_pmu "$dev"
done

test_result_finish
