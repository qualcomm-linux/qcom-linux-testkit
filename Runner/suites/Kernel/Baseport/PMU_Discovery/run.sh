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

TESTNAME="PMU_Discovery"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
LOG_FILE="$SCRIPT_DIR/$TESTNAME.log"

# Keep the console output in a suite-owned transcript from here onward. The
# re-run exits with the status of the inner run.
if [ -z "${PMU_TRANSCRIPT_ACTIVE:-}" ]; then
    pmu_reexec_with_transcript "$LOG_FILE" "$0" "$@" || true
fi

# usage
# Describe supported options. No side effects.
usage() {
    echo "Usage: $0"
}

# parse_args <arguments...>
# This suite takes no options. Return nonzero on any argument.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h)
                usage
                exit 0
                ;;
            *)
                return 1
                ;;
        esac
    done
}

# check_arch_event <pmu> <event-name> <hex-number>
# The architected PMUv3 events must be advertised with the architected number.
check_arch_event() {
    encoding="$(read_first_line "$PMU_SYSFS_ROOT/$1/events/$2")"
    if [ -z "$encoding" ]; then
        test_result_record FAIL "$1 does not advertise the architected $2 event"
    elif printf '%s\n' "$encoding" | grep -qiE "^event=0x0*$3\$"; then
        test_result_record PASS "$1 advertises $2 as $encoding"
    else
        test_result_record FAIL "$1 advertises $2 as '$encoding', expected event=0x$3"
    fi
}

test_result_init "$TESTNAME" "$RES_FILE" || exit 1
parse_args "$@" || test_result_finish FAIL "Invalid PMU discovery options"
trap 'test_result_finish FAIL "PMU discovery interrupted"' HUP INT TERM

pmu_check_prereqs
prereq_rc=$?
case "$prereq_rc" in
    0) ;;
    1) test_result_finish FAIL "$PMU_FAIL_REASON" ;;
    *) test_result_finish SKIP "$PMU_SKIP_REASON" ;;
esac

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence directory"
devices="$(pmu_list_devices)"
device_count=$(printf '%s\n' "$devices" | awk 'NF { n++ } END { print n+0 }')
log_info "Found $device_count Arm PMUv3 CPU PMU instance(s): $(printf '%s' "$devices" | tr '\n' ' ')"
test_result_record PASS "$device_count Arm PMUv3 CPU PMU instance(s) registered with perf"

covered="$OUT_DIR/covered_cpus.txt"
: >"$covered"
all_have_lists=1
for dev in $devices; do
    base="$PMU_SYSFS_ROOT/$dev"

    # Registered perf type id.
    type_id="$(read_first_line "$base/type")"
    if is_unsigned_number "$type_id"; then
        test_result_record PASS "$dev has perf type id $type_id"
    else
        test_result_record FAIL "$dev has no valid perf type id ('${type_id:-missing}')"
    fi

    # Format and events directories required to program raw/named events.
    if [ -r "$base/format/event" ]; then
        test_result_record PASS "$dev exposes format/event ($(read_first_line "$base/format/event"))"
    else
        test_result_record FAIL "$dev does not expose format/event"
    fi
    event_count=$(find "$base/events/" -type f 2>/dev/null | wc -l)
    if [ "$event_count" -gt 0 ]; then
        test_result_record PASS "$dev advertises $event_count named events"
    else
        test_result_record FAIL "$dev advertises no named events"
    fi

    # Architected events every PMUv3 implementation must provide.
    check_arch_event "$dev" cpu_cycles 11
    check_arch_event "$dev" inst_retired 08

    # CPUs served by this PMU instance.
    cpu_list="$(pmu_device_cpus "$dev")"
    if [ -n "$cpu_list" ]; then
        expand_cpu_list "$cpu_list" >>"$covered"
        test_result_record PASS "$dev serves CPUs $cpu_list"
    else
        all_have_lists=0
        log_warn "$dev reports no cpus/cpumask list"
    fi
done

# Every online CPU must be served by some PMU instance.
if [ "$all_have_lists" -eq 1 ]; then
    missing=""
    for cpu in $(get_online_cpus); do
        grep -qx "$cpu" "$covered" || missing="$missing $cpu"
    done
    if [ -z "$missing" ]; then
        test_result_record PASS "Every online CPU is served by an Arm PMUv3 PMU"
    else
        test_result_record FAIL "Online CPUs without a PMU instance:$missing"
    fi
elif [ "$device_count" -gt 1 ]; then
    # With several PMU instances an unknown CPU mask means coverage cannot be shown.
    test_result_record FAIL "CPU coverage cannot be verified, at least one of $device_count PMU instances reports no cpus/cpumask list"
else
    test_result_record SKIP "CPU coverage not verified, the single PMU instance reports no cpus/cpumask list"
fi

# perf must list the generic hardware events backed by this PMU.
perf_list="$OUT_DIR/perf_list_hw.txt"
run_with_timeout 60 perf list hw >"$perf_list" 2>&1
perf_list_rc=$?
if [ "$perf_list_rc" -ne 0 ]; then
    pmu_replay_output "$perf_list"
    test_result_record FAIL "perf list hw failed, see $perf_list"
else
    for event in cycles instructions; do
        if grep -qw "$event" "$perf_list"; then
            test_result_record PASS "perf lists the $event hardware event"
        else
            pmu_replay_output "$perf_list"
            test_result_record FAIL "perf does not list the $event hardware event, see $perf_list"
        fi
    done
fi

test_result_finish
