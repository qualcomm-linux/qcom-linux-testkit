#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Regression cases for the CPUFreq_Validation and Freq_Scaling runners.
#
# Each case builds a fake CPU sysfs tree and a fake devicetree, then runs both
# runners against them via CPUFREQ_SYS_CPU_ROOT and CPUFREQ_DT_ROOT, with a
# taskset stub so the workload runs on any host. The runners execute from a
# temporary copy of Runner/, leaving the checkout untouched.
#
# Usage: tests/cpufreq_runners.sh [case-name...]
# Exit status: 0 when all selected cases pass, 1 otherwise.

set -u
unset ROOT_DIR TOOLS __INIT_ENV_LOADED __RUN_STDOUT_ACTIVE

TESTS_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="${TESTS_DIR%/*}"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cpufreq-runners.XXXXXX")" || exit 1
trap 'rm -rf "$WORK_DIR"' 0
trap 'exit 1' HUP INT TERM

FREQ_SCALING=suites/Kernel/DCVS/Freq_Scaling
CPUFREQ_VALIDATION=suites/Kernel/Baseport/CPUFreq_Validation

RUNNER="$WORK_DIR/Runner"
mkdir -p "$RUNNER/$FREQ_SCALING" "$RUNNER/$CPUFREQ_VALIDATION" || exit 1
cp "$REPO_DIR/Runner/init_env" "$RUNNER/" || exit 1
cp -R "$REPO_DIR/Runner/utils" "$RUNNER/" || exit 1
cp "$REPO_DIR/Runner/$FREQ_SCALING/run.sh" "$RUNNER/$FREQ_SCALING/" || exit 1
cp "$REPO_DIR/Runner/$CPUFREQ_VALIDATION/run.sh" "$RUNNER/$CPUFREQ_VALIDATION/" || exit 1

# taskset -c <cpu> <command...> stub: run the command unpinned. The pinned
# workload timer can be made to fail with FAKE_TASKSET_FAIL_SLEEP=1.
mkdir "$WORK_DIR/bin" || exit 1
cat >"$WORK_DIR/bin/taskset" <<'STUB'
#!/bin/sh
[ "${1:-}" = -c ] && shift 2
if [ "${FAKE_TASKSET_FAIL_SLEEP:-0}" = 1 ] && [ "${1:-}" = sleep ]; then
    exit 1
fi
exec "$@"
STUB
chmod +x "$WORK_DIR/bin/taskset" || exit 1

cases_run=0
cases_failed=0

# ---------- Fixture builders, acting on $CASE_DIR ----------

# dt_cpu <node-name> [<property> <value>]...
# Add a devicetree CPU node (device_type "cpu") with string-list properties,
# commas separating NUL-terminated strings. An empty value creates a boolean
# property.
dt_cpu() {
    dc_node="$CASE_DIR/dt/cpus/$1"
    shift
    mkdir -p "$dc_node" || return 1
    printf 'cpu\000' >"$dc_node/device_type"
    while [ "$#" -gt 0 ]; do
        if [ -n "${2:-}" ]; then
            printf '%s\000' "$2" | tr ',' '\000' >"$dc_node/$1"
        else
            : >"$dc_node/$1"
        fi
        shift
        [ "$#" -eq 0 ] || shift
    done
}

# sys_cpus <online-list> <cpu-index> <dt-node>...
# Create the online list and cpuN directories, linking each to its DT node as
# the kernel does with cpuN/of_node.
sys_cpus() {
    mkdir -p "$CASE_DIR/cpu/cpufreq" || return 1
    printf '%s\n' "$1" >"$CASE_DIR/cpu/online"
    shift
    while [ "$#" -ge 2 ]; do
        mkdir -p "$CASE_DIR/cpu/cpu$1" || return 1
        ln -s "$CASE_DIR/dt/cpus/$2" "$CASE_DIR/cpu/cpu$1/of_node" || return 1
        shift 2
    done
}

