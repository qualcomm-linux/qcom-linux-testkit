#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# shellcheck disable=SC2034 # Variables are consumed by the sourcing runners.

# Helpers for libvirt/virsh domain lifecycle suites on a KVM host.
# Callers source functestlib.sh first. Every helper is POSIX sh.

LV_URI="${LV_URI:-qemu:///system}"
LV_PREFIX="tklv"
LV_DOMAINS=""
LV_STUB_KERNEL=""
LV_LOAD_PIDS=""
LV_SKIP_REASON=""
LV_SHIFT=1
LV_DMESG_BASE=0

# lv_is_uint <value>
# Returns 0 when the value is a non-empty decimal number.
lv_is_uint() {
    case "$1" in
        ""|*[!0-9]*) return 1 ;;
    esac
    return 0
}

# lv_min_uint <value> <minimum>
# Returns 0 when the value is a decimal number at or above the minimum.
lv_min_uint() {
    if ! lv_is_uint "$1"; then
        return 1
    fi
    [ "$1" -ge "$2" ]
}

# lv_virsh <virsh arguments...>
# Run virsh against the configured connection URI.
lv_virsh() {
    virsh -c "$LV_URI" "$@"
}

# lv_cmd_line <label> <virsh arguments...>
# Print the rerunnable virsh command line of a step before it runs.
lv_cmd_line() {
    lv_cl_label="$1"
    shift
    log_info "cmd[$lv_cl_label]: virsh -c $LV_URI $*"
}

# lv_try <log> <virsh arguments...>
# Run virsh with its output kept in <log>, printing nothing (for loops whose
# command line is printed once with lv_cmd_line). Sets LV_RC and, on a
# non-zero status, LV_ERR to "rc=N: <first output line>"; returns LV_RC.
lv_try() {
    lv_try_log="$1"
    shift
    lv_virsh "$@" >"$lv_try_log" 2>&1
    LV_RC=$?
    LV_ERR=""
    if [ "$LV_RC" -ne 0 ]; then
        LV_ERR=$(sed -n '/[^[:space:]]/{p;q;}' "$lv_try_log" | cut -c1-200)
        LV_ERR="rc=$LV_RC${LV_ERR:+: $LV_ERR}"
    fi
    return "$LV_RC"
}

# lv_now_ms
# Print milliseconds from /proc/uptime (builtins only, no fork per sample).
lv_now_ms() {
    read -r lv_up _ </proc/uptime || return 1
    lv_int=${lv_up%%.*}
    lv_frac=${lv_up#*.}00
    lv_frac=${lv_frac%"${lv_frac#???}"}
    printf '%s\n' "$((lv_int * 1000 + 1${lv_frac} - 1000))"
}

# lv_common_opt <args...>
# Parse one option shared by all libvirt suites. Sets LV_SHIFT.
# Returns 0 when consumed, 1 when not a common option, 2 on a missing or
# non-numeric value.
lv_common_opt() {
    case "$1" in
        --uri|--kernel|--rootfs|--cmdline|--mem-mb|--vcpus|--running-timeout|--hold-sec)
            [ $# -ge 2 ] || return 2
            case "$1" in
                --uri) LV_URI="$2" ;;
                --kernel) GUEST_KERNEL="$2" ;;
                --rootfs) GUEST_ROOTFS="$2" ;;
                --cmdline) GUEST_CMDLINE="$2" ;;
                --mem-mb) lv_min_uint "$2" 64 || return 2; GUEST_MEM_MB="$2" ;;
                --vcpus) lv_min_uint "$2" 1 || return 2; GUEST_VCPUS="$2" ;;
                --running-timeout) lv_min_uint "$2" 1 || return 2; RUNNING_TIMEOUT="$2" ;;
                --hold-sec) lv_is_uint "$2" || return 2; HOLD_SEC="$2" ;;
            esac
            LV_SHIFT=2
            return 0
            ;;
    esac
    return 1
}

