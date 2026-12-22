#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate that the running kernel is a PREEMPT_RT kernel: its configuration
# and UTS_VERSION agree, forced interrupt threading is in effect on every
# online CPU, the RT tuning arguments on the kernel command line took effect,
# and the kernel log has no atomic-context bugs that PREEMPT_RT exposes.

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
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_rt.sh"

TESTNAME="RT_Kernel_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

REQUIRED=0

usage() {
    cat <<USAGE
Usage: $0 [--required 0|1] [--help]

  --required  1 reports FAIL instead of SKIP when the running kernel is not
              a PREEMPT_RT kernel (default $REQUIRED).
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --required)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--required needs a value"
            REQUIRED=$2
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
case "$REQUIRED" in
    0|1) ;;
    *) test_result_finish FAIL "--required must be 0 or 1, got '$REQUIRED'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr cat grep sort uname wc; then
    test_result_finish SKIP "Image-provided utilities for RT kernel validation are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

# Identity: CONFIG_PREEMPT_RT and the PREEMPT_RT tag in UTS_VERSION come from
# the same build; /sys/kernel/realtime exists only with the RT patch set.
rt_kernel_identity "$OUT_DIR/rt-identity.txt"
log_info "CONFIG_PREEMPT_RT=$RT_ID_CONFIG uname -v PREEMPT_RT=$RT_ID_UTS /sys/kernel/realtime=$RT_ID_SYSFS"
if [ "$RT_ID_CONFIG" != "y" ] && [ "$RT_ID_UTS" -eq 0 ] && [ "$RT_ID_SYSFS" != "1" ]; then
    not_rt="The running kernel is not PREEMPT_RT (CONFIG_PREEMPT_RT=$RT_ID_CONFIG, uname -v '$RT_ID_UTS_TEXT'), boot a PREEMPT_RT kernel such as the meta-qcom linux-qcom-rt or linux-qcom-next-rt build"
    [ "$REQUIRED" -eq 1 ] && test_result_finish FAIL "$not_rt"
    test_result_finish SKIP "$not_rt"
fi
case "$RT_ID_CONFIG" in
    y|unavailable) ;;
    *) test_result_record FAIL "uname -v or /sys/kernel/realtime reports PREEMPT_RT but the running kernel configuration has CONFIG_PREEMPT_RT=$RT_ID_CONFIG, the configuration does not belong to this kernel" ;;
esac
if [ "$RT_ID_UTS" -eq 0 ]; then
    test_result_record FAIL "The kernel configuration enables PREEMPT_RT but uname -v '$RT_ID_UTS_TEXT' has no PREEMPT_RT tag, the configuration does not belong to this kernel"
fi
if [ "$RT_ID_SYSFS" != "absent" ] && [ "$RT_ID_SYSFS" != "1" ]; then
    test_result_record FAIL "/sys/kernel/realtime reports '$RT_ID_SYSFS' on a PREEMPT_RT kernel, expected 1"
fi
if [ "$TEST_RESULT_FAIL_COUNT" -eq 0 ]; then
    test_result_record PASS "The running kernel is PREEMPT_RT (CONFIG_PREEMPT_RT=$RT_ID_CONFIG, uname -v carries PREEMPT_RT, /sys/kernel/realtime=$RT_ID_SYSFS)"
fi

# Forced interrupt threading: PREEMPT_RT forces it, so the timer softirq runs
# in a ktimers/<cpu> thread on every CPU and device handlers run in irq/ threads.
cat /proc/[0-9]*/comm >"$OUT_DIR/task-comm.txt" 2>/dev/null
online=$(tr -d '[:space:]' </sys/devices/system/cpu/online 2>/dev/null || true)
if [ -z "$online" ]; then
    test_result_record FAIL "/sys/devices/system/cpu/online is unreadable, per-CPU RT threads could not be checked"
elif missing=$(percpu_kthread_missing ktimers "$online" "$OUT_DIR/task-comm.txt"); then
    test_result_record PASS "Forced interrupt threading is in effect: every online CPU ($online) has a ktimers thread"
else
    test_result_record FAIL "Forced interrupt threading is not in effect: no ktimers/<cpu> thread for CPU $(printf '%s\n' "$missing" | tr '\n' ' ')on a PREEMPT_RT kernel, see task-comm.txt"
fi
irq_threads=$(grep -c '^irq/' "$OUT_DIR/task-comm.txt" || true)
if [ "${irq_threads:-0}" -gt 0 ]; then
    test_result_record PASS "Interrupt handlers run in $irq_threads irq/<n>-<name> threads"
else
    test_result_record FAIL "No irq/<n>-<name> handler thread exists, device interrupts are not threaded"
fi

