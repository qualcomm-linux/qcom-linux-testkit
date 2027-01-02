#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# shellcheck disable=SC2034 # Variables are consumed by the sourcing runners.

# Domain state helpers for the libvirt suspend/resume, list, vCPU thread and
# shutdown suites. Callers source functestlib.sh and lib_libvirt.sh first.

LVS_PROC="${LVS_PROC:-/proc}"
LVS_TICKS_UTIME=0
LVS_TICKS_STIME=0
LVS_VCPU_N=0
LVS_DU=0
LVS_DS=0
LVS_DN=0

# lvs_clk_tck
# Print the kernel clock tick rate used by /proc/<pid>/stat (default 100).
lvs_clk_tck() {
    lvs_t=$(getconf CLK_TCK 2>/dev/null)
    if lv_min_uint "$lvs_t" 1; then
        printf '%s\n' "$lvs_t"
    else
        printf '%s\n' 100
    fi
}

# lvs_qemu_pid <domain>
# Print the host pid of the QEMU process of an active domain: the libvirt pid
# file first, then the "guest=<name>," argument of the QEMU command line.
lvs_qemu_pid() {
    lvs_dir=${LV_QEMU_RUN_DIR:-/run/libvirt/qemu}
    for lvs_f in "$lvs_dir/$1.pid" "$lvs_dir"/*-"$1".pid; do
        if [ -r "$lvs_f" ]; then
            lvs_p=$(tr -d '[:space:]' <"$lvs_f" 2>/dev/null)
            if lv_is_uint "$lvs_p" && [ -d "$LVS_PROC/$lvs_p" ]; then
                printf '%s\n' "$lvs_p"
                return 0
            fi
        fi
    done
    lvs_p=$(pgrep -f "guest=$1," 2>/dev/null | sed -n '1p')
    if lv_is_uint "$lvs_p" && [ -d "$LVS_PROC/$lvs_p" ]; then
        printf '%s\n' "$lvs_p"
        return 0
    fi
    return 1
}

# lvs_vcpu_comms <pid>
# Print "<tid> <comm>" for every task of the pid whose comm is "CPU <n>/KVM".
lvs_vcpu_comms() {
    for lvs_t in "$LVS_PROC/$1"/task/*; do
        [ -r "$lvs_t/comm" ] || continue
        lvs_c=$(cat "$lvs_t/comm" 2>/dev/null)
        case "$lvs_c" in
            "CPU "[0-9]*"/KVM") printf '%s %s\n' "${lvs_t##*/}" "$lvs_c" ;;
        esac
    done
}