# lv_kernel_format FILE
# Print arm64-image, gzip or unknown from the file magic (ARM\x64 at offset 56,
# or a gzip header). EFI zboot and other containers print unknown.
lv_kernel_format() {
    lv_m=$(od -An -tx1 -j56 -N4 "$1" 2>/dev/null | tr -d ' \n')
    if [ "$lv_m" = "41524d64" ]; then
        printf '%s\n' arm64-image
        return 0
    fi
    lv_m=$(od -An -tx1 -N2 "$1" 2>/dev/null | tr -d ' \n')
    if [ "$lv_m" = "1f8b" ]; then
        printf '%s\n' gzip
        return 0
    fi
    printf '%s\n' unknown
}

# lv_make_stub_kernel
# Write a 4 KiB arm64 Image (64-byte header with "ARM\x64" magic, code0 = "b 64",
# code1 = "b .", text_offset 0x80000, image_size 4096) into LV_STUB_DIR and set
# LV_STUB_KERNEL. Returns 1 when the file cannot be written.
# The code at offset 64 keeps the vCPU busy in a delay loop (so vCPU time
# accumulates) and between delays checks the power-button line of the QEMU virt
# machine that lv_write_xml defines: unless firmware is loaded with ACPI (this
# is a direct kernel boot) QEMU wires the power button to PL061 GPIO line 3 at
# 0x09030000 (hw/arm/virt.c VIRT_GPIO, create_gpio_devices) and raises it for
# 100 ms of guest time on virsh shutdown or reboot (hw/gpio/gpio_key.c). With
# the guest MMU and caches off, instruction fetch can be non-cacheable (CPUs
# without stage-2 FWB), which stretches the delay between two reads past that
# pulse, so a level read of GPIODATA misses presses. The stub therefore reads
# the raw interrupt status GPIORIS (offset 0x414): with the reset configuration
# (GPIOIS, GPIOIBE and GPIOIEV 0) PL061 latches the falling edge at the end of
# the pulse there (hw/gpio/pl061.c pl061_update) until the guest clears it, so
# a press is seen however late the stub polls. The delay is 0x100000 loop
# iterations, a poll every few milliseconds with caches and well below a
# second without, far inside the suites' reaction budget. The stub then calls
# PSCI SYSTEM_OFF (0x84000008) through HVC, which KVM reports to QEMU as a
# guest shutdown, so the guest reacts to every shutdown request.
#   40: movz x1, #0x0903, lsl #16     44: movz x3, #0x10, lsl #16
#   48: subs x3, x3, #1 / b.ne 48     50: ldr w2, [x1, #0x414] / tbz w2, #3, 44
#   58: x0 = 0x84000008 / hvc #0 / b 44
lv_make_stub_kernel() {
    lv_sd=${LV_STUB_DIR:-/var/lib/libvirt/images}
    mkdir -p "$lv_sd" 2>/dev/null || return 1
    LV_STUB_KERNEL="$lv_sd/qcom-testkit-stub-Image.$$"
    {
        printf '\020\000\000\024\000\000\000\024'
        printf '\000\000\010\000\000\000\000\000'
        printf '\000\020\000\000\000\000\000\000'
        dd if=/dev/zero bs=32 count=1 2>/dev/null
        printf 'ARM\144\000\000\000\000'
        printf '\141\040\241\322\003\002\240\322\143\004\000\361\341\377\377\124'
        printf '\042\024\104\271\202\377\037\066\000\001\200\322\000\200\260\362'
        printf '\002\000\000\324\370\377\377\027'
        dd if=/dev/zero bs=3992 count=1 2>/dev/null
    } >"$LV_STUB_KERNEL" 2>/dev/null || { rm -f "$LV_STUB_KERNEL"; LV_STUB_KERNEL=""; return 1; }
    chmod 644 "$LV_STUB_KERNEL" 2>/dev/null || true
    [ -s "$LV_STUB_KERNEL" ] || { rm -f "$LV_STUB_KERNEL"; LV_STUB_KERNEL=""; return 1; }
    return 0
}

