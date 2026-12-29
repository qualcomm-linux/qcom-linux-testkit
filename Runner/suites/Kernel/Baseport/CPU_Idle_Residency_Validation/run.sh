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
. "$TOOLS/lib_pkg_provider.sh"
TESTNAME="CPU_Idle_Residency_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

OBSERVE_SECONDS="10"
MIN_PERCENT=""

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Measure actual idle residency across online CPUs without changing idle policy.
  --seconds <value>  Read-only observation interval in seconds
  --min-percent <value>  Optional minimum scheduler idle percentage per CPU from /proc/stat
EOF
}

# parse_args <arguments>...
# Parse explicit values before accessing runtime evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$2" in
            --*)
                test_result_finish FAIL "Missing value for $1 before option=$2"
                ;;
        esac
        case "$1" in
            --seconds)
                OBSERVE_SECONDS="$2"
                ;;
            --min-percent)
                MIN_PERCENT="$2"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"

pkg_apply_runtime_dependency_policy
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat awk grep sed tr uname mkdir mktemp date; then
    test_result_finish SKIP "Required shell tools remain unavailable after permitted dependency recovery"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"


if ! printf '%s\n' "$OBSERVE_SECONDS" | grep -Eq '^[1-9][0-9]{0,3}$'; then
    test_result_finish FAIL "--seconds must be a positive decimal integer of at most four digits"
fi
if [ -n "$MIN_PERCENT" ] && ! awk -v value="$MIN_PERCENT" 'BEGIN {exit !(value ~ /^[0-9]+([.][0-9]+)?$/ && value > 0 && value <= 100)}'; then
    test_result_finish FAIL "--min-percent must be greater than zero and at most 100"
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies sleep cmp; then
    test_result_finish SKIP "Residency sampling requires sleep and cmp, unavailable after permitted dependency recovery"
fi
cpu_hotplug_log_topology
for cpu_name in $(kernel_list_all_cpus); do
    (cpu_hotplug_log_cpu_topology_one "${cpu_name#cpu}")
done
trap 'test_result_finish FAIL "CPU idle residency observation interrupted"' HUP INT TERM
scan_dmesg_errors "$OUT_DIR/kernel-before" 'cpuidle|psci|CPU[0-9]+' '' || true
kernel_idle_classify_log "$OUT_DIR/kernel-before"
KERNEL_HEALTH_BEFORE=$?
if [ "$KERNEL_HEALTH_BEFORE" -eq 2 ]; then
    test_result_record SKIP "Kernel health evidence is unavailable, continuing independent CPU idle counter validation"
elif [ "$KERNEL_HEALTH_BEFORE" -eq 1 ]; then
    test_result_record FAIL "CPU idle faults exist before observation, inspect $OUT_DIR/kernel-before"
fi
log_info "Quiet observation=$OBSERVE_SECONDS seconds, cpuidle completed time proves state activity, scheduler idle percentage comes from /proc/stat"
for phase in before after; do
    cat /sys/devices/system/cpu/online >"$OUT_DIR/$phase-online.list" ||
        test_result_finish SKIP "CPU online mask is unavailable, provide sysfs CPU topology"
    cat /proc/uptime >"$OUT_DIR/$phase-uptime.log" || test_result_finish FAIL "Cannot retain observation timing"
    if ! cat /proc/stat >"$OUT_DIR/$phase-stat.log" 2>"$OUT_DIR/$phase-stat-error.log"; then
        # This supplementary metric is required only for an explicit minimum.
        # Defer diagnostics until both snapshots so UART output cannot skew them.
        : >"$OUT_DIR/$phase-stat.log"
    fi
    kernel_cpuidle_snapshot "$OUT_DIR/$phase-states.tsv"
    snapshot_status=$?
    if [ "$snapshot_status" -eq 2 ]; then
        if [ "$phase" = after ]; then
            test_result_finish FAIL "Previously exposed CPU idle states disappeared during observation"
        fi
        test_result_finish SKIP "No cpuidle state counters on online CPUs, enable a supported idle driver"
    elif [ "$snapshot_status" -ne 0 ]; then
        test_result_finish FAIL "CPU idle counters are unreadable or malformed, inspect $OUT_DIR/$phase-states.tsv"
    fi
    if [ "$phase" = before ]; then
        sleep "$OBSERVE_SECONDS" || test_result_finish FAIL "Idle observation interval was interrupted"
    fi
done
for phase in before after; do
    log_file_with_label "CPU-idle-$phase" "$OUT_DIR/$phase-states.tsv"
    log_file_with_label "CPU-idle-$phase-timestamp" "$OUT_DIR/$phase-uptime.log"
    awk '/^cpu[0-9]+ /' "$OUT_DIR/$phase-stat.log" >"$OUT_DIR/$phase-cpu-stat.log"
    log_file_with_label "CPU-accounting-$phase" "$OUT_DIR/$phase-cpu-stat.log"
done
if ! kernel_cpu_activity_deltas "$OUT_DIR/before-stat.log" "$OUT_DIR/after-stat.log" >"$OUT_DIR/activity.tsv"; then
    test_result_record FAIL "Cannot compare retained CPU accounting, inspect $OUT_DIR"
