#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# shellcheck disable=SC2034 # Variables are consumed by the sourcing runners.

# Helpers for kvmtool (lkvm) guest suites on a KVM host.
# Callers source functestlib.sh and lib_kvm.sh first. Every helper is POSIX sh.

KT_BIN=""
KT_KERNEL=""
KT_INITRD=""
KT_CMDLINE="console=ttyS0 loglevel=8 panic=0"
KT_PID=""
KT_BOOT_MS=0
KT_EXIT_RC=""
KT_SKIP_REASON=""
KT_BOOT_ERE='Run /[a-z/]*init as init process|Freeing unused kernel|VFS: Unable to mount root|Kernel panic - not syncing: (VFS|No working init)|Mounted root'

# kvmtool_is_uint <value>
kvmtool_is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

# kvmtool_min_uint <value> <min>
kvmtool_min_uint() {
    kvmtool_is_uint "$1" || return 1
    [ "$1" -ge "$2" ]
}

# kvmtool_find_bin [explicit]: set KT_BIN to the explicit path (--lkvm/LKVM),
# else the staged copy APP_FALLBACK_DIR/lkvm or APP_FALLBACK_DIR/bin/lkvm,
# else lkvm or kvmtool from PATH, /usr/bin or /usr/local/bin. A staged copy
# without the execute bit gets u+x, the staged file may arrive without it.
# Returns 1 with KT_SKIP_REASON naming --lkvm, LKVM and the hosted file.
kvmtool_find_bin() {
    kt_fb="${APP_FALLBACK_DIR:-}"
    kt_fb="${kt_fb%/}"
    kt_noexec=""
    if [ -n "${1:-}" ]; then
        if command -v "$1" >/dev/null 2>&1; then
            KT_BIN=$(command -v "$1")
            log_info "lkvm: using $KT_BIN (--lkvm/LKVM)"
            return 0
        fi
        log_warn "lkvm: --lkvm/LKVM $1 is not an executable, trying the staged copy and the image"
    fi
    for kt_c in ${kt_fb:+"$kt_fb/lkvm"} ${kt_fb:+"$kt_fb/bin/lkvm"}; do
        if [ ! -f "$kt_c" ] || [ ! -s "$kt_c" ]; then
            continue
        fi
        if [ ! -x "$kt_c" ]; then
            log_info "lkvm: staged $kt_c has no execute bit, setting u+x"
            chmod u+x "$kt_c" 2>/dev/null || true
        fi
        if [ -x "$kt_c" ]; then
            KT_BIN="$kt_c"
            log_info "lkvm: using staged $KT_BIN (APP_FALLBACK_DIR)"
            return 0
        fi
        kt_noexec="${kt_noexec:+$kt_noexec, }$kt_c"
    done
    for kt_c in lkvm kvmtool /usr/bin/lkvm /usr/local/bin/lkvm; do
        if command -v "$kt_c" >/dev/null 2>&1; then
            KT_BIN=$(command -v "$kt_c")
            log_info "lkvm: using $KT_BIN from the image"
            return 0
        fi
    done
    KT_SKIP_REASON="lkvm (kvmtool) not found: no image ships it (packagegroup-qcom-virtualization has no kvmtool) and no staged copy; pass --lkvm PATH (YAML parameter LKVM), install lkvm, or let the LAVA controller stage the hosted file Virtualization/lkvm as APP_FALLBACK_DIR/lkvm; searched ${1:+$1, }${kt_fb:+$kt_fb/lkvm, $kt_fb/bin/lkvm, }PATH for lkvm and kvmtool, /usr/bin/lkvm, /usr/local/bin/lkvm${kt_noexec:+ (staged but not executable: $kt_noexec)}"
    return 1
}