# lv_find_assets
# Resolve GUEST_KERNEL (and optional GUEST_ROOTFS) from options or the image.
# Order: --kernel, the image guest-kernel paths, the host kernel, then the
# built-in stub. With LV_PREFER_STUB=1 and neither --kernel nor --rootfs given
# the stub is used directly.
# Returns 0 when a kernel is usable, 1 otherwise (LV_SKIP_REASON is set), 2
# when the stub required by LV_PREFER_STUB cannot be written (LV_FAIL_REASON).
lv_find_assets() {
    lv_search=1
    if [ -z "${GUEST_KERNEL:-}" ] && [ -z "${GUEST_ROOTFS:-}" ] && [ "${LV_PREFER_STUB:-0}" = 1 ]; then
        # The caller judges the guest's own reaction: a kernel found on the
        # image or host without a rootfs panics at root mount and ends by
        # itself, which looks like a reaction. Use the built-in stub.
        lv_search=0
        printf '%s\n' "[INFO] no --kernel and no --rootfs given: using the built-in stub guest instead of an image or host kernel that would panic without a rootfs"
    fi
    if [ -z "${GUEST_KERNEL:-}" ] && [ "$lv_search" = 1 ]; then
        for lv_c in /var/lib/libvirt/images/Image /var/lib/libvirt/images/vmlinuz \
                    /var/lib/libvirt/boot/Image /usr/share/qcom-kvm/Image \
                    /usr/share/kvm-guest/Image /opt/kvm-guest/Image; do
            if [ -f "$lv_c" ]; then
                GUEST_KERNEL="$lv_c"
                break
            fi
        done
    fi
    if [ -z "${GUEST_KERNEL:-}" ] && [ "$lv_search" = 1 ]; then
        # Fallback: boot the running host kernel as the guest. The libvirt
        # lifecycle (define/start/autostart/destroy/undefine) only needs QEMU to
        # reach the running state, not a guest userspace.
        lv_rel=$(uname -r 2>/dev/null || true)
        lv_boot=${LV_BOOT_DIR:-/boot}
        lv_mods=${LV_MODULES_DIR:-/lib/modules}
        for lv_c in "$lv_boot/Image" "$lv_boot/Image-$lv_rel" "$lv_boot/vmlinuz-$lv_rel" "$lv_boot/vmlinuz" \
                    "$lv_mods/$lv_rel/Image" "$lv_mods/$lv_rel/vmlinuz"; do
            if [ -f "$lv_c" ] && [ -s "$lv_c" ]; then
                lv_fmt=$(lv_kernel_format "$lv_c")
                if [ "$lv_fmt" = "unknown" ]; then
                    printf '%s\n' "[INFO] host kernel candidate $lv_c has no arm64 Image or gzip magic (format unknown); not usable for QEMU -kernel, skipping"
                    continue
                fi
                GUEST_KERNEL="$lv_c"
                printf '%s\n' "[INFO] no dedicated guest kernel; using host kernel $lv_c (format $lv_fmt) as direct-boot guest kernel"
                break
            fi
        done
    fi
    if [ -z "${GUEST_KERNEL:-}" ]; then
        # Last resort: synthesize the minimal arm64 Image of lv_make_stub_kernel
        # (a delay loop polling the latched PL061 power-button edge, PSCI
        # SYSTEM_OFF on a press). libvirt and QEMU accept it as a direct-boot
        # kernel and the guest vCPU stays busy in the running state until a
        # shutdown or reboot request.
        if lv_make_stub_kernel; then
            GUEST_KERNEL="$LV_STUB_KERNEL"
            printf '%s\n' "[INFO] using the built-in stub arm64 Image $GUEST_KERNEL (delay loop, PL061 power-button latch, PSCI SYSTEM_OFF)"
        fi
    fi
    if [ -z "${GUEST_KERNEL:-}" ] && [ "$lv_search" = 0 ]; then
        # The test owns this asset: a stub it cannot write is its own failure.
        LV_FAIL_REASON="the built-in stub guest Image could not be written to ${LV_STUB_DIR:-/var/lib/libvirt/images} (needed without --kernel and --rootfs)"
        return 2
    fi
    if [ -z "${GUEST_KERNEL:-}" ]; then
        LV_SKIP_REASON="no guest kernel image provided (--kernel/GUEST_KERNEL) or found in the image search paths or host /boot (Image, vmlinuz), and the built-in stub could not be written to ${LV_STUB_DIR:-/var/lib/libvirt/images}"
        return 1
    fi
    if [ ! -r "$GUEST_KERNEL" ] || [ ! -s "$GUEST_KERNEL" ]; then
        LV_SKIP_REASON="guest kernel $GUEST_KERNEL is not a readable non-empty file"
        return 1
    fi
    if [ -z "${GUEST_ROOTFS:-}" ]; then
        for lv_c in /var/lib/libvirt/images/rootfs.cpio.gz /var/lib/libvirt/images/rootfs.img \
                    /var/lib/libvirt/images/rootfs.ext4 /usr/share/qcom-kvm/rootfs.img \
                    /usr/share/kvm-guest/rootfs.img /opt/kvm-guest/rootfs.img; do
            if [ -f "$lv_c" ]; then
                GUEST_ROOTFS="$lv_c"
                break
            fi
        done
    fi
    if [ -n "${GUEST_ROOTFS:-}" ] && [ ! -r "$GUEST_ROOTFS" ]; then
        LV_SKIP_REASON="guest rootfs $GUEST_ROOTFS is not readable"
        return 1
    fi
    return 0
}

