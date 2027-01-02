#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Shared helpers of the FastRPC_IOCTL_Negative_* suites. Source lib_fastrpc.sh first.

# fpn_select_nodes [NODE]: print accessible FastRPC endpoints, one per line.
fpn_select_nodes() {
    fsn_list="$1"
    if [ -z "$fsn_list" ]; then
        for fsn_n in /dev/fastrpc-*; do
            [ -e "$fsn_n" ] && fsn_list="$fsn_list $fsn_n"
        done
    fi
    for fsn_n in $fsn_list; do
        if [ -c "$fsn_n" ] && [ -r "$fsn_n" ] && [ -w "$fsn_n" ]; then
            printf '%s\n' "$fsn_n"
        else
            log_info "Endpoint $fsn_n is not an accessible character device, not tested" >&2
        fi
    done
}

# fpn_node_domain_id NODE: numeric FastRPC domain id of /dev/fastrpc-<label>[-secure].
fpn_node_domain_id() {
    fnd_label="${1##*/fastrpc-}"
    fnd_label="${fnd_label%-secure}"
    name_to_domain "$fnd_label"
}

# fpn_rproc_state DOMAIN_ID: remoteproc state word, empty when unknown.
fpn_rproc_state() {
    [ -n "$1" ] || return 0
    frs_rec=$(fastrpc_remoteproc_domain_state "$1" 2>/dev/null)
    printf '%s\n' "${frs_rec%%|*}"
}

# fpn_fault_gate TAG DELTA_FILE OUT_DIR: record kernel fault and remoteproc crash results.
fpn_fault_gate() {
    kernel_fault_report "$2" 'fastrpc|remoteproc|rproc|adsp|cdsp|qcom_pas|arm-smmu|iommu' "$3" "the FastRPC negative probes on $1"
    ffg_rc=$?
    if [ "$ffg_rc" -eq 0 ]; then
        test_result_record FAIL "[$1] kernel fault attributed to FastRPC/remoteproc/SMMU, see $3/kernel-faults.log"
    elif [ "$ffg_rc" -eq 2 ]; then
        test_result_record FAIL "[$1] kernel log delta could not be analysed"
    else
        test_result_record PASS "[$1] no kernel fault in the kernel-log delta"
    fi
    if grep -Ei 'remoteproc[0-9]*: .*(crashed|fatal error|recovering)|rproc.*(crash|recovery)' "$2" >"$3/rproc_events.log"; then
        log_file_with_label "RPROC-EVENTS-$1" "$3/rproc_events.log"
        test_result_record FAIL "[$1] remoteproc crash or recovery logged"
    else
        test_result_record PASS "[$1] no remoteproc crash or recovery logged"
    fi
}

# fpn_progress_monitor TAG DIR CLIENTS: until killed, echo to the console the probe
# each client logged last, whenever it changes. A board reset mid-run then leaves
# the probe that was in flight in the LAVA log.
fpn_progress_monitor() {
    fpm_tag="$1"
    fpm_dir="$2"
    fpm_n="$3"
    while :; do
        fpm_i=1
        while [ "$fpm_i" -le "$fpm_n" ]; do
            fpm_last=$(grep '^PROBE-START' "$fpm_dir/probe_$fpm_i.log" 2>/dev/null | tail -n 1)
            fpm_prev=$(cat "$fpm_dir/.seen_$fpm_i" 2>/dev/null)
            if [ -n "$fpm_last" ] && [ "$fpm_last" != "$fpm_prev" ]; then
                log_info "[$fpm_tag] progress client=$fpm_i ${fpm_last#PROBE-START }"
                printf '%s\n' "$fpm_last" >"$fpm_dir/.seen_$fpm_i"
            fi
            fpm_i=$((fpm_i + 1))
        done
        sleep 1
    done
}
