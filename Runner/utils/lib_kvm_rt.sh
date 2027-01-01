#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Guest preemption model and real-time latency helpers. A guest kernel (by
# default the host kernel) is launched under QEMU/KVM with the lib_kvm_guest.sh
# boot-mode initramfs (tk_mode=boot: ready line and an interactive shell on the
# virtio console hvc0). The host then runs commands in that shell: uname, the
# /sys/kernel/realtime attribute and cyclictest.
# Source after functestlib.sh, lib_kvm.sh and lib_kvm_guest.sh.

# kvm_rt_image_banner <raw-image>
# Print the linux_banner an uncompressed arm64 Image embeds,
# "Linux version <uname -r> (<builder>) (<toolchain>) <uname -v>". Prints
# nothing for a compressed image.
kvm_rt_image_banner() {
    LC_ALL=C grep -a -o -m 1 'Linux version [[:print:]]*' "$1" 2>/dev/null | head -n 1
}

# kvm_rt_preempt_model <uname -v text>
# Print the preemption model a build version string names: PREEMPT_RT,
# PREEMPT_DYNAMIC, PREEMPT or none.
kvm_rt_preempt_model() {
    case " $1 " in
        *" PREEMPT_RT "*) echo PREEMPT_RT ;;
        *" PREEMPT_DYNAMIC "*) echo PREEMPT_DYNAMIC ;;
        *" PREEMPT "*) echo PREEMPT ;;
        *) echo none ;;
    esac
}

# kvm_rt_stage_binary <initrd-root> <host-binary> <name>
# Copy <host-binary> to <initrd-root>/bin/<name> with its program interpreter
# and shared libraries at the paths the host loader resolves (elf_runtime_libs
# of functestlib.sh), so it runs in the guest on merged-/usr and split
# layouts alike. Prints what was staged. Returns 1 on failure.
kvm_rt_stage_binary() {
    if ! krsb_libs=$(elf_runtime_libs "$2"); then
        printf 'cannot resolve the program interpreter and shared libraries of %s\n' "$2"
        return 1
    fi
    cp -L "$2" "$1/bin/$3" || return 1
    chmod 755 "$1/bin/$3" || return 1
    krsb_list=""
    for krsb_l in $krsb_libs; do
        krsb_list="$krsb_list $krsb_l"
        [ -e "$1$krsb_l" ] && continue
        mkdir -p "$1$(dirname "$krsb_l")" || return 1
        cp -L "$krsb_l" "$1$krsb_l" || return 1
    done
    printf '%s staged as /bin/%s, runtime files:%s\n' "$2" "$3" "${krsb_list:- none (static)}"
}