# lv_prereq
# Gate shared by every suite. Returns 0 when ready; 1 sets LV_SKIP_REASON for a
# provider proven absent; 2 sets LV_FAIL_REASON for a present but broken one.
lv_prereq() {
    LV_SKIP_REASON=""
    LV_FAIL_REASON=""
    if ! command -v virsh >/dev/null 2>&1; then
        LV_SKIP_REASON="virsh is not installed on the image"
        return 1
    fi
    if [ ! -e "${LV_KVM_DEV:-/dev/kvm}" ]; then
        LV_SKIP_REASON="/dev/kvm is absent (KVM unavailable, for example a Gunyah hypervisor image)"
        return 1
    fi
    if [ ! -c "${LV_KVM_DEV:-/dev/kvm}" ] || [ ! -r "${LV_KVM_DEV:-/dev/kvm}" ] || [ ! -w "${LV_KVM_DEV:-/dev/kvm}" ]; then
        LV_FAIL_REASON="/dev/kvm exists but is not a usable character device"
        return 2
    fi
    lv_find_assets
    lv_fa_rc=$?
    if [ "$lv_fa_rc" -ne 0 ]; then
        return "$lv_fa_rc"
    fi
    lv_uri_out=/dev/null
    if [ -n "${LV_EVID:-}" ] && [ -d "$LV_EVID" ]; then
        lv_uri_out="$LV_EVID/virsh_uri.txt"
    fi
    if ! lv_virsh uri >"$lv_uri_out" 2>&1; then
        if ! pgrep -x libvirtd >/dev/null 2>&1 && ! pgrep -x virtqemud >/dev/null 2>&1; then
            LV_SKIP_REASON="libvirt daemon (libvirtd/virtqemud) is not running and $LV_URI is unreachable"
            return 1
        fi
        LV_FAIL_REASON="libvirt daemon is running but virsh cannot connect to $LV_URI"
        return 2
    fi
    return 0
}

# lv_uuid
# Print a fresh UUID.
lv_uuid() {
    if [ -r /proc/sys/kernel/random/uuid ]; then
        cat /proc/sys/kernel/random/uuid
    else
        return 1
    fi
}

# lv_new_name <tag>
# Print a unique domain name owned by this run.
lv_new_name() {
    printf '%s-%s-%s\n' "$LV_PREFIX" "$$" "$1"
}