# policy <name> <cpus> userspace|userspace-active|governors
# Add a healthy policy. "userspace" offers discrete frequencies with
# scaling_cur_freq following scaling_setspeed, "userspace-active" also starts
# with the userspace governor and a 600000 kHz request within 300000-800000
# kHz limits, "governors" only offers alternative governors.
policy() {
    p_dir="$CASE_DIR/cpu/cpufreq/$1"
    mkdir -p "$p_dir" || return 1
    printf '%s\n' "$2" >"$p_dir/affected_cpus"
    printf '%s\n' "$2" >"$p_dir/related_cpus"
    printf 'schedutil\n' >"$p_dir/scaling_governor"
    printf '300000\n' >"$p_dir/scaling_min_freq"
    printf '1000000\n' >"$p_dir/scaling_max_freq"
    if [ "$3" = userspace ] || [ "$3" = userspace-active ]; then
        printf 'schedutil userspace performance\n' >"$p_dir/scaling_available_governors"
        printf '300000 600000 800000 1000000\n' >"$p_dir/scaling_available_frequencies"
        printf '<unsupported>\n' >"$p_dir/scaling_setspeed"
        ln -s scaling_setspeed "$p_dir/scaling_cur_freq"
        if [ "$3" = userspace-active ]; then
            printf 'userspace\n' >"$p_dir/scaling_governor"
            printf '800000\n' >"$p_dir/scaling_max_freq"
            printf '600000\n' >"$p_dir/scaling_setspeed"
        fi
    else
        printf 'schedutil performance\n' >"$p_dir/scaling_available_governors"
        printf '600000\n' >"$p_dir/scaling_cur_freq"
    fi
}

# policy_state
# Print the state each runner must restore for every fixture policy: governor,
# limits and, under the userspace governor, the requested frequency.
policy_state() {
    for ps_dir in "$CASE_DIR"/cpu/cpufreq/policy*; do
        [ -d "$ps_dir" ] || continue
        ps_governor=$(cat "$ps_dir/scaling_governor")
        printf '%s governor=%s min=%s max=%s' "${ps_dir##*/}" "$ps_governor" \
            "$(cat "$ps_dir/scaling_min_freq")" "$(cat "$ps_dir/scaling_max_freq")"
        if [ "$ps_governor" = userspace ]; then
            printf ' setspeed=%s' "$(cat "$ps_dir/scaling_setspeed")"
        fi
        printf '\n'
    done
}

# ---------- Case runner ----------