# kvm_rt_prepare <workdir> <guest-kernel|""> <busybox|""> <allow-tcg 0|1>
# Find QEMU, the guest kernel (explicit, else the host kernel) and busybox,
# choose the accelerator, stage the kernel and build the boot-mode initramfs
# with the lib_kvm_guest.sh helpers. Sets KVM_RT_QEMU, KVM_RT_SOURCE (the
# image file), KVM_RT_KERNEL (the staged raw image), KVM_RT_BANNER (its
# linux_banner, empty when compressed), KVM_RT_HOST_KERNEL (1 when the guest
# is the running host kernel), KVM_RT_ROOT (initramfs root), KVM_RT_INITRD and
# KVM_RT_WHY (the reason for a non-zero return).
# Returns 0 ready, 1 on a defect or an unusable explicit path (FAIL), 2 when
# this image or boot cannot run a KVM guest (SKIP).
# shellcheck disable=SC2034 # the KVM_RT_* results are read by callers.
kvm_rt_prepare() {
    krp_w="$1"
    KVM_RT_WHY=""
    KVM_RT_QEMU=""
    KVM_RT_SOURCE=""
    KVM_RT_KERNEL="$krp_w/kernel"
    KVM_RT_BANNER=""
    KVM_RT_HOST_KERNEL=0
    KVM_RT_ROOT="$krp_w/initrd-root"
    KVM_RT_INITRD="$krp_w/initrd.cpio"
    for krp_dep in mkfifo cat tr grep sed tail wc od awk; do
        if ! command -v "$krp_dep" >/dev/null 2>&1; then
            KVM_RT_WHY="host tool '$krp_dep' is missing"
            return 2
        fi
    done
    KVM_RT_QEMU="$(kvm_find_qemu_binary 2>/dev/null || true)"
    if [ -z "$KVM_RT_QEMU" ]; then
        KVM_RT_WHY="qemu-system binary is not installed: this image does not ship QEMU (Yocto qcom-distro images ship it through packagegroup-qcom-virtualization; the native distro images do not, see the README Image applicability)"
        return 2
    fi
    case "${KVM_RT_QEMU##*/}" in
        qemu-system-aarch64) ;;
        *)
            KVM_RT_WHY="only qemu-system-aarch64 guests are supported, found $KVM_RT_QEMU"
            return 2
            ;;
    esac
    krp_dev="$("$KVM_RT_QEMU" -device help 2>&1 || true)"
    for krp_q in virtio-serial-pci virtconsole; do
        case "$krp_dev" in
            *"\"$krp_q\""*) ;;
            *)
                KVM_RT_WHY="$KVM_RT_QEMU has no $krp_q device (virtio console)"
                return 2
                ;;
        esac
    done
    if [ -n "$2" ] && { [ ! -f "$2" ] || [ ! -r "$2" ]; }; then
        KVM_RT_WHY="--guest-kernel $2 is not a readable file"
        return 1
    fi
    krp_err="$krp_w/kernel-find.err"
    KVM_RT_SOURCE="$(kvm_guest_find_kernel "$2" 2>"$krp_err" || true)"
    if [ -s "$krp_err" ]; then
        while IFS= read -r krp_line; do
            log_warn "guest kernel lookup: $krp_line"
        done <"$krp_err"
    fi
    rm -f "$krp_err"
    if [ -z "$KVM_RT_SOURCE" ]; then
        kvm_guest_kernel_diag
        KVM_RT_WHY="no readable guest kernel image (/boot/Image, vmlinuz, ostree, UKI or module dir); pass --guest-kernel"
        return 2
    fi
    krp_bb="$3"
    [ -n "$krp_bb" ] || krp_bb="$(command -v busybox 2>/dev/null || true)"
    # An explicit --busybox is used as given (relative to the suite directory).
    case "$3:$krp_bb" in
        ?*:*|*:/*|*:) ;;
        *)
            # A busybox shell may name its own applet; find the file on PATH.
            krp_bb=""
            krp_rest="$PATH:"
            while [ -n "$krp_rest" ]; do
                krp_dir="${krp_rest%%:*}"
                krp_rest="${krp_rest#*:}"
                if [ -n "$krp_dir" ] && [ -x "$krp_dir/busybox" ] && [ ! -d "$krp_dir/busybox" ]; then
                    krp_bb="$krp_dir/busybox"
                    break
                fi
            done
            ;;
    esac
    if [ -z "$krp_bb" ] || [ ! -x "$krp_bb" ]; then
        KVM_RT_WHY="busybox is not installed (needed for the guest initramfs)"
        [ -n "$3" ] && { KVM_RT_WHY="--busybox $3 is not executable"; return 1; }
        return 2
    fi
    kvm_guest_select_accel "$4" "$krp_w/kvm-host"
    case $? in
        0) ;;
        1)
            kvm_check_device_node
            KVM_RT_WHY="/dev/kvm exists but is not a usable character device: $(ls -l /dev/kvm 2>&1)"
            return 1
            ;;
        3)
            KVM_RT_WHY="/dev/kvm is not present although this kernel should provide KVM: $KVM_GUEST_ACCEL_WHY"
            return 1
            ;;
        *)
            KVM_RT_WHY="/dev/kvm is not present and KVM is not available or not established on this boot (${KVM_GUEST_ACCEL_WHY:-no KVM host verdict}); a TCG guest is not KVM coverage, --allow-tcg runs one"
            return 2
            ;;
    esac
    [ "$KVM_GUEST_ACCEL" = tcg ] && log_warn "/dev/kvm is missing, the guest runs with TCG emulation (--allow-tcg); these results are not KVM coverage"
    krp_explicit=0
    [ -n "$2" ] && krp_explicit=1
    krp_msg="$(kvm_guest_stage_kernel "$KVM_RT_SOURCE" "$KVM_RT_KERNEL" "$krp_explicit")"
    case $? in
        0) log_info "Guest kernel: $krp_msg" ;;
        2)
            KVM_RT_WHY="$krp_msg"
            [ "$krp_explicit" -eq 1 ] && return 1
            return 2
            ;;
        *)
            KVM_RT_WHY="cannot stage the guest kernel $KVM_RT_SOURCE"
            return 1
            ;;
    esac
    chmod 644 "$KVM_RT_KERNEL"
    KVM_RT_BANNER="$(kvm_rt_image_banner "$KVM_RT_KERNEL")"
    if [ -n "$KVM_RT_BANNER" ]; then
        log_info "Guest kernel banner: $KVM_RT_BANNER"
    else
        log_warn "the staged guest kernel carries no readable 'Linux version' banner (compressed image): the guest identity is read from the guest only"
    fi
    krp_rel="$(uname -r 2>/dev/null)"
    krp_ver="$(uname -v 2>/dev/null)"
    case "$KVM_RT_BANNER" in
        "Linux version $krp_rel "*" $krp_ver") KVM_RT_HOST_KERNEL=1 ;;
    esac
    if [ "$KVM_RT_HOST_KERNEL" -eq 1 ]; then
        log_info "Guest kernel is the running host kernel build ($krp_rel $krp_ver)"
    else
        log_info "Guest kernel is another build than the running host kernel ($krp_rel): host modules and the host kernel config do not apply to it"
    fi
    # Only the running kernel can use the host modules (vermagic); only its
    # config is readable on the host.
    KVM_GUEST_STAGED_MODS=""
    if [ "$KVM_RT_HOST_KERNEL" -eq 1 ] &&
       { "$krp_bb" --list 2>/dev/null | grep -qx insmod || command -v insmod >/dev/null 2>&1; }; then
        KVM_GUEST_STAGED_MODS="$(kvm_guest_stage_modules "$krp_w/modstage" virtio_console 2>/dev/null || true)"
    fi
    log_info "Guest modules staged in the initramfs: ${KVM_GUEST_STAGED_MODS:-none}"
    if [ "$KVM_RT_HOST_KERNEL" -eq 1 ]; then
        krp_miss="$(kvm_guest_missing_builtin CONFIG_BLK_DEV_INITRD CONFIG_DEVTMPFS CONFIG_PROC_FS CONFIG_SYSFS CONFIG_PCI CONFIG_PCI_HOST_GENERIC CONFIG_VIRTIO_PCI CONFIG_SERIAL_AMBA_PL011_CONSOLE CONFIG_VIRTIO_CONSOLE:virtio_console)"
        case $? in
            0) log_info "Guest kernel config: initramfs, devtmpfs, PCI, virtio-pci, PL011 console and virtio console built in or staged" ;;
            1)
                KVM_RT_WHY="guest kernel lacks: $krp_miss (only modules staged in the initramfs count: ${KVM_GUEST_STAGED_MODS:-none})"
                return 2
                ;;
            *) log_warn "kernel config is not readable, guest kernel features are not verified; a guest that does not boot is judged on its console" ;;
        esac
    fi
    krp_missing="$(kvm_guest_build_initrd "$krp_bb" "$krp_w" "$KVM_RT_INITRD" "$krp_w/modstage")"
    case $? in
        0) ;;
        2)
            KVM_RT_WHY="neither busybox nor the host provides applet '$krp_missing' needed by the guest init"
            return 2
            ;;
        *)
            KVM_RT_WHY="cannot build the guest initramfs"
            return 1
            ;;
    esac
    chmod 644 "$KVM_RT_INITRD"
    log_info "Guest: qemu=$KVM_RT_QEMU accel=$KVM_GUEST_ACCEL kernel=$KVM_RT_SOURCE busybox=$krp_bb initramfs=$(wc -c <"$KVM_RT_INITRD" | tr -d ' ') bytes"
    return 0
}

# kvm_rt_guest_start <dir> <vcpus> <mem-MiB>
# Start the staged guest (KVM_RT_KERNEL, KVM_RT_INITRD) in boot mode: kernel
# console on a PL011 file, virtio console through the FIFOs <dir>/con.in and
# <dir>/con.out, captured in <dir>/console.log. Prints the command. Sets
# KVM_RT_QEMU_PID, KVM_RT_READER_PID and KVM_RT_T0 (monotonic ms at start).
# Returns 1 when the FIFOs cannot be created.
# shellcheck disable=SC2034 # KVM_RT_T0 is read by callers.
kvm_rt_guest_start() {
    krgs_d="$1"
    mkdir -p "$krgs_d" || return 1
    rm -f "$krgs_d/con.in" "$krgs_d/con.out"
    mkfifo "$krgs_d/con.in" "$krgs_d/con.out" || return 1
    : >"$krgs_d/serial.log"
    : >"$krgs_d/console.log"
    # QEMU opens both FIFOs read-write, so the reader ends when QEMU exits.
    cat "$krgs_d/con.out" >"$krgs_d/console.log" 2>/dev/null &
    KVM_RT_READER_PID=$!
    log_info "guest command: $KVM_RT_QEMU $KVM_GUEST_QEMU_MACH -smp $2 -m ${3}M -display none -monitor none -no-reboot -nic none -serial file:$krgs_d/serial.log -device virtio-serial-pci,id=vser0 -chardev pipe,id=tkcon,path=$krgs_d/con -device virtconsole,chardev=tkcon -kernel $KVM_RT_KERNEL -initrd $KVM_RT_INITRD -append 'console=ttyAMA0 rdinit=/init panic=-1 tk_mode=boot'"
    monotonic_ms_now
    KVM_RT_T0=$MONOTONIC_MS
    # shellcheck disable=SC2086 # KVM_GUEST_QEMU_MACH holds several options.
    "$KVM_RT_QEMU" $KVM_GUEST_QEMU_MACH -smp "$2" -m "${3}M" -display none -monitor none \
        -no-reboot -nic none -serial "file:$krgs_d/serial.log" \
        -device virtio-serial-pci,id=vser0 -chardev "pipe,id=tkcon,path=$krgs_d/con" \
        -device virtconsole,chardev=tkcon \
        -kernel "$KVM_RT_KERNEL" -initrd "$KVM_RT_INITRD" \
        -append "console=ttyAMA0 rdinit=/init panic=-1 tk_mode=boot" \
        </dev/null >"$krgs_d/qemu.out" 2>&1 &
    KVM_RT_QEMU_PID=$!
    return 0
}

# kvm_rt_guest_stop
# Stop the guest started by kvm_rt_guest_start and its console reader.
kvm_rt_guest_stop() {
    kvm_guest_stop "${KVM_RT_QEMU_PID:-}"
    KVM_RT_QEMU_PID=""
    kvm_guest_stop "${KVM_RT_READER_PID:-}"
    KVM_RT_READER_PID=""
}

# kvm_rt_guest_exec <dir> <tag> <shell-text> <timeout-ms> <poll-s>
# Run <shell-text> in the guest shell on the virtio console, followed by
# echo "TK_<tag> n=<nonce> rc=$?". The console lines from the send up to that
# end line are written to <dir>/<tag>-<nonce>.out (KVM_RT_OUT). Sets KVM_RT_RC
# (the guest status of <shell-text>) and KVM_RT_NONCE. Returns as
# kvm_guest_console_wait (0 answered, 1 QEMU exited, 2 timeout), 3 when the
# text could not be written.
# shellcheck disable=SC2034 # KVM_RT_RC and KVM_RT_OUT are read by callers.
kvm_rt_guest_exec() {
    KVM_RT_SEQ=$((${KVM_RT_SEQ:-0} + 1))
    KVM_RT_NONCE="$$-$KVM_RT_SEQ"
    KVM_RT_RC=""
    KVM_RT_OUT="$1/$2-$KVM_RT_NONCE.out"
    krge_from=$(tr -d '\r' <"$1/console.log" 2>/dev/null | wc -l | tr -d ' ')
    # shellcheck disable=SC2016 # $? is expanded by the guest shell.
    kvm_guest_console_send "$1/con.in" "$3; echo \"TK_$2 n=$KVM_RT_NONCE rc=\$?\"" 5000 "$5" || return 3
    kvm_guest_console_wait "$1/console.log" "^TK_$2 n=$KVM_RT_NONCE rc=[0-9]+\$" "$4" "$KVM_RT_QEMU_PID" "$5"
    krge_rc=$?
    tr -d '\r' <"$1/console.log" 2>/dev/null | tail -n "+$((krge_from + 1))" |
        sed "/^TK_$2 n=$KVM_RT_NONCE rc=[0-9]*\$/q" >"$KVM_RT_OUT"
    KVM_RT_RC="$(sed -n "s/^TK_$2 n=$KVM_RT_NONCE rc=\\([0-9][0-9]*\\)\$/\\1/p" "$KVM_RT_OUT" | head -n 1)"
    return "$krge_rc"
}

# kvm_rt_out_value <key>
# Print the value of the first "<key> <value>" line in KVM_RT_OUT that the
# guest printed (a line without "$", so never the echoed command text).
kvm_rt_out_value() {
    grep -E "^$1 [^\$]*\$" "$KVM_RT_OUT" 2>/dev/null | head -n 1 | sed "s/^$1 //"
}

# kvm_rt_guest_identity <dir> <timeout-ms> <poll-s>
# Read the guest build from its shell. Sets KVM_RT_G_REL (uname -r),
# KVM_RT_G_VER (uname -v), KVM_RT_G_MODEL (kvm_rt_preempt_model) and
# KVM_RT_G_REALTIME (/sys/kernel/realtime, "none" when the kernel has no such
# attribute). Returns as kvm_rt_guest_exec, 4 when the reply is incomplete.
# shellcheck disable=SC2034 # the KVM_RT_G_* results are read by callers.
kvm_rt_guest_identity() {
    KVM_RT_G_REL=""
    KVM_RT_G_VER=""
    KVM_RT_G_MODEL=""
    KVM_RT_G_REALTIME=""
    # shellcheck disable=SC2016 # expanded by the guest shell.
    kvm_rt_guest_exec "$1" ID 'echo "TK_REL $(uname -r)"; echo "TK_VER $(uname -v)"; echo "TK_RTATTR $(cat /sys/kernel/realtime 2>/dev/null || echo none)"' "$2" "$3"
    krgi_rc=$?
    [ "$krgi_rc" -eq 0 ] || return "$krgi_rc"
    KVM_RT_G_REL="$(kvm_rt_out_value TK_REL)"
    KVM_RT_G_VER="$(kvm_rt_out_value TK_VER)"
    KVM_RT_G_REALTIME="$(kvm_rt_out_value TK_RTATTR)"
    [ -n "$KVM_RT_G_REL" ] && [ -n "$KVM_RT_G_VER" ] || return 4
    KVM_RT_G_MODEL="$(kvm_rt_preempt_model "$KVM_RT_G_VER")"
    return 0
}

# kvm_rt_guest_poweroff <dir> <timeout-ms> <poll-s>
# Send "poweroff -f" and wait for QEMU to exit. Returns 0 when QEMU exited 0,
# the guest kernel printed "reboot: Power down" and no panic; else 1 with
# KVM_RT_WHY. The guest is stopped in every case.
# shellcheck disable=SC2034 # KVM_RT_WHY is read by callers.
kvm_rt_guest_poweroff() {
    KVM_RT_WHY=""
    kvm_guest_console_send "$1/con.in" 'poweroff -f' 5000 "$3" ||
        log_warn "poweroff -f could not be written to the virtio console input"
    monotonic_ms_now
    krgp_end=$((MONOTONIC_MS + $2))
    while kill -0 "$KVM_RT_QEMU_PID" 2>/dev/null; do
        monotonic_ms_now
        if [ "$MONOTONIC_MS" -ge "$krgp_end" ]; then
            kvm_rt_guest_stop
            KVM_RT_WHY="QEMU still running $(($2 / 1000))s after poweroff -f"
            return 1
        fi
        sleep "$3"
    done
    wait "$KVM_RT_QEMU_PID" 2>/dev/null
    krgp_rc=$?
    KVM_RT_QEMU_PID=""
    kvm_rt_guest_stop
    if grep -q 'Kernel panic' "$1/serial.log" 2>/dev/null; then
        KVM_RT_WHY="guest kernel panicked ($(grep -m 1 'Kernel panic' "$1/serial.log" | tr -d '\r'))"
        return 1
    fi
    if [ "$krgp_rc" -ne 0 ]; then
        KVM_RT_WHY="QEMU exited with status $krgp_rc after poweroff -f, expected 0"
        return 1
    fi
    if ! grep -q 'reboot: Power down' "$1/serial.log" 2>/dev/null; then
        KVM_RT_WHY="QEMU exited 0 but the guest kernel printed no 'reboot: Power down'"
        return 1
    fi
    return 0
}

# kvm_rt_show_guest <dir> <label>
# Print the guest evidence: the virtio console and the key kernel console
# lines; on request (third argument "tail") also the kernel console tail and
# the QEMU output.
kvm_rt_show_guest() {
    tr -d '\r' <"$1/console.log" 2>/dev/null | while IFS= read -r krsg_l; do
        printf '[hvc0 %s] %s\n' "$2" "$krsg_l"
    done
    grep -E 'Linux version|smp: Brought up|Run /init|TK_|reboot: |Kernel panic' "$1/serial.log" 2>/dev/null |
        tr -d '\r' | head -n 40 | while IFS= read -r krsg_l; do
        printf '[ttyAMA0 %s] %s\n' "$2" "$krsg_l"
    done
    if [ "${3:-}" = tail ]; then
        # Everything the guest printed once the kernel started its init,
        # unfiltered, so a loader or init error reaches the log.
        if grep -q 'Run /init' "$1/serial.log" 2>/dev/null; then
            printf '[ttyAMA0 %s] kernel console from "Run /init" (up to 200 lines):\n' "$2"
            tr -d '\r' <"$1/serial.log" | sed -n '/Run \/init/,$p' | head -n 200
        fi
        kvm_guest_log_tail "$1/serial.log" "$2" 60
        if [ -s "$1/qemu.out" ]; then
            printf '[qemu %s] last 20 lines:\n' "$2"
            tail -n 20 "$1/qemu.out"
        fi
    fi
}

# kvm_rt_cyclictest_max <file> <threads>
# Print the largest "Max:" of the cyclictest thread summary lines
# ("T: <n> (<tid>) P:<prio> I:<interval> C:<loops> Min: .. Act: .. Avg: .. Max: <us>")
# in <file>. Returns 1 unless exactly <threads> thread lines are present.
kvm_rt_cyclictest_max() {
    sed -n 's/^T: *[0-9][0-9]* .*Max: *\([0-9][0-9]*\).*/\1/p' "$1" 2>/dev/null |
        awk -v want="$2" '{ n++; if (n == 1 || $1 + 0 > m) m = $1 + 0 }
            END { if (n != want || n == 0) exit 1; print m }'
}