# lv_write_xml <file> <name> <uuid> [mem-mb]
# Write a minimal direct-kernel-boot aarch64 domain definition.
lv_write_xml() {
    lv_mem="${4:-${GUEST_MEM_MB:-256}}"
    {
        printf "<domain type='kvm'>\n"
        printf "  <name>%s</name>\n  <uuid>%s</uuid>\n" "$2" "$3"
        printf "  <memory unit='MiB'>%s</memory>\n" "$lv_mem"
        printf "  <vcpu>%s</vcpu>\n" "${GUEST_VCPUS:-1}"
        printf "  <os>\n    <type arch='%s' machine='virt'>hvm</type>\n" "$(uname -m)"
        printf "    <kernel>%s</kernel>\n" "$GUEST_KERNEL"
        case "${GUEST_ROOTFS:-}" in
            *.cpio|*.cpio.gz|*.cpio.xz|*.cpio.zst|*.cpio.bz2|*initrd*|*initramfs*)
                printf "    <initrd>%s</initrd>\n" "$GUEST_ROOTFS" ;;
        esac
        lv_cmd="${GUEST_CMDLINE:-}"
        if [ -z "$lv_cmd" ]; then
            lv_cmd="console=ttyAMA0 earlycon panic=-1"
            # A raw disk rootfs is attached read-only as virtio vda: name it as root.
            case "${GUEST_ROOTFS:-}" in
                ""|*.cpio|*.cpio.gz|*.cpio.xz|*.cpio.zst|*.cpio.bz2|*initrd*|*initramfs*) ;;
                *) lv_cmd="$lv_cmd root=/dev/vda ro" ;;
            esac
        fi
        printf "    <cmdline>%s</cmdline>\n  </os>\n" "$lv_cmd"
        printf "  <features><gic version='host'/></features>\n"
        printf "  <cpu mode='host-passthrough'/>\n"
        printf "  <on_poweroff>destroy</on_poweroff>\n  <on_reboot>destroy</on_reboot>\n  <on_crash>destroy</on_crash>\n"
        printf "  <devices>\n    <console type='pty'/>\n"
        case "${GUEST_ROOTFS:-}" in
            ""|*.cpio|*.cpio.gz|*.cpio.xz|*.cpio.zst|*.cpio.bz2|*initrd*|*initramfs*) ;;
            *)
                printf "    <disk type='file' device='disk'>\n      <driver name='qemu' type='raw'/>\n"
                printf "      <source file='%s'/>\n      <target dev='vda' bus='virtio'/>\n      <readonly/>\n    </disk>\n" "$GUEST_ROOTFS"
                ;;
        esac
        printf "  </devices>\n</domain>\n"
    } >"$1"
}

# lv_track <name> / lv_untrack <name>
# Register a domain for cleanup.
lv_track() {
    LV_DOMAINS="$LV_DOMAINS $1"
}

# lv_field <domain> <dominfo field>
# Print one dominfo value.
lv_field() {
    lv_virsh dominfo "$1" 2>/dev/null | awk -F: -v k="$2" '
        $1 == k { sub(/^[^:]*:[ \t]*/, ""); print; exit }'
}

# lv_state <domain>
# Print domstate, or nothing when the domain does not exist.
lv_state() {
    lv_virsh domstate "$1" 2>/dev/null | sed -n '1p'
}

# lv_wait_state <domain> <state> <timeout-seconds>
# Poll until domstate equals the state. Returns 0 or 1 on timeout.
lv_wait_state() {
    lv_w=0
    while [ "$lv_w" -lt "$3" ]; do
        if [ "$(lv_state "$1")" = "$2" ]; then
            return 0
        fi
        sleep 1
        lv_w=$((lv_w + 1))
    done
    [ "$(lv_state "$1")" = "$2" ]
}

# lv_exists <domain>
# Return 0 when the domain is known to libvirt (active or defined).
lv_exists() {
    lv_virsh dominfo "$1" >/dev/null 2>&1
}

# lv_autostart_link <domain>
# Print the autostart link path libvirt keeps for a system QEMU domain.
lv_autostart_link() {
    printf '%s/%s.xml\n' "${LV_AUTOSTART_DIR:-/etc/libvirt/qemu/autostart}" "$1"
}

# lv_cleanup_domains
# Destroy, unautostart and undefine every tracked domain. A domain that is
# already gone counts as clean. Returns 1 when a domain survives.
lv_cleanup_domains() {
    lv_rc=0
    for lv_d in $LV_DOMAINS; do
        if lv_exists "$lv_d"; then
            lv_virsh destroy "$lv_d" >/dev/null 2>&1 || true
            lv_virsh autostart --disable "$lv_d" >/dev/null 2>&1 || true
            lv_virsh undefine --nvram "$lv_d" >/dev/null 2>&1 ||
                lv_virsh undefine "$lv_d" >/dev/null 2>&1 || true
            if lv_exists "$lv_d"; then
                log_warn "cleanup: domain $lv_d still defined"
                lv_rc=1
            fi
        fi
    done
    LV_DOMAINS=""
    return "$lv_rc"
}

