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

TESTNAME="PMU_Hardware_Events"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
MAX_IPC="${PMU_MAX_IPC:-16}"

# usage
# Describe supported options. No side effects.
usage() {
    echo "Usage: $0 [--max-ipc N] [--iterations N] [--timeout SECONDS]"
    echo "  --max-ipc N       Upper bound for instructions/cycles (default $MAX_IPC)"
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
            --max-ipc)
                [ "$#" -ge 2 ] || return 1
                MAX_IPC="$2"
                shift 2
                ;;
            --iterations)
                [ "$#" -ge 2 ] || return 1
                PMU_CPU_ITERS="$2"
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
    for value in "$MAX_IPC" "$PMU_CPU_ITERS" "$PMU_PERF_TIMEOUT"; do
        is_unsigned_number "$value" && [ "$value" -gt 0 ] || return 1
    done
}

# measure_event <event> <required|optional>
# Measure one hardware event on the current PMU's CPU and record its count in
# $COUNTS. Required events FAIL when unsupported, optional events SKIP. Perf
# output is replayed for failures so the real error reaches the console.
measure_event() {
    event="$1"
    need="$2"
    out="$OUT_DIR/${PMU_DEV}_$event.csv"
    pmu_measure "$event" "$out" cpu "$FIRST_CPU"
    rc=$?
    case "$rc" in
        0)
            echo "$event $PMU_COUNT" >>"$COUNTS"
            if [ "$PMU_COUNT" -gt 0 ]; then
                test_result_record PASS "$PMU_DEV: $event counted $PMU_COUNT on CPU$FIRST_CPU"
            elif [ "$need" = required ]; then
                pmu_replay_output "$out"
                test_result_record FAIL "$PMU_DEV: $event counted zero under a busy workload on CPU$FIRST_CPU"
            else
                test_result_record SKIP "$PMU_DEV: $event counted zero, event may not apply on this CPU"
            fi
            ;;
        2|3)
            if [ "$need" = required ]; then
                pmu_replay_output "$out"
                test_result_record FAIL "$PMU_DEV: $event is not supported/counted although a PMU is present"
            else
                test_result_record SKIP "$PMU_DEV: $event is not supported on this platform"
            fi
            ;;
        *)
            pmu_replay_output "$out"
            test_result_record FAIL "$PMU_DEV: $event perf stat failed, see $out"
            ;;
    esac
}

# count_of <event>
# Print the recorded count for an event, empty when it was not counted.
count_of() {
    awk -v ev="$1" '$1 == ev { print $2; exit }' "$COUNTS" 2>/dev/null
}

# validate_pmu <pmu-name>
# Run every event and consistency check on the first online CPU served by one
# PMU instance, so heterogeneous systems are covered per PMU.
validate_pmu() {
    PMU_DEV="$1"
    FIRST_CPU="$(pmu_first_cpu_of_device "$PMU_DEV")"
    if [ -z "$FIRST_CPU" ]; then
        test_result_record SKIP "$PMU_DEV has no online CPU to run on"
        return 0
    fi
    # Measurements must really run on this PMU's CPUs. Without taskset or with
    # an unschedulable CPU a multi-PMU system cannot be exercised per instance.
    if ! command -v taskset >/dev/null 2>&1; then
        if [ "$PMU_COUNT_DEVICES" -gt 1 ]; then
            test_result_record SKIP "$PMU_DEV: taskset is missing, cannot pin the workload to this PMU's CPUs"
            return 0
        fi
        FIRST_CPU=""
    elif ! cpu_is_schedulable "$FIRST_CPU"; then
        test_result_record SKIP "$PMU_DEV: CPU$FIRST_CPU cannot be scheduled, cannot exercise this PMU"
        return 0
    fi
    COUNTS="$OUT_DIR/counts_$PMU_DEV.txt"
    : >"$COUNTS"
    log_info "Measuring generic hardware events for $PMU_DEV on CPU${FIRST_CPU:-any}"

    # 1. Individual generic hardware events.
    measure_event cycles required
    measure_event instructions required
    measure_event branches optional
    measure_event branch-misses optional
    measure_event bus-cycles optional
    measure_event stalled-cycles-frontend optional
    measure_event stalled-cycles-backend optional

    # 2. Cross-event sanity relations.
    cycles="$(count_of cycles)"
    instructions="$(count_of instructions)"
    branches="$(count_of branches)"
    branch_misses="$(count_of branch-misses)"

    if [ -n "$cycles" ] && [ -n "$instructions" ] && [ "$cycles" -gt 0 ] && [ "$instructions" -gt 0 ]; then
        if [ "$instructions" -le $((cycles * MAX_IPC)) ]; then
            test_result_record PASS "$PMU_DEV: instructions/cycles is plausible (instructions=$instructions cycles=$cycles, max IPC $MAX_IPC)"
        else
            test_result_record FAIL "$PMU_DEV: instructions/cycles exceeds $MAX_IPC (instructions=$instructions cycles=$cycles)"
        fi
    fi

    if [ -n "$branches" ] && [ -n "$branch_misses" ] && [ "$branches" -gt 0 ]; then
        if [ "$branch_misses" -le "$branches" ]; then
            test_result_record PASS "$PMU_DEV: branch-misses ($branch_misses) do not exceed branches ($branches)"
        else
            test_result_record FAIL "$PMU_DEV: branch-misses ($branch_misses) exceed branches ($branches)"
        fi
    fi

    for stall in stalled-cycles-frontend stalled-cycles-backend; do
        stall_count="$(count_of "$stall")"
        if [ -n "$stall_count" ] && [ -n "$cycles" ] && [ "$cycles" -gt 0 ]; then
            if [ "$stall_count" -le "$cycles" ]; then
                test_result_record PASS "$PMU_DEV: $stall ($stall_count) does not exceed cycles ($cycles)"
            else
                test_result_record FAIL "$PMU_DEV: $stall ($stall_count) exceeds cycles ($cycles)"
            fi
        fi
    done

    # 3. Group scheduling: cycles and instructions together on one counter group.
    group_out="$OUT_DIR/${PMU_DEV}_group_cycles_instructions.csv"
    pmu_measure "{cycles,instructions}" "$group_out" cpu "$FIRST_CPU"
    group_rc=$?
    group_count="$(awk -F, '/^#/ {next} $1 ~ /^[0-9]+$/ && $1 > 0 { n++ } END { print n+0 }' "$group_out" 2>/dev/null)"
    if [ "$group_rc" -eq 0 ] && [ "$group_count" -ge 2 ]; then
        test_result_record PASS "$PMU_DEV: cycles and instructions were scheduled together as one group"
    else
        pmu_replay_output "$group_out"
        test_result_record FAIL "$PMU_DEV: counter group {cycles,instructions} was not counted, see $group_out"
    fi
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
parse_args "$@" || test_result_finish FAIL "Invalid PMU hardware event options"
trap 'test_result_finish FAIL "PMU hardware event validation interrupted"' HUP INT TERM

pmu_check_prereqs
prereq_rc=$?
if [ "$prereq_rc" -ne 0 ]; then
    test_result_finish SKIP "$PMU_SKIP_REASON"
fi

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence directory"
[ -n "$(get_online_cpus)" ] || test_result_finish FAIL "Cannot determine online CPUs"

PMU_COUNT_DEVICES=$(pmu_list_devices | awk 'NF { n++ } END { print n+0 }')
for dev in $(pmu_list_devices); do
    validate_pmu "$dev"
done

test_result_finish