# Scheduler and debug settings that affect RT behaviour, reported only.
rt_runtime=$(cat /proc/sys/kernel/sched_rt_runtime_us 2>/dev/null || printf 'unreadable\n')
rt_period=$(cat /proc/sys/kernel/sched_rt_period_us 2>/dev/null || printf 'unreadable\n')
log_info "RT throttling: sched_rt_runtime_us=$rt_runtime sched_rt_period_us=$rt_period (-1 disables throttling)"
log_info "CONFIG_RCU_NOCB_CPU=$(kernel_config_state CONFIG_RCU_NOCB_CPU 2>/dev/null || printf 'unknown')" \
    "CONFIG_RCU_BOOST=$(kernel_config_state CONFIG_RCU_BOOST 2>/dev/null || printf 'unknown')" \
    "CONFIG_DEBUG_ATOMIC_SLEEP=$(kernel_config_state CONFIG_DEBUG_ATOMIC_SLEEP 2>/dev/null || printf 'unknown')" \
    "CONFIG_DEBUG_PREEMPT=$(kernel_config_state CONFIG_DEBUG_PREEMPT 2>/dev/null || printf 'unknown')"
cp /proc/cmdline "$OUT_DIR/cmdline.txt" 2>/dev/null || true

# RT tuning arguments (meta-qcom adds them for machines that set QCOM_RT_CPU
# and related variables). Each one present must have taken effect.
tuned=0
possible=$(tr -d '[:space:]' </sys/devices/system/cpu/possible 2>/dev/null || true)
if iso=$(kernel_cmdline_param isolcpus); then
    tuned=1
    iso_split=$(kernel_isolcpus_split "$iso")
    iso_flags=${iso_split%%|*}
    iso_cpus=${iso_split#*|}
    isolated=$(tr -d '[:space:]' </sys/devices/system/cpu/isolated 2>/dev/null || true)
    case ",$iso_flags," in
        ,,|*,domain,*)
            if missing=$(cpu_list_missing "$iso_cpus" "$isolated"); then
                test_result_record PASS "isolcpus=$iso took effect: /sys/devices/system/cpu/isolated=$isolated"
            else
                test_result_record FAIL "isolcpus=$iso did not isolate CPU $(printf '%s\n' "$missing" | tr '\n' ' ')from the scheduler domains (/sys/devices/system/cpu/isolated='$isolated')"
            fi
            ;;
        *)
            log_info "isolcpus=$iso has no domain flag, scheduler-domain isolation is not expected"
            ;;
    esac
fi
if nohz=$(kernel_cmdline_param nohz_full); then
    tuned=1
    nohz_now=$(tr -d '[:space:]' </sys/devices/system/cpu/nohz_full 2>/dev/null || true)
    if missing=$(cpu_list_missing "$nohz" "$nohz_now"); then
        test_result_record PASS "nohz_full=$nohz took effect: /sys/devices/system/cpu/nohz_full=$nohz_now"
    else
        test_result_record FAIL "nohz_full=$nohz is not in effect for CPU $(printf '%s\n' "$missing" | tr '\n' ' ')(/sys/devices/system/cpu/nohz_full='$nohz_now')"
    fi
fi
if nocbs=$(kernel_cmdline_param rcu_nocbs); then
    tuned=1
    if [ -z "$nocbs" ] || [ "$nocbs" = "all" ]; then
        nocbs=$online
    fi
    if missing=$(percpu_kthread_missing 'rcuo[ps]' "$nocbs" "$OUT_DIR/task-comm.txt"); then
        test_result_record PASS "rcu_nocbs=$nocbs took effect: each listed CPU has an rcuo callback-offload thread"
    else
        test_result_record FAIL "rcu_nocbs=$nocbs is not in effect: no rcuo<p|s>/<cpu> thread for CPU $(printf '%s\n' "$missing" | tr '\n' ' ')(CONFIG_RCU_NOCB_CPU=$(kernel_config_state CONFIG_RCU_NOCB_CPU 2>/dev/null || printf 'unknown'))"
    fi
fi
if irqaff=$(kernel_cmdline_param irqaffinity); then
    tuned=1
    def_mask=$(tr -d '[:space:]' </proc/irq/default_smp_affinity 2>/dev/null || true)
    if ! def_cpus=$(cpu_mask_to_list "$def_mask"); then
        test_result_record FAIL "irqaffinity=$irqaff could not be checked: /proc/irq/default_smp_affinity is unreadable or invalid ('$def_mask')"
    else
        # The kernel ignores CPUs that do not exist and always adds the boot
        # CPU, which is logical CPU 0 on arm64.
        want=$(cpu_list_common "$irqaff" "$possible")
        extra=$(cpu_list_missing "$def_cpus" "$irqaff" | tr '\n' ' ')
        if ! missing=$(cpu_list_missing "$want" "$def_cpus"); then
            test_result_record FAIL "irqaffinity=$irqaff is not the default IRQ affinity: CPU $(printf '%s\n' "$missing" | tr '\n' ' ')missing from /proc/irq/default_smp_affinity=$def_mask"
        elif [ -n "$extra" ] && [ "$extra" != "0 " ]; then
            test_result_record FAIL "irqaffinity=$irqaff is not the default IRQ affinity: /proc/irq/default_smp_affinity=$def_mask also allows CPU ${extra}beyond the boot CPU 0"
        else
            test_result_record PASS "irqaffinity=$irqaff took effect: /proc/irq/default_smp_affinity=$def_mask${extra:+ (plus boot CPU 0)}"
        fi
    fi
