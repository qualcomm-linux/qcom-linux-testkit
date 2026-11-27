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
INVALID_FILE="./cpu_current_freq_invalid.log"
DIAG_DIR="./cpu_current_freq_diag"

# One sample reads every online CPU once. More samples repeat the read, to catch a
# value that is zero or out of range only now and then. Both numbers are bounded
# so the run time stays under about two minutes.
SAMPLES="${SAMPLES:-1}"
SAMPLE_INTERVAL="${SAMPLE_INTERVAL:-1}"
MAX_SAMPLES=20
MAX_SAMPLE_INTERVAL=5

# usage
# Print the supported invocation. Nothing is read or changed.
usage() {
    echo "Usage: $0 [--samples N] [--interval SECONDS] [--help]"
    echo "  --samples N       read every online CPU N times (default 1, at most $MAX_SAMPLES)"
    echo "  --interval SECS   seconds between two samples (default 1, 0 to $MAX_SAMPLE_INTERVAL)"
}

# parse_args <arguments...>
# Read the named options. An unknown option or a missing value is a FAIL, so a
# mistyped job parameter never turns into a quiet default.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --help|-h)
                usage
                exit 0
                ;;
            --samples)
                if [ "$#" -lt 2 ]; then
                    test_result_finish "FAIL" "$TESTNAME FAIL: --samples needs a value"
                fi
                SAMPLES=$2
                shift
                ;;
            --interval)
                if [ "$#" -lt 2 ]; then
                    test_result_finish "FAIL" "$TESTNAME FAIL: --interval needs a value"
                fi
                SAMPLE_INTERVAL=$2
                shift
                ;;
            *)
                test_result_finish "FAIL" "$TESTNAME FAIL: unsupported option: $1"
                ;;
        esac
        shift
    done
}

# cpucur_in_range <value> <min> <max>
# Succeed when the value is a plain unsigned number within min..max. The length
# check keeps a very long number out of the shell's integer comparison.
cpucur_in_range() {
    is_unsigned_number "$1" && [ "${#1}" -le 6 ] && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}

parse_args "$@"
if ! cpucur_in_range "$SAMPLES" 1 "$MAX_SAMPLES"; then
    test_result_finish "FAIL" "$TESTNAME FAIL: SAMPLES must be a whole number from 1 to $MAX_SAMPLES, got '$SAMPLES'"
fi
if ! cpucur_in_range "$SAMPLE_INTERVAL" 0 "$MAX_SAMPLE_INTERVAL"; then
    test_result_finish "FAIL" "$TESTNAME FAIL: SAMPLE_INTERVAL must be a whole number of seconds from 0 to $MAX_SAMPLE_INTERVAL, got '$SAMPLE_INTERVAL'"
fi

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
rm -rf "$DIAG_DIR" "$INVALID_FILE"
if ! printf '' >"$REPORT_FILE"; then
    test_result_finish "FAIL" "$TESTNAME FAIL: cannot create the report file $REPORT_FILE in $(pwd)"
fi

# get_online_cpus and the device-tree helpers need sed and awk as well, and a
# missing tool must not look like absent cpufreq support. sleep is needed only
# between samples. The shared package recovery runs when the image allows it.
deps="cat tr grep readlink sed awk"
if [ "$SAMPLES" -gt 1 ]; then
    deps="$deps sleep"
fi
# shellcheck disable=SC2086
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies $deps; then
    printf 'SKIP: required base utilities are unavailable\n' >"$REPORT_FILE"
    log_file_with_label_escaped "CPU-CURRENT-FREQ-KHZ" "$REPORT_FILE"
    test_result_finish "SKIP" "$TESTNAME SKIP: required base utilities are unavailable"
fi

online_total=0
checked=0
invalid=0
policy_missing=0
not_declared=0
provider_disabled=0
dt_cache=""

