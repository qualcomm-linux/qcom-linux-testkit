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

# measure_event <event> <required|optional>
# Measure one cache event and record its count in $COUNTS.
# Required events FAIL when unsupported, optional events SKIP.
measure_event() {
    event="$1"
    need="$2"
    safe_name=$(printf '%s' "$event" | tr '/' '_')
    out="$OUT_DIR/$safe_name.csv"
    pmu_measure "$event" "$out" read "$FIRST_CPU"
    rc=$?
    case "$rc" in
        0)
            echo "$event $PMU_COUNT" >>"$COUNTS"
            if [ "$PMU_COUNT" -gt 0 ]; then
                test_result_record PASS "$event counted $PMU_COUNT"
            elif [ "$need" = required ]; then
                pmu_replay_output "$out"
                test_result_record FAIL "$event counted zero while reading $FIXTURE_MB MB"
            else
                test_result_record SKIP "$event counted zero, event may not apply on this CPU"
            fi
            ;;
        2|3)
            if [ "$need" = required ]; then
                pmu_replay_output "$out"
                test_result_record FAIL "$event is not supported/counted although a PMU is present"
            else
                test_result_record SKIP "$event is not supported on this platform"
            fi
            ;;
        *)
            pmu_replay_output "$out"
            test_result_record FAIL "$event perf stat failed, see $out"
            ;;
    esac
}

# count_of <event>
# Print the recorded count for an event, empty when it was not counted.
count_of() {
    awk -v ev="$1" '$1 == ev { print $2; exit }' "$COUNTS" 2>/dev/null
}

# check_miss_ratio <loads-event> <misses-event>
# Misses are a subset of accesses, so misses must not exceed loads.
check_miss_ratio() {
    loads="$(count_of "$1")"
    misses="$(count_of "$2")"
    if [ -z "$loads" ] || [ -z "$misses" ] || [ "$loads" -eq 0 ]; then
        return 0
    fi
    if [ "$misses" -le "$loads" ]; then
        test_result_record PASS "$2 ($misses) does not exceed $1 ($loads)"
    else
        test_result_record FAIL "$2 ($misses) exceeds $1 ($loads)"
    fi
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
parse_args "$@" || test_result_finish FAIL "Invalid PMU cache event options"
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "PMU cache event validation interrupted"' HUP INT TERM

pmu_check_prereqs
prereq_rc=$?
if [ "$prereq_rc" -ne 0 ]; then
    test_result_finish SKIP "$PMU_SKIP_REASON"
fi
command -v cksum >/dev/null 2>&1 || test_result_finish SKIP "cksum is not present in the image"

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence directory"
COUNTS="$OUT_DIR/counts.txt"
: >"$COUNTS"
FIRST_CPU="$(get_online_cpus | awk 'NR==1')"
[ -n "$FIRST_CPU" ] || test_result_finish FAIL "Cannot determine online CPUs"

PMU_READ_FILE="$OUT_DIR/read_fixture.bin"
pmu_make_read_file "$PMU_READ_FILE" "$FIXTURE_MB" || test_result_finish FAIL "Cannot create $FIXTURE_MB MB workload fixture"
log_info "Measuring hardware cache events pinned to CPU$FIRST_CPU"

# 1. Data cache, the baseline for any Arm PMU with cache events.
measure_event L1-dcache-loads required
measure_event L1-dcache-load-misses required
# 2. Optional cache hierarchy and translation events.
measure_event L1-icache-loads optional
measure_event L1-icache-load-misses optional
measure_event LLC-loads optional
measure_event LLC-load-misses optional
measure_event dTLB-loads optional
measure_event dTLB-load-misses optional
measure_event iTLB-loads optional
measure_event iTLB-load-misses optional
measure_event branch-loads optional
measure_event branch-load-misses optional

# 3. Relations between accesses and misses.
check_miss_ratio L1-dcache-loads L1-dcache-load-misses
check_miss_ratio L1-icache-loads L1-icache-load-misses
check_miss_ratio LLC-loads LLC-load-misses
check_miss_ratio dTLB-loads dTLB-load-misses
check_miss_ratio iTLB-loads iTLB-load-misses
check_miss_ratio branch-loads branch-load-misses

test_result_finish