# kvmtool_find_assets: resolve KT_KERNEL from the option, image paths, then
# the running host kernel. Returns 1 with KT_SKIP_REASON when none is usable.
kvmtool_find_assets() {
    if [ -z "$KT_KERNEL" ]; then
        kt_rel=$(uname -r 2>/dev/null || true)
        kt_fb="${APP_FALLBACK_DIR:-}"
        for kt_c in /usr/share/qcom-kvm/Image /usr/share/kvm-guest/Image /opt/kvm-guest/Image \
                    /var/lib/libvirt/images/Image /boot/Image "/boot/Image-$kt_rel" \
                    "/boot/vmlinuz-$kt_rel" /boot/vmlinuz "/lib/modules/$kt_rel/Image" \
                    ${kt_fb:+"$kt_fb/Image"}; do
            if [ -f "$kt_c" ] && [ -s "$kt_c" ]; then
                KT_KERNEL="$kt_c"
                break
            fi
        done
    fi
    if [ -z "$KT_KERNEL" ]; then
        KT_SKIP_REASON="no guest kernel: pass --kernel (GUEST_KERNEL), install an Image in /usr/share/qcom-kvm, /usr/share/kvm-guest, /opt/kvm-guest, /var/lib/libvirt/images, /boot or /lib/modules/$kt_rel, or stage one as APP_FALLBACK_DIR/Image${APP_FALLBACK_DIR:+ (APP_FALLBACK_DIR=$APP_FALLBACK_DIR)}"
        return 1
    fi
    # A staged payload may carry the initramfs next to its Image.
    if [ -z "$KT_INITRD" ] && [ -n "${APP_FALLBACK_DIR:-}" ] && \
       [ "$KT_KERNEL" = "$APP_FALLBACK_DIR/Image" ] && [ -s "$APP_FALLBACK_DIR/initramfs.cpio.gz" ]; then
        KT_INITRD="$APP_FALLBACK_DIR/initramfs.cpio.gz"
    fi
    if [ ! -r "$KT_KERNEL" ] || [ ! -s "$KT_KERNEL" ]; then
        KT_SKIP_REASON="guest kernel $KT_KERNEL is not a readable non-empty file"
        return 1
    fi
    if [ -n "$KT_INITRD" ] && [ ! -r "$KT_INITRD" ]; then
        KT_SKIP_REASON="guest initramfs $KT_INITRD is not readable"
        return 1
    fi
    return 0
}

# kvmtool_prereq <bin-option>: the common SKIP/FAIL gate. Ends the suite on
# absent lkvm, absent /dev/kvm or absent guest kernel (SKIP) and on an unusable
# /dev/kvm (FAIL). Prints the identity of the tool.
kvmtool_prereq() {
    if ! kvmtool_find_bin "${1:-}"; then
        test_result_finish SKIP "$KT_SKIP_REASON"
    fi
    kvm_check_device_node
    kt_rc=$?
    if [ "$kt_rc" -eq 2 ]; then
        test_result_finish SKIP "/dev/kvm is absent: KVM is not available on this image (for example a Gunyah boot)"
    fi
    if [ "$kt_rc" -ne 0 ]; then
        test_result_finish FAIL "/dev/kvm exists but is not usable by lkvm"
    fi
    if ! kvmtool_find_assets; then
        test_result_finish SKIP "$KT_SKIP_REASON"
    fi
    kt_ver=$("$KT_BIN" version 2>&1 | head -n 1)
    log_info "kvmtool: bin=$KT_BIN version=${kt_ver:-unknown} kernel=$KT_KERNEL initrd=${KT_INITRD:-none} host=$(uname -m) $(uname -r) nproc=$(nproc 2>/dev/null || echo '?')"
}

# kvmtool_start <name> <log> <cpus> <mem-mb> [extra lkvm args...]
# Print the full argv, start the guest in the background, set KT_PID.
kvmtool_start() {
    kt_name=$1
    kt_log=$2
    kt_cpus=$3
    kt_mem=$4
    shift 4
    if [ -n "$KT_INITRD" ]; then
        log_info "CMD[$kt_name]: $KT_BIN run --name $kt_name -k $KT_KERNEL -i $KT_INITRD -c $kt_cpus -m $kt_mem -p '$KT_CMDLINE' $*"
        "$KT_BIN" run --name "$kt_name" -k "$KT_KERNEL" -i "$KT_INITRD" -c "$kt_cpus" -m "$kt_mem" -p "$KT_CMDLINE" "$@" >"$kt_log" 2>&1 &
    else
        log_info "CMD[$kt_name]: $KT_BIN run --name $kt_name -k $KT_KERNEL -c $kt_cpus -m $kt_mem -p '$KT_CMDLINE' $*"
        "$KT_BIN" run --name "$kt_name" -k "$KT_KERNEL" -c "$kt_cpus" -m "$kt_mem" -p "$KT_CMDLINE" "$@" >"$kt_log" 2>&1 &
    fi
    KT_PID=$!
}

# kvmtool_warn_mark: WARN when the matched boot line is a root mount failure or
# a VFS panic: only the kernel booted, the guest never reached userspace.
kvmtool_warn_mark() {
    case "$KT_BOOT_MARK" in
        *"VFS: Unable to mount root"*|*"Kernel panic"*)
            log_warn "guest boot marker is a root mount failure ('$KT_BOOT_MARK'): only kernel boot is proven, userspace was not reached; pass --initrd for a full guest"
            ;;
    esac
}