# cpucur_dt_judge <cpu-number>
# Ask the shared cpufreq_dt_expected_cpu about the device-tree node of one CPU and
# leave its output in dt_cpu and its return code in declared_rc. The answer cannot
# change while the test runs, and following a phandle to its provider takes about a
# second on a real tree, so each CPU is asked once and the answer is reused by the
# later samples.
cpucur_dt_judge() {
    cdj_hit=$(printf '%s' "$dt_cache" | grep -m 1 "^$1|")
    if [ -n "$cdj_hit" ]; then
        declared_rc=${cdj_hit#*|}
        declared_rc=${declared_rc%%|*}
        dt_cpu=${cdj_hit#*|*|}
        return 0
    fi
    dt_cpu=$(cpufreq_dt_expected_cpu "$CPU_ROOT/cpu$1")
    declared_rc=$?
    dt_cache="$dt_cache$1|$declared_rc|$dt_cpu
"
}

# cpucur_sample_pass <sample-number>
# One pass over the online CPUs, adding its lines to the report and its counts to
# the totals above. Only online CPUs are checked: an offline CPU has no usable
# cpufreq state, and the cpufreq link of an online CPU always resolves to an
# active policy. A CPU that has a cpufreq directory is held to it: a missing or
# bad scaling_cur_freq or limit fails. A CPU without one is judged by the device
# tree, through the shared cpufreq_dt_expected_cpu: when its node declares a
# frequency domain the platform expects a policy and the missing policy fails, so
# it can neither become a SKIP nor be hidden by a valid result from another CPU.
# Only a CPU the device tree gives no frequency domain, whose domain provider the
# tree itself disables, or that has no node at all, is logged and left unchecked.
# The list of online CPUs is read again on every pass, because a CPU can go
# offline between two samples.
# Returns: 0 the pass ran, 1 the online CPU list could not be read or holds no CPU.
cpucur_sample_pass() {
    csp_sample=$1
    csp_tag=""
    if [ "$SAMPLES" -gt 1 ]; then
        csp_tag="sample$csp_sample "
    fi

    if ! csp_cpus=$(get_online_cpus) || [ -z "$csp_cpus" ]; then
        printf '%sERROR: the list of online CPUs cannot be read\n' "$csp_tag" >>"$REPORT_FILE"
        return 1
    fi

    csp_valid=0
    for cpu in $csp_cpus; do
        is_unsigned_number "$cpu" || continue
        csp_valid=$((csp_valid + 1))

        cpufreq_dir="$CPU_ROOT/cpu$cpu/cpufreq"
        if [ ! -e "$cpufreq_dir" ]; then
            cpucur_dt_judge "$cpu"
            case "$declared_rc" in
                0)
                    policy_missing=$((policy_missing + 1))
                    printf '%scpu%s NO_CPUFREQ_POLICY(device tree declares %s)\n' "$csp_tag" "$cpu" "${dt_cpu#* }" >>"$REPORT_FILE"
                    ;;
                3)
                    provider_disabled=$((provider_disabled + 1))
                    [ "$csp_sample" -gt 1 ] || log_info "cpu$cpu: no cpufreq directory, and the device tree declares ${dt_cpu#* } but disables the provider, not checked"
                    ;;
                1)
                    not_declared=$((not_declared + 1))
                    [ "$csp_sample" -gt 1 ] || log_info "cpu$cpu: no cpufreq directory and the device tree declares no frequency domain for it, not checked"
                    ;;
                *)
                    not_declared=$((not_declared + 1))
                    [ "$csp_sample" -gt 1 ] || log_info "cpu$cpu: no cpufreq directory and no device-tree node for it, not checked"
                    ;;
            esac
            continue
        fi

        checked=$((checked + 1))
        if ! report_line=$(cpufreq_read_current_freq "$cpu" "$cpufreq_dir"); then
            invalid=$((invalid + 1))
        fi
        printf '%s%s\n' "$csp_tag" "$report_line" >>"$REPORT_FILE"
    done

    if [ "$csp_valid" -eq 0 ]; then
        printf '%sERROR: the list of online CPUs holds no CPU number: %s\n' "$csp_tag" "$csp_cpus" >>"$REPORT_FILE"
        return 1
    fi
    if [ "$csp_sample" -eq 1 ]; then
        online_total=$csp_valid
    fi
    return 0
}

sample=1
cpu_list_ok=1
while [ "$sample" -le "$SAMPLES" ]; do
    if ! cpucur_sample_pass "$sample"; then
        cpu_list_ok=0
        break
    fi
    if [ "$sample" -lt "$SAMPLES" ]; then
        sleep "$SAMPLE_INTERVAL"
    fi
    sample=$((sample + 1))
done

# Without a CPU list there is nothing to judge, and that is not "no cpufreq":
# one CPU is always online to run this script, so an empty or unreadable list is a
# fault of the system under test and fails.
if [ "$cpu_list_ok" -eq 0 ]; then
    log_file_with_label_escaped "CPU-CURRENT-FREQ-KHZ" "$REPORT_FILE"
    test_result_finish "FAIL" "$TESTNAME FAIL: the list of online CPUs cannot be read or is empty (sample $sample of $SAMPLES)"
fi

bad=$((invalid + policy_missing))
log_info "online CPUs: total=$online_total samples=$SAMPLES readings: checked=$checked invalid=$invalid policy_missing=$policy_missing not_declared=$not_declared provider_disabled=$provider_disabled (details: $REPORT_FILE)"

# A SKIP leaves no frequency line, so the reason goes into the report as well.
# The report is then replayed once, so the job log shows every CPU, its policy and
# its current frequency in kHz and always agrees with the retained file. It is
# replayed escaped, so a value read from the system can never form a LAVA signal.
if [ "$bad" -eq 0 ] && [ "$checked" -eq 0 ]; then
    skip_reason="no online CPU has a cpufreq directory, and the device tree declares no usable frequency domain for them (online=$online_total not_declared=$not_declared provider_disabled=$provider_disabled)"
    printf 'SKIP: %s\n' "$skip_reason" >>"$REPORT_FILE"
fi
log_file_with_label_escaped "CPU-CURRENT-FREQ-KHZ" "$REPORT_FILE"

if [ "$bad" -gt 0 ]; then
    # The bad readings again on their own, so a failed job log names them. They
    # go through the escaping replay as well, because they hold system text.
    grep -E 'NO_CPUFREQ_POLICY|MISSING_ATTRIBUTE|READ_ERROR|INVALID_VALUE|INVALID_LIMITS|OUT_OF_RANGE' "$REPORT_FILE" >"$INVALID_FILE" || true
    log_file_with_label_escaped "CPU-CURRENT-FREQ-INVALID" "$INVALID_FILE"
    if [ "$policy_missing" -gt 0 ]; then
        cpucur_log_missing_policy_evidence
    fi
    test_result_record "FAIL" "$bad of $((checked + policy_missing)) CPU readings over $SAMPLES sample(s) have no valid current frequency (invalid=$invalid policy_missing=$policy_missing)"
elif [ "$checked" -eq 0 ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: $skip_reason"
else
    test_result_record "PASS" "All $checked CPU readings over $SAMPLES sample(s) report a valid current frequency"
fi

test_result_finish