# lv_stop_load
# Stop background CPU load started by lv_start_load.
lv_stop_load() {
    for lv_p in $LV_LOAD_PIDS; do
        kill "$lv_p" 2>/dev/null || true
        wait "$lv_p" 2>/dev/null || true
    done
    LV_LOAD_PIDS=""
}

# lv_start_load <workers>
# Start busy-loop workers as realistic host background load.
lv_start_load() {
    lv_n=0
    while [ "$lv_n" -lt "$1" ]; do
        ( while :; do :; done ) &
        LV_LOAD_PIDS="$LV_LOAD_PIDS $!"
        lv_n=$((lv_n + 1))
    done
}

# lv_dmesg_mark
# Remember the kernel log length before the test body.
lv_dmesg_mark() {
    LV_DMESG_MARKER="lv-dmesg-mark-$$-$(date +%s 2>/dev/null)"
    if ! printf '%s\n' "$LV_DMESG_MARKER" >/dev/kmsg 2>/dev/null; then
        LV_DMESG_MARKER=""
    fi
    LV_DMESG_BASE=$(dmesg 2>/dev/null | wc -l | tr -d '[:space:]')
    [ -n "$LV_DMESG_BASE" ] || LV_DMESG_BASE=0
}

# lv_dmesg_check <evidence-dir>
# Scan only kernel log lines added since the mark, and only KVM/vGIC/EL2 lines
# carrying a fault word. Prints the window, the patterns, every benign and
# counted line (bounded) and the collected/benign/counted summary; sets
# LV_DMESG_FIRST to the first counted line. Returns 0 clean, 1 faults found,
# 2 log unreadable.
lv_dmesg_check() {
    mkdir -p "$1" || return 2
    if ! dmesg >"$1/dmesg_after.log" 2>"$1/dmesg_access.log"; then
        return 2
    fi
    lv_mline=""
    if [ -n "${LV_DMESG_MARKER:-}" ]; then
        lv_mline=$(grep -n -F "$LV_DMESG_MARKER" "$1/dmesg_after.log" | tail -n 1 | cut -d: -f1)
    fi
    if [ -n "$lv_mline" ]; then
        # The unique marker survives ring-buffer wrap: scan only what follows it.
        tail -n +"$((lv_mline + 1))" "$1/dmesg_after.log" >"$1/dmesg_new.log"
    else
        lv_total=$(wc -l <"$1/dmesg_after.log" | tr -d '[:space:]')
        if [ "${lv_total:-0}" -lt "$LV_DMESG_BASE" ]; then
            # Wrapped without a marker: the whole retained log is the only window.
            LV_DMESG_BASE=0
        fi
        tail -n +"$((LV_DMESG_BASE + 1))" "$1/dmesg_after.log" >"$1/dmesg_new.log"
    fi
    echo "dmesg window: marker=${LV_DMESG_MARKER:-none} marker_line=${lv_mline:-none} base=$LV_DMESG_BASE new_lines=$(wc -l <"$1/dmesg_new.log" | tr -d '[:space:]')"
    lv_scope='(^|[^[:alnum:]_])(kvm|vgic|gicv[0-9]*|el2)([^[:alnum:]_]|$)'
    lv_fault='error|fail|warn|bug|oops|unhandled|panic|call trace|abort'
    echo "dmesg scan: source=dmesg (lines added in the window above) collect='$lv_scope' count='$lv_fault' (case-insensitive); collected lines without a fault word are benign"
    grep -Ei "$lv_scope" "$1/dmesg_new.log" >"$1/dmesg_scope.log" || true
    grep -Ei "$lv_fault" "$1/dmesg_scope.log" >"$1/dmesg_faults.log" || true
    grep -viE "$lv_fault" "$1/dmesg_scope.log" >"$1/dmesg_benign.log" || true
    lv_n_all=$(wc -l <"$1/dmesg_scope.log" | tr -d '[:space:]')
    lv_n_benign=$(wc -l <"$1/dmesg_benign.log" | tr -d '[:space:]')
    lv_n_counted=$(wc -l <"$1/dmesg_faults.log" | tr -d '[:space:]')
    sed -n '1,20p' "$1/dmesg_benign.log" | sed 's/^/    benign (KVM line, no fault word): /'
    if [ "$lv_n_benign" -gt 20 ]; then
        echo "    ... $((lv_n_benign - 20)) more benign line(s) not shown"
    fi
    sed -n '1,40p' "$1/dmesg_faults.log" | sed 's/^/    counted (KVM line with a fault word): /'
    if [ "$lv_n_counted" -gt 40 ]; then
        echo "    ... $((lv_n_counted - 40)) more counted line(s) not shown"
    fi
    echo "dmesg scan summary: collected=$lv_n_all benign=$lv_n_benign counted=$lv_n_counted"
    LV_DMESG_FIRST=$(sed -n '1p' "$1/dmesg_faults.log" | cut -c1-200)
    if [ -s "$1/dmesg_faults.log" ]; then
        return 1
    fi
    return 0
}