# kvmtool_wait_boot <pid> <log> <timeout-s>
# Poll for the kernel boot marker (KT_BOOT_ERE; it also matches a root mount
# failure, so it proves the kernel booted, not userspace). Sets KT_BOOT_MARK to
# the matched line and KT_BOOT_MS to the wait
# until the marker (monotonic). Returns 0 reached, 1 lkvm exited first, 2 timeout.
kvmtool_wait_boot() {
    kt_t0=$(get_monotonic_ms)
    kt_limit=$(($3 * 1000))
    kvmtool_poll_init
    kt_bstep=$KT_STEP
    while :; do
        KT_BOOT_MS=$(($(get_monotonic_ms) - kt_t0))
        if grep -Eq "$KT_BOOT_ERE" "$2" 2>/dev/null; then
            KT_BOOT_MARK=$(grep -Em 1 "$KT_BOOT_ERE" "$2" | cut -c1-100)
            kvmtool_warn_mark
            return 0
        fi
        if ! kill -0 "$1" 2>/dev/null; then
            if grep -Eq "$KT_BOOT_ERE" "$2" 2>/dev/null; then
                KT_BOOT_MARK=$(grep -Em 1 "$KT_BOOT_ERE" "$2" | cut -c1-100)
                kvmtool_warn_mark
                return 0
            fi
            return 1
        fi
        if [ "$KT_BOOT_MS" -ge "$kt_limit" ]; then
            return 2
        fi
        sleep "$kt_bstep"
    done
}

# kvmtool_run_bounded <log> <timeout-s> <cmd...>
# Run a command that must terminate by itself. Prints the argv, sets
# KT_EXIT_RC. Returns 0 when it exited in time, 1 when it had to be killed.
kvmtool_run_bounded() {
    kt_blog=$1
    kt_bt=$2
    shift 2
    log_info "CMD: $* (timeout ${kt_bt}s)"
    "$@" >"$kt_blog" 2>&1 &
    kt_bpid=$!
    if kvmtool_wait_exit "$kt_bpid" "$kt_bt"; then
        wait "$kt_bpid" 2>/dev/null
        KT_EXIT_RC=$?
        return 0
    fi
    kill -KILL "$kt_bpid" 2>/dev/null || true
    wait "$kt_bpid" 2>/dev/null
    KT_EXIT_RC=$?
    return 1
}

# kvmtool_stop <name> <pid> <timeout-s>
# Ask lkvm to stop the guest (lkvm stop), then TERM, then KILL. Sets
# KT_EXIT_RC to the lkvm exit status and returns 0 when no signal was needed,
# 1 for TERM, 2 for KILL.
kvmtool_stop() {
    kt_how=0
    if kill -0 "$2" 2>/dev/null; then
        "$KT_BIN" stop --name "$1" >/dev/null 2>&1 || true
        kvmtool_wait_exit "$2" "$3" || {
            kt_how=1
            kill -TERM "$2" 2>/dev/null || true
            kvmtool_wait_exit "$2" 5 || {
                kt_how=2
                kill -KILL "$2" 2>/dev/null || true
                kvmtool_wait_exit "$2" 5 || true
            }
        }
    fi
    wait "$2" 2>/dev/null
    KT_EXIT_RC=$?
    return "$kt_how"
}

# kvmtool_poll_interval: print the poll step, KT_POLL when set and accepted by
# sleep, else 0.1 when sleep takes fractions, else 1 (BusyBox without them).
kvmtool_poll_interval() {
    if [ -z "${KT_STEP:-}" ]; then
        if [ -n "${KT_POLL:-}" ] && sleep "$KT_POLL" 2>/dev/null; then
            KT_STEP=$KT_POLL
        elif sleep 0.1 2>/dev/null; then
            KT_STEP=0.1
        else
            KT_STEP=1
        fi
    fi
    printf '%s\n' "$KT_STEP"
}

# kvmtool_poll_init: probe once in the current shell so KT_STEP is cached and
# later calls in command substitutions fork no sleep.
kvmtool_poll_init() {
    kvmtool_poll_interval >/dev/null
}

