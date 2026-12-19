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

TESTNAME="SoC_Infra_CPU_Current_Freq_Validation"
RES_FILE="./$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

CPU_ROOT="/sys/devices/system/cpu"
REPORT_FILE="./cpu_current_freqs.log"
DIAG_DIR="./cpu_current_freq_diag"

# cpucur_log_missing_policy_evidence
# Logs why a CPU whose device-tree node declares a frequency domain has no cpufreq
# policy: every cpufreq provider node found in the device tree with its platform
# device and bound driver, then the cpufreq related kernel errors. The result is
# evidence for the log only. It changes no verdict and no state.
cpucur_log_missing_policy_evidence() {
    cme_providers=$(dt_list_compatible_nodes \
        '(^|[[:space:]])(qcom,cpufreq-(hw|epss)|arm,scmi(-smc)?)([[:space:]]|$)' regex 2>/dev/null || true)
    if [ -z "$cme_providers" ]; then
        log_info "No cpufreq provider node (cpufreq-hw, cpufreq-epss or scmi) is enabled in the device tree"
    else
        for cme_node in $cme_providers; do
            if ! cme_dev=$(find_platform_device_for_dt_node "$cme_node"); then
                log_info "cpufreq provider ${cme_node##*/}: no platform device was created for it"
                continue
            fi
            if cme_driver=$(platform_device_driver_name "$cme_dev"); then
                log_info "cpufreq provider ${cme_node##*/}: device ${cme_dev##*/} is bound to driver $cme_driver"
            else
                log_info "cpufreq provider ${cme_node##*/}: device ${cme_dev##*/} has no driver bound"
            fi
        done
    fi
    KERNEL_LOG_JOURNAL_FALLBACK=1 scan_dmesg_errors "$DIAG_DIR" \
        'cpufreq|qcom-cpufreq-hw|qcom-cpufreq-epss|scmi_core|arm-scmi|scmi-perf-domain|scmi-cpufreq' || true
}

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"

# Start from an empty report and no old diagnostics before anything can exit, so
# the result of an earlier run never stays beside this one.
rm -rf "$DIAG_DIR"
if ! printf '' >"$REPORT_FILE"; then
    test_result_finish "FAIL" "$TESTNAME FAIL: cannot create the report file $REPORT_FILE in $(pwd)"
fi

# get_online_cpus and the device-tree helpers need sed and awk as well, and a
# missing tool must not look like absent cpufreq support. The shared package
# recovery runs when the image allows it.
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat tr grep readlink sed awk; then
    printf 'SKIP: required base utilities are unavailable\n' >"$REPORT_FILE"
    log_file_with_label "CPU-CURRENT-FREQ-KHZ" "$REPORT_FILE"
    test_result_finish "SKIP" "$TESTNAME SKIP: required base utilities are unavailable"
fi

# Only online CPUs are checked: an offline CPU has no usable cpufreq state, and
# the cpufreq link of an online CPU always resolves to an active policy.
# A CPU that has a cpufreq directory is held to it: a missing or bad
# scaling_cur_freq or limit fails. A CPU without one is judged by the device tree:
# when its node declares a frequency domain, the platform expects a policy and the
# missing policy fails, so it can neither become a SKIP nor be hidden by a valid
# result from another CPU. Only a CPU the device tree gives no frequency domain,
# or no node at all, is logged and left unchecked.
online_total=0
checked=0
invalid=0
policy_missing=0
not_declared=0
online_cpus=$(get_online_cpus)

for cpu in $online_cpus; do
    is_unsigned_number "$cpu" || continue
    online_total=$((online_total + 1))

    cpufreq_dir="$CPU_ROOT/cpu$cpu/cpufreq"
    if [ ! -e "$cpufreq_dir" ]; then
        cpufreq_cpu_dt_declared "$CPU_ROOT/cpu$cpu"
        declared_rc=$?
        if [ "$declared_rc" -eq 0 ]; then
            policy_missing=$((policy_missing + 1))
            printf 'cpu%s NO_CPUFREQ_POLICY(device tree declares a frequency domain)\n' "$cpu" >>"$REPORT_FILE"
        else
            not_declared=$((not_declared + 1))
            if [ "$declared_rc" -eq 1 ]; then
                log_info "cpu$cpu: no cpufreq directory and the device tree declares no frequency domain for it, not checked"
            else
                log_info "cpu$cpu: no cpufreq directory and no device-tree node for it, not checked"
            fi
        fi
        continue
    fi

    checked=$((checked + 1))
    if ! report_line=$(cpufreq_read_current_freq "$cpu" "$cpufreq_dir"); then
        invalid=$((invalid + 1))
    fi
    printf '%s\n' "$report_line" >>"$REPORT_FILE"
done

bad=$((invalid + policy_missing))
log_info "online CPUs: total=$online_total checked=$checked invalid=$invalid policy_missing=$policy_missing not_declared=$not_declared (details: $REPORT_FILE)"

# A SKIP leaves no frequency line, so the reason goes into the report as well.
# The report is then replayed once, so the job log shows every CPU, its policy and
# its current frequency in kHz and always agrees with the retained file.
if [ "$bad" -eq 0 ] && [ "$checked" -eq 0 ]; then
    skip_reason="no online CPU has a cpufreq directory, and the device tree declares no frequency domain for them (online=$online_total not_declared=$not_declared)"
    printf 'SKIP: %s\n' "$skip_reason" >>"$REPORT_FILE"
fi
log_file_with_label "CPU-CURRENT-FREQ-KHZ" "$REPORT_FILE"

if [ "$bad" -gt 0 ]; then
    grep -E 'NO_CPUFREQ_POLICY|MISSING_ATTRIBUTE|READ_ERROR|INVALID_VALUE|INVALID_LIMITS|OUT_OF_RANGE' "$REPORT_FILE" | while IFS= read -r bad_line; do
        log_fail "Invalid current frequency: $bad_line"
    done
    if [ "$policy_missing" -gt 0 ]; then
        cpucur_log_missing_policy_evidence
    fi
    test_result_record "FAIL" "$bad of $((checked + policy_missing)) online CPUs have no valid current frequency (invalid=$invalid policy_missing=$policy_missing)"
elif [ "$checked" -eq 0 ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: $skip_reason"
else
    test_result_record "PASS" "All $checked online CPUs report a valid current frequency"
fi

test_result_finish