# lv_record_dmesg <evidence-dir>
# Scan the kernel log added since lv_dmesg_mark and record one PASS, FAIL
# (naming the first counted line) or SKIP (log unreadable) result.
lv_record_dmesg() {
    lv_dmesg_check "$1/dmesg"
    lv_rd_rc=$?
    if [ "$lv_rd_rc" -eq 0 ]; then
        test_result_record PASS "no KVM/vGIC/EL2 faults in kernel log lines added during the test"
    elif [ "$lv_rd_rc" -eq 1 ]; then
        test_result_record FAIL "KVM/vGIC/EL2 fault line(s) in dmesg added during the test, first: $LV_DMESG_FIRST"
    else
        test_result_record SKIP "kernel log unreadable, KVM fault scan not performed"
    fi
}

# lv_stats <file-with-one-number-per-line>
# Print "count median min max" of the numbers.
lv_stats() {
    sort -n "$1" | awk '
        { v[NR] = $1 }
        END {
            if (NR == 0) { print "0 0 0 0"; exit }
            m = (NR % 2) ? v[(NR + 1) / 2] : (v[NR / 2] + v[NR / 2 + 1]) / 2
            printf "%d %.0f %d %d\n", NR, m, v[1], v[NR]
        }'
}

# lv_define_start <name> <xml>
# Define and start one domain, tracking it. Prints nothing; returns the first
# failing virsh status.
lv_define_start() {
    lv_virsh define "$2" >/dev/null 2>&1 || return 1
    lv_virsh start "$1" >/dev/null 2>&1 || return 2
    return 0
}

# lv_step <label> <command...>
# Print the command line, run it, keep its output under $LV_EVID/<label>.log
# and print the exit status with the first output lines. Sets LV_RC and
# returns it.
lv_step() {
    lv_label="$1"
    shift
    if [ "$1" = lv_virsh ]; then
        shift
        log_info "cmd[$lv_label]: virsh -c $LV_URI $*"
        set -- lv_virsh "$@"
    else
        log_info "cmd[$lv_label]: $*"
    fi
    "$@" >"$LV_EVID/$lv_label.log" 2>&1
    LV_RC=$?
    log_info "step $lv_label: rc=$LV_RC"
    sed -n '1,4p' "$LV_EVID/$lv_label.log" | sed 's/^/    | /'
    return "$LV_RC"
}

# lv_cleanup_all
# Cleanup hook shared by the runners: stop load, remove every tracked domain.
lv_cleanup_all() {
    lv_stop_load
    lv_cleanup_domains
    if [ -n "${LV_STUB_KERNEL:-}" ]; then
        rm -f "$LV_STUB_KERNEL"
    fi
}

# lv_gate <result-name-for-messages>
# Run lv_prereq and finish the test with SKIP or FAIL when it is not ready.
lv_gate() {
    lv_prereq
    lv_gate_rc=$?
    if [ "$lv_gate_rc" -eq 1 ]; then
        test_result_finish SKIP "$LV_SKIP_REASON"
    elif [ "$lv_gate_rc" -eq 2 ]; then
        test_result_finish FAIL "$LV_FAIL_REASON"
    fi
    log_info "assets: kernel=$GUEST_KERNEL rootfs=${GUEST_ROOTFS:-none} uri=$LV_URI mem=${GUEST_MEM_MB}MiB vcpus=${GUEST_VCPUS}"
}