# lvs_vcpu_ticks <pid>
# Sum utime and stime (clock ticks) of the vCPU threads. Sets LVS_TICKS_UTIME,
# LVS_TICKS_STIME and LVS_VCPU_N and prints "utime stime threads".
lvs_vcpu_ticks() {
    LVS_TICKS_UTIME=0
    LVS_TICKS_STIME=0
    LVS_VCPU_N=0
    for lvs_tid in $(lvs_vcpu_comms "$1" | awk '{print $1}'); do
        lvs_v=$(awk '{ sub(/^.*\) /, ""); print $12, $13 }' "$LVS_PROC/$1/task/$lvs_tid/stat" 2>/dev/null)
        lvs_u=${lvs_v%% *}
        lvs_s=${lvs_v#* }
        if lv_is_uint "$lvs_u" && lv_is_uint "$lvs_s"; then
            LVS_TICKS_UTIME=$((LVS_TICKS_UTIME + lvs_u))
            LVS_TICKS_STIME=$((LVS_TICKS_STIME + lvs_s))
            LVS_VCPU_N=$((LVS_VCPU_N + 1))
        fi
    done
    printf '%s %s %s\n' "$LVS_TICKS_UTIME" "$LVS_TICKS_STIME" "$LVS_VCPU_N"
}

# lvs_virsh_list <virsh list arguments...>
# Run virsh list. With LV_EVID set, a failing call prints its command line and
# first error line to stderr (the console) and appends them to
# $LV_EVID/virsh_list.err for lvs_list_err_note.
lvs_virsh_list() {
    if [ -z "${LV_EVID:-}" ] || [ ! -d "$LV_EVID" ]; then
        lv_virsh list "$@" 2>/dev/null
        return
    fi
    lv_virsh list "$@" 2>"$LV_EVID/virsh_list.stderr"
    lvs_lrc=$?
    if [ "$lvs_lrc" -ne 0 ]; then
        lvs_lmsg="virsh -c $LV_URI list $* failed rc=$lvs_lrc: $(sed -n '/[^[:space:]]/{p;q;}' "$LV_EVID/virsh_list.stderr" | cut -c1-200)"
        printf '%s\n' "[WARN] $lvs_lmsg" >&2
        printf '%s\n' "$lvs_lmsg" >>"$LV_EVID/virsh_list.err"
    fi
    return "$lvs_lrc"
}

# lvs_list_err_reset / lvs_list_err_note
# Forget the recorded virsh list errors; print " (first virsh list error: ...)"
# when one was recorded since the last reset, nothing otherwise.
lvs_list_err_reset() {
    if [ -n "${LV_EVID:-}" ] && [ -d "$LV_EVID" ]; then
        : >"$LV_EVID/virsh_list.err"
    fi
}
lvs_list_err_note() {
    if [ -n "${LV_EVID:-}" ] && [ -s "$LV_EVID/virsh_list.err" ]; then
        printf ' (first virsh list error: %s)' "$(sed -n '1p' "$LV_EVID/virsh_list.err")"
    fi
}

# lvs_list_state <domain> [list options...]
# Print the State column of the domain in "virsh list" output, nothing when the
# domain is not listed.
lvs_list_state() {
    lvs_n=$1
    shift
    lvs_virsh_list "$@" | awk -v n="$lvs_n" '
        NR > 2 && $2 == n { $1 = ""; $2 = ""; sub(/^[ \t]+/, ""); print; exit }'
}

# lvs_list_names [list options...]
# Print the domain names of "virsh list" one per line.
lvs_list_names() {
    lvs_virsh_list --name "$@" | sed '/^[[:space:]]*$/d'
}

# lvs_start_domain <name> <vcpus> <xml-dir>
# Define (with the given vCPU count) and start a domain, then wait for running
# and the hold time. Prints the failing step on stderr. Returns 0 or 1.
lvs_start_domain() {
    lvs_uu=$(lv_uuid) || return 1
    lvs_save=$GUEST_VCPUS
    GUEST_VCPUS=$2
    lv_write_xml "$3/$1.xml" "$1" "$lvs_uu"
    GUEST_VCPUS=$lvs_save
    lv_track "$1"
    log_info "cmd: virsh -c $LV_URI define $3/$1.xml"
    if ! lv_virsh define "$3/$1.xml" >"$3/$1-define.log" 2>&1; then
        printf '%s\n' "define $1 failed: $(head -n 1 "$3/$1-define.log")" >&2
        return 1
    fi
    log_info "cmd: virsh -c $LV_URI start $1"
    if ! lv_virsh start "$1" >"$3/$1-start.log" 2>&1; then
        printf '%s\n' "start $1 failed: $(head -n 1 "$3/$1-start.log")" >&2
        return 1
    fi
    if ! lv_wait_state "$1" running "${RUNNING_TIMEOUT:-30}"; then
        printf '%s\n' "$1 not running within ${RUNNING_TIMEOUT:-30}s: state=$(lv_state "$1")" >&2
        return 1
    fi
    sleep "${HOLD_SEC:-2}"
    if [ "$(lv_state "$1")" != running ]; then
        printf '%s\n' "$1 did not stay running for ${HOLD_SEC:-2}s: state=$(lv_state "$1") (guest or qemu exited early)" >&2
        return 1
    fi
    return 0
}

# lvs_delta <after> <before>
# Print after-before, or 0 when it would be negative.
lvs_delta() {
    if [ "$1" -ge "$2" ]; then
        printf '%s\n' "$(($1 - $2))"
    else
        printf '%s\n' 0
    fi
}

# lvs_window_delta <pid> <seconds>
# Sample vCPU ticks, sleep, sample again. Sets LVS_DU, LVS_DS (tick deltas) and
# LVS_DN (threads) without a subshell, and logs the raw samples. Returns 1 when the vCPU threads disappear.
lvs_window_delta() {
    lvs_a=$(lvs_vcpu_ticks "$1")
    read -r lvs_au lvs_as _ <<EOT
$lvs_a
EOT
    sleep "$2"
    lvs_b=$(lvs_vcpu_ticks "$1")
    read -r lvs_bu lvs_bs lvs_n <<EOT
$lvs_b
EOT
    log_info "ticks window ${2}s pid=$1: before='$lvs_a' after='$lvs_b' (utime stime threads)"
    [ "${lvs_n:-0}" -ge 1 ] || return 1
    LVS_DU=$(lvs_delta "$lvs_bu" "$lvs_au")
    LVS_DS=$(lvs_delta "$lvs_bs" "$lvs_as")
    LVS_DN=$lvs_n
    return 0
}

# lvs_kill_domain <name>
# Destroy a domain, undefine it and wait for its qemu process to exit.
lvs_kill_domain() {
    lvs_kp=$(lvs_qemu_pid "$1" 2>/dev/null)
    lv_virsh destroy "$1" >/dev/null 2>&1 || true
    lv_wait_state "$1" "shut off" "${RUNNING_TIMEOUT:-30}" || true
    lv_virsh undefine "$1" >/dev/null 2>&1 || true
    if lv_is_uint "$lvs_kp"; then
        lvs_kw=0
        while [ "$lvs_kw" -lt 10 ] && [ -d "$LVS_PROC/$lvs_kp" ]; do
            sleep 1
            lvs_kw=$((lvs_kw + 1))
        done
    fi
}
