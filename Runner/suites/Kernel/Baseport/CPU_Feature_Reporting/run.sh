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
. "$TOOLS/lib_kernel_hardening.sh"

TESTNAME="CPU_Feature_Reporting"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

TEST_RUN_TIMEOUT="60"
CPU_REPORT_EXPECTED=""

# usage
# Describe the kernel reporting assertions.
usage() {
    cat <<EOF
Usage: $0 [options]
Validate the Arm64 kernel-reported CPU features in /proc/cpuinfo and CPU
affinity with image-provided shell tools.
  --timeout <seconds> (default: 60, bounds each affinity and diagnostic command)
  --expect <list> (default: unset, present:flag or absent:flag with /proc/cpuinfo names)
EOF
}

# parse_args <arguments>...
# Reject malformed or contradictory feature expectations before collecting evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_record FAIL "Missing value for $1"
            test_result_finish
        fi
        case "$2" in
            --*)
                test_result_record FAIL "Missing value for $1 before option=$2"
                test_result_finish
                ;;
        esac
        case "$1" in
            --timeout)
                TEST_RUN_TIMEOUT="$2"
                ;;
            --expect)
                CPU_REPORT_EXPECTED="$2"
                ;;
            *)
                test_result_record FAIL "Unknown option: $1"
                test_result_finish
                ;;
        esac
        shift 2
    done
    if ! is_decimal_in_range "$TEST_RUN_TIMEOUT" 1 600; then
        test_result_record FAIL "Invalid --timeout=$TEST_RUN_TIMEOUT, use 1 through 600 seconds"
        test_result_finish
    fi
    if [ -n "$CPU_REPORT_EXPECTED" ] && ! printf '%s\n' "$CPU_REPORT_EXPECTED" | awk '
        !/^(present|absent):[a-z][a-z0-9_]*(,(present|absent):[a-z][a-z0-9_]*)*$/ { bad = 1 }
        {
            n = split($0, tokens, ",")
            for (i = 1; i <= n; i++) {
                split(tokens[i], item, ":")
                if (item[2] in state && state[item[2]] != item[1]) bad = 1
                state[item[2]] = item[1]
            }
        }
        END { exit bad }
    '; then
        test_result_record FAIL "Invalid or contradictory --expect=$CPU_REPORT_EXPECTED, use present:flag or absent:flag"
        test_result_finish
    fi
}

parse_args "$@"
test_run_start
# Settle the wall clock once before the first step (RTC, then the kernel
# build time, then a running time sync) so the log timestamps match the
# job; durations stay on the monotonic clock, which NTP cannot step.
ensure_reasonable_clock || log_warn "The system clock could not be set past 2020, wall-clock timestamps in this log are not reliable"
wait_for_time_sync || true

# ---------- Kernel reporting ----------
schedulable=0
case "$(uname -m)" in
    aarch64|arm64)
        ;;
    *)
        test_result_record SKIP "Arm64 CPU reporting is not applicable to architecture=$(uname -m)"
        test_run_finish
        ;;
esac
test_require_commands awk cat tr sort grep sh || test_run_finish
if [ ! -r /proc/cpuinfo ]; then
    test_result_record SKIP "CPU reporting requires readable /proc/cpuinfo, mount procfs before running"
    test_run_finish
fi
cpus=$(get_online_cpus | sort -n | tr '\n' ' ')
if [ -z "$cpus" ]; then
    test_run_finish FAIL "No online CPU inventory could be read from sysfs/procfs"
fi
cat /proc/cpuinfo >"$TEST_RUN_DIR/cpuinfo.log" || test_run_finish FAIL "Cannot save /proc/cpuinfo under $TEST_RUN_DIR"
log_info "Online CPUs=$cpus"
if ! cpu_reporting_flags "$TEST_RUN_DIR/cpuinfo.log" "$cpus" >"$TEST_RUN_DIR/features.tsv" 2>"$TEST_RUN_DIR/features.reason"; then
    test_run_finish FAIL "CPU feature reporting omits an online CPU or contains duplicate, malformed or inconsistent Features entries: $(head -n 1 "$TEST_RUN_DIR/features.reason")"
fi
# shellcheck disable=SC2034 # Consumed by the shared test_run_finish helper.
TEST_RUN_VALIDATED=1
test_result_record PASS "Every online CPU reports a complete consistent Arm64 userspace feature set"
log_file_with_label CPU-FEATURES "$TEST_RUN_DIR/features.tsv" 80
for token in $(printf '%s\n' "$CPU_REPORT_EXPECTED" | tr ',' ' '); do
    expected=${token%%:*}
    flag=${token#*:}
    present=absent
    if awk -F '|' -v flag="$flag" '$2 == flag {found=1} END {exit !found}' "$TEST_RUN_DIR/features.tsv"; then
        present=present
    fi
    if [ "$present" = "$expected" ]; then
        test_result_record PASS "Kernel-reported flag=$flag is $present as requested"
    else
        test_result_record FAIL "Expected kernel-reported flag=$flag $expected, observed=$present"
    fi
done
allowed=$(awk '/^Cpus_allowed_list:/ {print $2}' /proc/self/status)
if ! command -v taskset >/dev/null 2>&1; then
    log_info "The image has no taskset, the affinity check is not run"
elif [ -z "$allowed" ]; then
    log_info "Cpus_allowed_list is unreadable, the affinity check is not run"
else
    for cpu in $cpus; do
        cpu_in_list "$cpu" "$allowed" || continue
        # shellcheck disable=SC2016 # Invoke the existing affinity helper in a bounded child.
        if test_run_command "affinity-cpu$cpu" sh -c '
            . "$1"
            cpu_is_schedulable "$2"
        ' sh "$TOOLS/functestlib.sh" "$cpu"; then
            schedulable=$((schedulable + 1))
        else
            test_result_record FAIL "Online allowed CPU=$cpu cannot execute a trivial affinity-bound shell command"
        fi
    done
    if [ "$schedulable" -gt 0 ]; then
        test_result_record PASS "Affinity-bound shell executed on $schedulable online CPUs allowed by this process cpuset"
    fi
fi
if command -v lscpu >/dev/null 2>&1; then
    test_run_command lscpu lscpu ||
        log_warn "Optional lscpu diagnostics failed, CPU assertions use procfs/sysfs evidence"
fi
if [ "$(get_online_cpus | sort -n | tr '\n' ' ')" != "$cpus" ]; then
    test_result_record FAIL "Online CPU population changed during reporting, rerun without concurrent hotplug"
fi
test_run_finish