fi
if expedited=$(kernel_cmdline_param rcupdate.rcu_expedited); then
    tuned=1
    case "$expedited" in
        1|y|Y|'') expedited=1 ;;
        *) expedited=0 ;;
    esac
    exp_now=$(tr -d '[:space:]' </sys/kernel/rcu_expedited 2>/dev/null || printf 'unreadable')
    if [ "$exp_now" = "$expedited" ]; then
        test_result_record PASS "rcupdate.rcu_expedited took effect: /sys/kernel/rcu_expedited=$exp_now"
    else
        test_result_record FAIL "rcupdate.rcu_expedited requests $expedited but /sys/kernel/rcu_expedited is $exp_now"
    fi
fi
if idle_off=$(kernel_cmdline_param cpuidle.off); then
    tuned=1
    if [ "$idle_off" = "1" ]; then
        idle_states=0
        for idle_state in /sys/devices/system/cpu/cpu[0-9]*/cpuidle/state[0-9]*; do
            [ -d "$idle_state" ] && idle_states=$((idle_states + 1))
        done
        off_now=$(tr -d '[:space:]' </sys/module/cpuidle/parameters/off 2>/dev/null || printf 'unreadable')
        if [ "$off_now" = "1" ] && [ "$idle_states" -eq 0 ]; then
            test_result_record PASS "cpuidle.off=1 took effect: cpuidle is disabled and no CPU idle state is registered"
        else
            test_result_record FAIL "cpuidle.off=1 is not in effect: /sys/module/cpuidle/parameters/off=$off_now and $idle_states CPU idle states are registered"
        fi
    fi
fi
if [ "$tuned" -eq 0 ]; then
    log_info "The kernel command line has no RT tuning argument (isolcpus, nohz_full, rcu_nocbs, irqaffinity, rcupdate.rcu_expedited, cpuidle.off), so none was checked"
fi

# PREEMPT_RT turns spinlocks into sleeping locks, so code that takes one in
# atomic context reports these bugs. Matching them as the module expression
# keeps the line scan to these headers, and the fault scan keeps each whole
# block (in_atomic, preempt_count and the call trace) and prints it.
RT_BUG_REGEX='BUG: (sleeping function called from invalid context|scheduling while atomic|using (smp_processor_id\(\)|__this_cpu_[a-z_]+\(\)) in preemptible)'
scan_dmesg_errors "$OUT_DIR/kernel" "$RT_BUG_REGEX" "" "$RT_BUG_REGEX" || true
if [ "${DMESG_ACCESS_STATUS:-unavailable}" != "available" ]; then
    log_warn "The kernel log is unavailable, atomic-context bugs were not checked, see $OUT_DIR/kernel/dmesg_access.log"
else
    if ! grep -q 'Booting Linux on physical CPU' "$DMESG_SNAPSHOT"; then
        log_warn "The kernel log no longer reaches early boot (the ring buffer wrapped), atomic-context bugs from early boot were not checked"
    fi
    # The line and fault scans can report the same header, count each once.
    rt_bugs=$(grep -E "$RT_BUG_REGEX" "$DMESG_ERRORS" | sort -u)
    if [ -n "$rt_bugs" ]; then
        rt_bug_count=$(printf '%s\n' "$rt_bugs" | wc -l | tr -d '[:space:]')
        rt_bug_first=$(grep -m 1 -E "$RT_BUG_REGEX" "$DMESG_ERRORS")
        test_result_record FAIL "The kernel logged $rt_bug_count atomic-context bugs, the first: $rt_bug_first, see $DMESG_ERRORS"
    else
        # "scheduling while atomic" is always reported. The other two reports
        # exist only with their debug options, name what was covered.
        checked="scheduling while atomic"
        unchecked=""
        if kernel_config_is_enabled CONFIG_DEBUG_ATOMIC_SLEEP; then
            checked="$checked, sleeping in atomic context"
        else
            unchecked="sleeping in atomic context (CONFIG_DEBUG_ATOMIC_SLEEP=$(kernel_config_state CONFIG_DEBUG_ATOMIC_SLEEP 2>/dev/null || printf 'unknown'))"
        fi
        if kernel_config_is_enabled CONFIG_DEBUG_PREEMPT; then
            checked="$checked, per-CPU access in preemptible code"
        else
            unchecked="${unchecked:+$unchecked, }per-CPU access in preemptible code (CONFIG_DEBUG_PREEMPT=$(kernel_config_state CONFIG_DEBUG_PREEMPT 2>/dev/null || printf 'unknown'))"
        fi
        test_result_record PASS "The kernel log has no atomic-context bug: checked $checked${unchecked:+; not reported by this kernel: $unchecked}"
    fi
fi

test_result_finish