# kvmtool_wait_exit <pid> <timeout-s>
# Sub-second polling with the monotonic millisecond clock, so KT_STOP_MS keeps
# that resolution (1 s on a sleep without fractions).
kvmtool_wait_exit() {
    kt_t0=$(get_monotonic_ms)
    kt_wlimit=$(($2 * 1000))
    kvmtool_poll_init
    kt_step=$KT_STEP
    while kill -0 "$1" 2>/dev/null; do
        kt_now=$(get_monotonic_ms)
        if [ $((kt_now - kt_t0)) -ge "$kt_wlimit" ]; then
            return 1
        fi
        sleep "$kt_step"
    done
    return 0
}

# kvmtool_vcpus <log>: print the CPU count the guest kernel reported.
kvmtool_vcpus() {
    sed -n 's/.*smp: Brought up [0-9]* node[s]*, \([0-9]*\) CPU.*/\1/p' "$1" 2>/dev/null | tail -n 1
}

# kvmtool_tail <log> [lines]: bounded console evidence for a FAIL or SKIP.
kvmtool_tail() {
    log_info "---- last ${2:-25} line(s) of $1 ($(wc -l <"$1" 2>/dev/null || echo 0) total) ----"
    tail -n "${2:-25}" "$1" 2>/dev/null | cut -c1-200
    log_info "---- end of $1 ----"
}

# kvmtool_count <name>: number of running lkvm processes started with --name <name>.
kvmtool_count() {
    kt_n=0
    for kt_p in /proc/[0-9]*; do
        [ -r "$kt_p/cmdline" ] || continue
        kt_cl=$(tr '\000' ' ' <"$kt_p/cmdline" 2>/dev/null || true)
        case "$kt_cl" in
            *" run "*"--name $1 "*) kt_n=$((kt_n + 1)) ;;
        esac
    done
    printf '%s\n' "$kt_n"
}