fi
scan_dmesg_errors "$OUT_DIR/kernel-after" 'cpuidle|psci|CPU[0-9]+' '' || true
kernel_idle_classify_log "$OUT_DIR/kernel-after"
KERNEL_HEALTH_AFTER=$?
if [ "$KERNEL_HEALTH_AFTER" -eq 2 ]; then
    if [ "$KERNEL_HEALTH_BEFORE" -ne 2 ]; then
        test_result_record FAIL "Previously readable CPU idle kernel health evidence became unavailable"
    else
        test_result_record SKIP "Kernel health evidence is unavailable after observation, CPU counters are reported separately"
    fi
elif [ "$KERNEL_HEALTH_AFTER" -eq 1 ]; then
    test_result_record FAIL "CPU idle faults exist after observation, inspect $OUT_DIR/kernel-after"
fi
if ! cmp -s "$OUT_DIR/before-online.list" "$OUT_DIR/after-online.list"; then
    test_result_record SKIP "Online CPUs changed during observation, rerun without a competing hotplug workload"
    test_result_finish
fi
for cpu in $(expand_cpu_list "$(cat "$OUT_DIR/before-online.list")"); do
    if ! awk -v cpu="$cpu" '$1==cpu {found=1} END {exit !found}' "$OUT_DIR/before-states.tsv"; then
        test_result_record SKIP "CPU$cpu has no exposed cpuidle state counters, other online CPUs are still validated"
    fi
done
elapsed=$(awk 'FILENAME==ARGV[1] {start=$1; next} {printf "%.6f", $1-start}' "$OUT_DIR/before-uptime.log" "$OUT_DIR/after-uptime.log")
if ! awk -v value="$elapsed" 'BEGIN {exit !(value > 0)}'; then
    test_result_finish FAIL "Observation timing did not advance"
fi
if ! awk -v minimum="$MIN_PERCENT" -v metrics="$OUT_DIR/residency.tsv" '
    FILENAME==ARGV[1] {key=$1 "/" $2; before[key]=$0; count++; next}
    FILENAME==ARGV[3] {
        activity[$1]=$2; percent[$1]=$3; ticks[$1]=$4; total[$1]=$5; reason[$1]=$6
        next
    }
    {
        key=$1 "/" $2
        if (!(key in before) || seen[key]++) {bad=1; next}
        split(before[key], initial, " ")
        if ($3 != initial[3]) changed=1
        if ($4 < initial[4] || $5 < initial[5] || ($6 != "-" && initial[6] != "-" && $6 < initial[6])) bad=1
        if (($6 == "-") != (initial[6] == "-")) changed=1
        usage=$4-initial[4]; time=$5-initial[5]
        rejected=($6 == "-" ? "unavailable" : $6-initial[6])
        print $1, $2, "entries=" usage, "time_us=" time, "rejected=" rejected, "disabled=" $3 >metrics
        cpu[$1]=1
        if ($3 == 0) {enabled[$1]++; residency[$1]+=time}
    }
    END {
        for (key in before) if (!(key in seen)) changed=1
        if (bad) {print "FAIL counter-regression-or-duplicate-state"; exit 1}
        if (changed) {print "SKIP state-policy-or-inventory-changed"; exit 0}
        for (id in cpu) {
            if (!enabled[id]) state="SKIP"
            else if (residency[id]<=0) state=(minimum!="" ? "FAIL" : "SKIP")
            else if (activity[id]=="FAIL") state="FAIL"
            else if (minimum!="" && activity[id]!="PASS") state="SKIP"
            else if (minimum!="" && percent[id]<minimum) state="FAIL"
            else state="PASS"
            printf "%s CPU%s completed_idle_time_us=%.0f enabled_states=%d scheduler_idle_percent=%s idle_ticks=%s total_ticks=%s accounting=%s\n", \
                state,id,residency[id],enabled[id],(activity[id]=="PASS" ? percent[id] : "unavailable"), \
                ticks[id],total[id],(reason[id]!="" ? reason[id] : "unavailable")
        }
    }
' "$OUT_DIR/before-states.tsv" "$OUT_DIR/after-states.tsv" "$OUT_DIR/activity.tsv" >"$OUT_DIR/verdicts.log"; then
    test_result_record FAIL "CPU idle counters regressed or became inconsistent, inspect $OUT_DIR/residency.tsv"
fi
while read -r verdict detail; do
    test_result_record "$verdict" "$detail"
done <"$OUT_DIR/verdicts.log"
log_file_with_label CPU-idle-deltas "$OUT_DIR/residency.tsv"
log_info "Completed cpuidle episodes can cross snapshot boundaries, their time is not divided by wall time. Scheduler idle excludes iowait and does not prove a particular low-power state"
if [ "$TEST_RESULT_SKIP_COUNT" -gt 0 ] || [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
    log_info "Inspect per-CPU state and accounting evidence, use a stable quiet target for absent residency and provide readable /proc/stat for an explicit --min-percent"
fi

if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ] && [ "$TEST_RESULT_SKIP_COUNT" -gt 0 ]; then
    test_result_finish SKIP "Partial CPU idle validation, passed=$TEST_RESULT_PASS_COUNT skipped=$TEST_RESULT_SKIP_COUNT, see per-CPU and kernel-health reasons above"
fi
test_result_finish
