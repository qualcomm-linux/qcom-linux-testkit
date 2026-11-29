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

# check_group_relation <name> <required|optional> <event> <event>
# Count two events as one counter group in one run on the current PMU's CPU and
# check their relation from that shared interval. Supported relations:
#   cycles + instructions: instructions must not exceed cycles * MAX_IPC. This
#       is an upper-bound plausibility check, not a measured IPC.
#   branches + branch-misses: misses must not exceed branches.
#   cycles + stalled-cycles-*: stalls must not exceed cycles.
check_group_relation() {
    cgr_name="$1"
    cgr_need="$2"
    cgr_a="$3"
    cgr_b="$4"
    cgr_out="$OUT_DIR/${PMU_DEV}_group_$cgr_name.csv"
    pmu_measure "{$cgr_a,$cgr_b}" "$cgr_out" cpu "$FIRST_CPU"
    cgr_rc=$?
    cgr_va="$(pmu_event_count "$cgr_out" "$cgr_a")"
    cgr_vb="$(pmu_event_count "$cgr_out" "$cgr_b")"
    if [ "$cgr_rc" -ne 0 ] || ! is_unsigned_number "$cgr_va" || ! is_unsigned_number "$cgr_vb" || [ "$cgr_va" -le 0 ]; then
        if [ "$cgr_need" = required ]; then
            pmu_replay_output "$cgr_out"
            test_result_record FAIL "$PMU_DEV: counter group {$cgr_a,$cgr_b} was not counted, see $cgr_out"
        else
            log_info "$PMU_DEV: group {$cgr_a,$cgr_b} not counted, relation not checked"
        fi
        return 0
    fi
    if [ "$cgr_need" = required ]; then
        test_result_record PASS "$PMU_DEV: $cgr_a and $cgr_b were scheduled together as one group"
    fi
    case "$cgr_name" in
        cycles_instructions)
            # Here cgr_a is cycles and cgr_b is instructions.
            if [ "$cgr_vb" -le $((cgr_va * MAX_IPC)) ]; then
                test_result_record PASS "$PMU_DEV: instructions ($cgr_vb) within $MAX_IPC x cycles ($cgr_va) in the same run"
            else
                test_result_record FAIL "$PMU_DEV: instructions ($cgr_vb) exceed $MAX_IPC x cycles ($cgr_va) in the same run"
            fi
            ;;
        branches_misses)
            if [ "$cgr_vb" -le "$cgr_va" ]; then
                test_result_record PASS "$PMU_DEV: branch-misses ($cgr_vb) do not exceed branches ($cgr_va) in the same run"
            else
                test_result_record FAIL "$PMU_DEV: branch-misses ($cgr_vb) exceed branches ($cgr_va) in the same run"
            fi
            ;;
        *)
            if [ "$cgr_vb" -le "$cgr_va" ]; then
                test_result_record PASS "$PMU_DEV: $cgr_b ($cgr_vb) does not exceed $cgr_a ($cgr_va) in the same run"
            else
                test_result_record FAIL "$PMU_DEV: $cgr_b ($cgr_vb) exceeds $cgr_a ($cgr_va) in the same run"
            fi
            ;;
    esac
}

# validate_pmu <pmu-name>
# Run every event and consistency check on a schedulable online CPU served by one
# PMU instance, so heterogeneous systems are covered per PMU.
validate_pmu() {
    PMU_DEV="$1"
    # Measurements must really run on this PMU's CPUs, so pick a schedulable
    # online CPU of this PMU. Without taskset a multi-PMU system cannot be
    # exercised per instance, a single PMU may run unpinned.
    FIRST_CPU="$(pmu_schedulable_cpu_of_device "$PMU_DEV")"
    cpu_rc=$?
    if [ "$cpu_rc" -eq 2 ]; then
        if [ "$PMU_COUNT_DEVICES" -gt 1 ]; then
            test_result_record SKIP "$PMU_DEV: taskset is missing, cannot pin the workload to this PMU's CPUs"
            return 0
        fi
        FIRST_CPU=""
    elif [ "$cpu_rc" -ne 0 ]; then
        test_result_record SKIP "$PMU_DEV: no schedulable online CPU, cannot exercise this PMU"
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

    # 2. Cross-event sanity relations. Every pair is counted as one counter
    # group in a single workload run, so both values cover the same interval and
    # a later run with more stalls cannot make a healthy PMU fail. Required
    # relations FAIL when the group cannot be counted, optional ones are only
    # logged because the individual events were already reported above.
    check_group_relation cycles_instructions required cycles instructions
    check_group_relation branches_misses optional branches branch-misses
    check_group_relation cycles_stall_frontend optional cycles stalled-cycles-frontend
    check_group_relation cycles_stall_backend optional cycles stalled-cycles-backend
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
parse_args "$@" || test_result_finish FAIL "Invalid PMU hardware event options"
trap 'test_result_finish FAIL "PMU hardware event validation interrupted"' HUP INT TERM

pmu_check_prereqs
prereq_rc=$?
case "$prereq_rc" in
    0) ;;
    1) test_result_finish FAIL "$PMU_FAIL_REASON" ;;
    *) test_result_finish SKIP "$PMU_SKIP_REASON" ;;
esac

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence directory"
[ -n "$(get_online_cpus)" ] || test_result_finish FAIL "Cannot determine online CPUs"

PMU_COUNT_DEVICES=$(pmu_list_devices | awk 'NF { n++ } END { print n+0 }')
for dev in $(pmu_list_devices); do
    validate_pmu "$dev"
done

test_result_finish