# kvmtool_fdcount <pid> / kvmtool_threads <pid>
kvmtool_fdcount() {
    kt_fd=0
    for kt_f in /proc/"$1"/fd/*; do
        [ -e "$kt_f" ] && kt_fd=$((kt_fd + 1))
    done
    printf '%s\n' "$kt_fd"
}

# KVM error lines: the kvm_kernel_log_faults rule (lib_kvm.sh), kept here so
# the scan can print which rule counted each line.
KT_FAULT_ERE='(^|[^[:alnum:]_])kvm([[:space:]]+\[[0-9]+\])?:.*(error|fail|invalid|unexpected|bug)'
KT_FAULT_FIRST=""

# kvmtool_kernel_faults <mark> <outdir>: scan the kernel log window since <mark>
# for KVM faults with the kvm_kernel_log_faults rules: kvm-prefixed error lines
# and oops/WARN blocks attributed to kvm or vgic. Console: [KVM-FAULT-SCAN]
# parameters (source, window, lines read, patterns, benign rule), each counted
# line with the rule it matched ([KVM-FAULT-ERROR], [KVM-FAULT-BLOCK]) and a
# collected/benign/counted summary. Sets KT_FAULT_FIRST to the first counted
# line for the FAIL reason. Returns 0 when a KVM fault was found.
kvmtool_kernel_faults() {
    KT_FAULT_FIRST=""
    kt_win="$2/kernel-window.log"
    kt_faults="$2/kvm-faults.log"
    kt_heads="$2/kvm-fault-heads.log"
    log_info "[KVM-FAULT-SCAN] source=dmesg window='lines after mark ${1:-<none>}' (kernel_log_since) window_log=$kt_win"
    if ! kernel_log_since "$1" "$kt_win" >/dev/null 2>&1; then
        log_warn "[KVM-FAULT-SCAN] kernel log window unavailable (status=${KERNEL_LOG_SINCE_STATUS:-unknown}), KVM faults not checked"
        return 1
    fi
    kt_read=$(awk 'END { print NR }' "$kt_win" 2>/dev/null)
    log_info "[KVM-FAULT-SCAN] lines_read=${kt_read:-0} error_pattern='$KT_FAULT_ERE' (case-insensitive)"
    log_info "[KVM-FAULT-SCAN] fault_regex='kvm|vgic' (fault blocks: kernel_log_filter_faults, kvm or vgic in a header or stack symbol) fault_header_regex='$KERNEL_FAULT_HEADER_ERE'"
    log_info "[KVM-FAULT-SCAN] benign_regex=none (no collected line is dropped as benign)"
    grep -Ei "$KT_FAULT_ERE" "$kt_win" >"$kt_faults" 2>/dev/null || true
    kt_counted=$(awk 'END { print NR }' "$kt_faults" 2>/dev/null)
    : >"$kt_heads"
    kernel_log_filter_faults "$kt_win" 'kvm|vgic' "" "" "" "$kt_heads" >>"$kt_faults" 2>/dev/null || true
    kt_total=$(awk 'END { print NR }' "$kt_faults" 2>/dev/null)
    kt_flines=$(( ${kt_total:-0} - ${kt_counted:-0} ))
    kt_blocks=0
    if [ "$kt_flines" -gt 0 ]; then
        kt_blocks=$(awk 'END { print NR }' "$kt_heads" 2>/dev/null)
        case "$kt_blocks" in ''|*[!0-9]*|0) kt_blocks=1 ;; esac
    fi
    if [ "${kt_counted:-0}" -gt 0 ]; then
        kernel_log_scan_annotate KVM-FAULT-ERROR pattern "$kt_faults" 50 "$KT_FAULT_ERE" 1 "$kt_counted"
    fi
    if [ "$kt_flines" -gt 0 ]; then
        kt_hdr=${KERNEL_FAULT_HEADER_ERE#\(}
        kt_hdr=${kt_hdr%\)}
        kernel_log_scan_annotate KVM-FAULT-BLOCK 'header?' "$kt_faults" 50 "$kt_hdr" "$(( ${kt_counted:-0} + 1 ))"
    fi
    kt_verdict=clean
    [ -s "$kt_faults" ] && kt_verdict=faults
    log_info "[KVM-FAULT-SCAN] summary: collected=${kt_counted:-0} benign=0 counted=${kt_counted:-0} fault_blocks=$kt_blocks (fault_lines=$kt_flines) faults_log=$kt_faults verdict=$kt_verdict"
    if [ -s "$kt_faults" ]; then
        KT_FAULT_FIRST=$(sed -n '1{s/<LAVA_/< LAVA_/g;p;q;}' "$kt_faults" 2>/dev/null | cut -c1-300)
        log_fail "[KVM-FAULT-SCAN] first counted: $KT_FAULT_FIRST"
        return 0
    fi
    return 1
}

# kvmtool_stats "<numbers>": print min median max.
kvmtool_stats() {
    printf '%s\n' "$1" | tr ' ' '\n' | sed '/^$/d' | sort -n | awk '{a[NR]=$1} END {if (NR==0) {print "0 0 0"; exit} m=(NR%2)?a[(NR+1)/2]:int((a[NR/2]+a[NR/2+1])/2); print a[1], m, a[NR]}'
}

# kvmtool_common_opt <opt> <value>: shared options. Returns 0 consumed (KT_SHIFT=2),
# 1 not a common option, 2 invalid value.
kvmtool_common_opt() {
    KT_SHIFT=2
    case "$1" in
        --lkvm|--kernel|--initrd|--cmdline|--cpus|--mem-mb|--boot-timeout|--stop-timeout)
            [ $# -ge 2 ] || return 2
            case "$1" in
                --lkvm) KT_BIN_OPT="$2" ;;
                --kernel) KT_KERNEL="$2" ;;
                --initrd) KT_INITRD="$2" ;;
                --cmdline) KT_CMDLINE="$2" ;;
                --cpus) kvmtool_min_uint "$2" 1 || return 2; KT_CPUS="$2" ;;
                --mem-mb) kvmtool_min_uint "$2" 64 || return 2; KT_MEM="$2" ;;
                --boot-timeout) kvmtool_min_uint "$2" 1 || return 2; KT_BOOT_TIMEOUT="$2" ;;
                --stop-timeout) kvmtool_min_uint "$2" 1 || return 2; KT_STOP_TIMEOUT="$2" ;;
            esac
            return 0
            ;;
    esac
    return 1
}
KT_BIN_OPT=""
KT_CPUS=1
KT_MEM=128
KT_BOOT_TIMEOUT=120
KT_STOP_TIMEOUT=20
KT_SHIFT=2

# kvmtool_env_defaults: take the guest settings from the environment, so the
# YAML params and a standalone run behave the same.
kvmtool_env_defaults() {
    KT_KERNEL="${GUEST_KERNEL:-}"
    KT_INITRD="${GUEST_INITRAMFS:-}"
    KT_BIN_OPT="${LKVM:-}"
    if [ -n "${GUEST_CMDLINE:-}" ]; then
        KT_CMDLINE="$GUEST_CMDLINE"
    fi
    if [ -n "${GUEST_VCPUS:-}" ]; then
        KT_CPUS="$GUEST_VCPUS"
    fi
    if [ -n "${GUEST_MEM_MB:-}" ]; then
        KT_MEM="$GUEST_MEM_MB"
    fi
}