# run_case <name> <CPUFreq_Validation result> <Freq_Scaling result> <setup> [<expected output>...]
# Build the fixture with the setup function, run both runners and compare
# their result and, for FAIL results, the presence of each expected output in
# stdout. An expected output prefixed with "policy:" must also be retained in
# a per-policy validation.log. Whatever the result, each runner must restore
# the policy_state of every policy.
run_case() {
    rc_name="$1"
    rc_validation="$2"
    rc_scaling="$3"
    rc_setup="$4"
    shift 4
    if [ -n "$SELECTED" ]; then
        case " $SELECTED " in
            *" $rc_name "*)
                ;;
            *)
                return 0
                ;;
        esac
    fi
    cases_run=$((cases_run + 1))
    CASE_DIR="$WORK_DIR/cases/$rc_name"
    mkdir -p "$CASE_DIR/dt" || return 1
    if ! "$rc_setup"; then
        echo "not ok - $rc_name: fixture setup failed"
        cases_failed=$((cases_failed + 1))
        return 0
    fi
    rc_ok=1
    for rc_suite in "$CPUFREQ_VALIDATION:$rc_validation" "$FREQ_SCALING:$rc_scaling"; do
        rc_expected=${rc_suite##*:}
        rc_suite=${rc_suite%:*}
        rc_test=${rc_suite##*/}
        rc_run_dir="$CASE_DIR/run-$rc_test"
        mkdir -p "$rc_run_dir" || return 1
        rm -f "$RUNNER/$rc_suite/$rc_test.res"
        rc_state=$(policy_state)
        (
            cd "$rc_run_dir" || exit 1
            PATH="$WORK_DIR/bin:$PATH" RUN_STDOUT_ENABLE=0 \
                CPUFREQ_SYS_CPU_ROOT="$CASE_DIR/cpu" CPUFREQ_DT_ROOT="$CASE_DIR/dt" \
                FAKE_TASKSET_FAIL_SLEEP="$FAKE_TASKSET_FAIL_SLEEP" \
                sh "$RUNNER/$rc_suite/run.sh"
        ) >"$rc_run_dir/stdout.log" 2>&1
        rc_restored=$(policy_state)
        if [ "$rc_restored" != "$rc_state" ]; then
            echo "not ok - $rc_name: $rc_test did not restore the original policy state"
            printf '%s\n' "$rc_state" | sed 's/^/#   before: /'
            printf '%s\n' "$rc_restored" | sed 's/^/#   after:  /'
            rc_ok=0
        fi
        rc_result=$(cat "$RUNNER/$rc_suite/$rc_test.res" 2>/dev/null)
        if [ "$rc_result" != "$rc_test $rc_expected" ]; then
            echo "not ok - $rc_name: $rc_test reported '${rc_result:-no result}', expected $rc_expected"
            sed 's/^/#   /' "$rc_run_dir/stdout.log"
            rc_ok=0
            continue
        fi
        [ "$rc_expected" = FAIL ] || continue
        for rc_pattern in "$@"; do
            rc_in_policy_log=0
            case "$rc_pattern" in
                policy:*)
                    rc_pattern=${rc_pattern#policy:}
                    rc_in_policy_log=1
                    ;;
            esac
            if ! grep -qF -- "$rc_pattern" "$rc_run_dir/stdout.log"; then
                echo "not ok - $rc_name: $rc_test stdout lacks '$rc_pattern'"
                sed 's/^/#   /' "$rc_run_dir/stdout.log"
                rc_ok=0
                continue
            fi
            [ "$rc_in_policy_log" = 1 ] || continue
            for rc_log in "$rc_run_dir"/results/*/run-*/policy*/validation.log; do
                [ -f "$rc_log" ] || continue
                grep -qF -- "$rc_pattern" "$rc_log" && continue 2
            done
            echo "not ok - $rc_name: $rc_test validation.log lacks '$rc_pattern'"
            rc_ok=0
        done
    done
    if [ "$rc_ok" = 1 ]; then
        echo "ok - $rc_name"
    else
        cases_failed=$((cases_failed + 1))
    fi
}

# ---------- Cases ----------

# Registered policies.
setup_healthy_userspace() {
    dt_cpu cpu@0 operating-points-v2 && dt_cpu cpu@100 operating-points-v2 &&
        sys_cpus 0-1 0 cpu@0 1 cpu@100 && policy policy0 "0 1" userspace
}
setup_healthy_userspace_active() {
    dt_cpu cpu@0 operating-points-v2 && sys_cpus 0 0 cpu@0 && policy policy0 0 userspace-active
}
setup_healthy_governors() {
    dt_cpu cpu@0 qcom,freq-domain && sys_cpus 0 0 cpu@0 && policy policy0 0 governors
}
setup_all_skipped() {
    # The only policy has no online CPU.
    dt_cpu cpu@0 && dt_cpu cpu@100 operating-points-v2 &&
        sys_cpus 0 0 cpu@0 1 cpu@100 && policy policy1 1 userspace
}

# No registered policy.
setup_no_policy_opp_v2() { dt_cpu cpu@0 operating-points-v2 && sys_cpus 0 0 cpu@0; }
setup_no_policy_opp_v1() { dt_cpu cpu@0 operating-points && sys_cpus 0 0 cpu@0; }
setup_no_policy_freq_domain() { dt_cpu cpu@0 qcom,freq-domain && sys_cpus 0 0 cpu@0; }
setup_no_policy_perf_domains() { dt_cpu cpu@0 performance-domains && sys_cpus 0 0 cpu@0; }
setup_no_policy_perf_power_domain() {
    dt_cpu cpu@0 power-domains "" power-domain-names "psci,perf" && sys_cpus 0 0 cpu@0
}
setup_no_policy_no_dt() { sys_cpus 0 && rm -rf "$CASE_DIR/dt"; }
setup_no_policy_no_dvfs() {
    dt_cpu cpu@0 power-domain-names "psci" && sys_cpus 0 0 cpu@0
}
setup_no_policy_failed_cpus() {
    dt_cpu cpu@0 && dt_cpu cpu@100 operating-points-v2 "" status fail &&
        dt_cpu cpu@200 power-domain-names "psci,perf" status fail-sss && sys_cpus 0 0 cpu@0
}
setup_no_policy_numbered_nodes() {
    dt_cpu cpu0@0 && dt_cpu cpu1@100 power-domain-names "psci,perf" && sys_cpus 0-1 0 cpu0@0 1 cpu1@100
}
setup_no_policy_disabled_cpu() {
    dt_cpu cpu@0 && dt_cpu cpu@100 operating-points-v2 "" status disabled && sys_cpus 0 0 cpu@0
}

# Failing policy operations.
setup_readback_mismatch() {
    setup_healthy_userspace || return 1
    rm "$CASE_DIR/cpu/cpufreq/policy0/scaling_setspeed" "$CASE_DIR/cpu/cpufreq/policy0/scaling_cur_freq" &&
        ln -s /dev/null "$CASE_DIR/cpu/cpufreq/policy0/scaling_setspeed" &&
        printf '300000\n' >"$CASE_DIR/cpu/cpufreq/policy0/scaling_cur_freq"
}
setup_write_rejected() {
    setup_healthy_userspace || return 1
    rm "$CASE_DIR/cpu/cpufreq/policy0/scaling_setspeed" &&
        ln -s /dev/full "$CASE_DIR/cpu/cpufreq/policy0/scaling_setspeed"
}
setup_userspace_active_failure() {
    # The 600000 kHz request is not observed, the original 800000 kHz request
    # must be restored.
    setup_healthy_userspace_active || return 1
    printf '800000\n' >"$CASE_DIR/cpu/cpufreq/policy0/scaling_setspeed" &&
        rm "$CASE_DIR/cpu/cpufreq/policy0/scaling_cur_freq" &&
        printf '300000\n' >"$CASE_DIR/cpu/cpufreq/policy0/scaling_cur_freq"
}
setup_frequency_not_observed() {
    setup_healthy_userspace || return 1
    rm "$CASE_DIR/cpu/cpufreq/policy0/scaling_cur_freq" &&
        printf '300000\n' >"$CASE_DIR/cpu/cpufreq/policy0/scaling_cur_freq"
}

SELECTED="$*"
FAKE_TASKSET_FAIL_SLEEP=0

run_case healthy_userspace PASS PASS setup_healthy_userspace
run_case healthy_userspace_active PASS PASS setup_healthy_userspace_active
run_case healthy_governors PASS PASS setup_healthy_governors
run_case all_skipped SKIP SKIP setup_all_skipped

run_case no_policy_opp_v2 FAIL FAIL setup_no_policy_opp_v2 \
    "No CPUFreq policy registered, but devicetree cpu@0 declares DVFS (operating-points-v2)"
run_case no_policy_opp_v1 FAIL FAIL setup_no_policy_opp_v1 \
    "devicetree cpu@0 declares DVFS (operating-points)"
run_case no_policy_freq_domain FAIL FAIL setup_no_policy_freq_domain \
    "devicetree cpu@0 declares DVFS (qcom,freq-domain)"
run_case no_policy_perf_domains FAIL FAIL setup_no_policy_perf_domains \
    "devicetree cpu@0 declares DVFS (performance-domains)"
run_case no_policy_perf_power_domain FAIL FAIL setup_no_policy_perf_power_domain \
    "devicetree cpu@0 declares DVFS (power-domain-names perf)"
run_case no_policy_no_dt SKIP SKIP setup_no_policy_no_dt
run_case no_policy_no_dvfs SKIP SKIP setup_no_policy_no_dvfs
run_case no_policy_failed_cpus SKIP SKIP setup_no_policy_failed_cpus
run_case no_policy_numbered_nodes FAIL FAIL setup_no_policy_numbered_nodes \
    "devicetree cpu1@100 declares DVFS (power-domain-names perf)"
run_case no_policy_disabled_cpu FAIL FAIL setup_no_policy_disabled_cpu \
    "devicetree cpu@100 declares DVFS (operating-points-v2)"

run_case readback_mismatch FAIL FAIL setup_readback_mismatch
if [ -c /dev/full ]; then
    run_case write_rejected FAIL FAIL setup_write_rejected
fi
run_case frequency_not_observed FAIL FAIL setup_frequency_not_observed \
    "policy:requested_kHz=600000 observed_kHz=300000"
run_case userspace_active_failure FAIL FAIL setup_userspace_active_failure \
    "policy:requested_kHz=600000 observed_kHz=300000"
FAKE_TASKSET_FAIL_SLEEP=1
run_case workload_failed PASS FAIL setup_healthy_userspace

echo "$((cases_run - cases_failed))/$cases_run cases passed"
[ "$cases_failed" -eq 0 ]
