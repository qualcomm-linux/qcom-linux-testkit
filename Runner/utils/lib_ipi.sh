#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Shared helpers of the IPI_Delivery_* suites. They drive
# Runner/utils/ipi_client.py and judge its output lines. Source after
# functestlib.sh.

# IPI_SYS_CPU_ROOT lets the host test point the CPU lists at a fixture tree.
IPI_SYS_CPU="${IPI_SYS_CPU_ROOT:-/sys/devices/system/cpu}"

# ipi_select_cpus <cpu-list|empty> <include-isolated 0|1>
# Set IPI_CPUS (comma list) and IPI_NCPU from the online CPUs, the optional
# selection and, unless included, without isolated and nohz_full CPUs. Finishes
# the test with FAIL for a malformed or offline selection.
ipi_select_cpus() {
    ipi_online="$(read_first_line "$IPI_SYS_CPU/online")"
    kernel_cpu_list_valid "$ipi_online" ||
        test_result_finish FAIL "$IPI_SYS_CPU/online is unreadable or malformed ('$ipi_online')"
    ipi_isolated="$(read_first_line "$IPI_SYS_CPU/isolated")"
    ipi_nohz="$(read_first_line "$IPI_SYS_CPU/nohz_full")"
    log_info "online=$ipi_online isolated=${ipi_isolated:-none} nohz_full=${ipi_nohz:-none} kernel=$(uname -r) machine=$(uname -m)"
    if [ -n "$1" ]; then
        kernel_cpu_list_valid "$1" || test_result_finish FAIL "--cpus '$1' is not a Linux CPU list"
        if ipi_missing="$(cpu_list_missing "$1" "$ipi_online")"; then :; else
            test_result_finish FAIL "--cpus selects offline CPUs: $(printf '%s' "$ipi_missing" | tr '\n' ' ')(online: $ipi_online)"
        fi
        ipi_cand="$(expand_cpu_list "$1")"
    else
        ipi_cand="$(expand_cpu_list "$ipi_online")"
    fi
    if [ "$2" -eq 0 ]; then
        ipi_skipset="$(printf '%s\n%s\n' "$(expand_cpu_list "${ipi_isolated:-}")" "$(expand_cpu_list "${ipi_nohz:-}")" | grep .)" || ipi_skipset=""
        if [ -n "$ipi_skipset" ]; then
            log_info "Excluding isolated/nohz_full CPUs: $(printf '%s' "$ipi_skipset" | sort -un | tr '\n' ' ')"
            ipi_cand="$(printf '%s\n' "$ipi_cand" | grep -vxF "$ipi_skipset")" || ipi_cand=""
        fi
    fi
    IPI_CPUS="$(printf '%s\n' "$ipi_cand" | grep . | sort -n | tr '\n' ',' | sed 's/,$//')"
    # shellcheck disable=SC2034 # Read by the suites that source this library.
    IPI_NCPU=$(printf '%s\n' "$IPI_CPUS" | tr ',' '\n' | grep -c .)
}

# ipi_judge_pingpong <client-output> <rounds> <min-growth> <label>
# Record one FAIL per ordered pair that did not complete or whose sleeper CPU
# Rescheduling+Function call count grew by less than <min-growth>. Sets
# IPI_PP_OK and IPI_PP_BAD. try_to_wake_up() queues a wakeup of an idle remote
# CPU on its wakelist (ttwu_queue_cond(), kernel/sched/core.c) when the CPUs
# share no cache, which sends the call-function IPI, and otherwise
# resched_curr() sends the reschedule IPI, so both rows are judged together.
ipi_judge_pingpong() {
    IPI_PP_OK=0
    IPI_PP_BAD=0
    while IFS= read -r ipi_line; do
        case "$ipi_line" in PP\ *) ;; *) continue ;; esac
        ipi_a="$(system_resource_field "$ipi_line" a)"
        ipi_b="$(system_resource_field "$ipi_line" b)"
        ipi_st="$(system_resource_field "$ipi_line" status)"
        if [ "$ipi_st" != ok ]; then
            IPI_PP_BAD=$((IPI_PP_BAD + 1))
            test_result_record FAIL "$4ping-pong CPU$ipi_a -> CPU$ipi_b: $ipi_st ($2 round trips requested)"
            continue
        fi
        ipi_grow="$(system_resource_field "$ipi_line" wake_total)"
        case "$ipi_grow" in ''|*[!0-9-]*) ipi_grow=-1 ;; esac
        if [ "$ipi_grow" -lt "$3" ]; then
            IPI_PP_BAD=$((IPI_PP_BAD + 1))
            test_result_record FAIL "${4}CPU$ipi_b slept and was woken by CPU$ipi_a $2 times but its Rescheduling+Function call IPI count grew by only $ipi_grow (need >= $3): $ipi_line"
        else
            IPI_PP_OK=$((IPI_PP_OK + 1))
        fi
    done <"$1"
}

# ipi_judge_membarrier <client-output> <calls> <min-growth> <label>
# Record one FAIL per membarrier phase that failed or busy CPU whose Function
# call count grew by less than <min-growth>. Sets IPI_MB_OK and IPI_MB_BAD.
# membarrier_private_expedited() (kernel/sched/membarrier.c) sends
# smp_call_function IPIs to every CPU whose current task shares the mm.
ipi_judge_membarrier() {
    IPI_MB_OK=0
    IPI_MB_BAD=0
    while IFS= read -r ipi_line; do
        case "$ipi_line" in MB\ *) ;; *) continue ;; esac
        ipi_st="$(system_resource_field "$ipi_line" status)"
        ipi_c="$(system_resource_field "$ipi_line" cpu)"
        if [ "$ipi_st" != ok ]; then
            IPI_MB_BAD=$((IPI_MB_BAD + 1))
            test_result_record FAIL "${4}membarrier phase $(system_resource_field "$ipi_line" phase) from CPU$(system_resource_field "$ipi_line" issuer): $ipi_st"
            continue
        fi
        ipi_grow="$(system_resource_field "$ipi_line" func)"
        case "$ipi_grow" in ''|*[!0-9-]*) ipi_grow=-1 ;; esac
        if [ "$ipi_grow" -lt "$3" ]; then
            IPI_MB_BAD=$((IPI_MB_BAD + 1))
            test_result_record FAIL "${4}CPU$ipi_c ran a thread of the calling process during $2 membarrier calls but its Function call IPI count grew by only $ipi_grow (need >= $3): $ipi_line"
        else
            IPI_MB_OK=$((IPI_MB_OK + 1))
        fi
    done <"$1"
}

# ipi_client_leftovers
# Print the PIDs of any ipi_client.py process still running. The clients reap
# their children, so a survivor is a leak.
ipi_client_leftovers() {
    for ipi_p in /proc/[0-9]*; do
        [ "${ipi_p#/proc/}" != "$$" ] || continue
        if tr '\0' ' ' <"$ipi_p/cmdline" 2>/dev/null | grep -q 'ipi_client\.py'; then
            printf '%s\n' "${ipi_p#/proc/}"
        fi
    done
}
