#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# shellcheck disable=SC2034 # Variables are consumed by the sourcing runners.

# Helpers for the KVM guest VNC console suites: boot a direct-kernel QEMU/KVM
# guest whose serial console is a QEMU text console served by a loopback VNC
# server, and drive it with rfb_client.py. Callers source functestlib.sh,
# lib_kvm.sh and lib_libvirt.sh first (lv_is_uint, lv_min_uint and the kernel
# log window come from lib_libvirt.sh). Every helper is POSIX sh. State lives
# in KVNC_* globals; guests are started in the caller's shell (not a command
# substitution) so that wait works.
#
# Guest: by default a synthesized arm64 Image (no guest assets are packaged on
# the images) that enables the PL011 of the QEMU virt machine, prints the
# per-run marker line and idles in wfi. --kernel boots a user kernel instead,
# with console=ttyAMA0 and the marker on its command line. Either way the
# serial port is "-chardev vc,logfile=...": QEMU renders it on the console the
# VNC server shows and copies it to the serial evidence file.

KVNC_CLIENT="${KVNC_CLIENT:-}"
KVNC_QEMU=""
KVNC_PIDS=""
KVNC_PID=""
KVNC_PORT=""
KVNC_DISPLAY=""
KVNC_TAG=""
KVNC_MARKER=""
KVNC_MARKER_LINE=""
KVNC_GUEST=""
KVNC_RC=0
KVNC_SKIP_REASON=""
KVNC_FAIL_REASON=""
KVNC_EVID="${KVNC_EVID:-}"
KVNC_SEQ=0
KVNC_QMP_PORT=""
KVNC_SHIFT=1
KVNC_STOP_HOW=""
KVNC_STOP_RC=0

# kvnc_val <file> <key>
# Print the value of the last key=value line of an rfb_client.py output file.
kvnc_val() {
    sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -n 1
}

# kvnc_client_init <utils-dir>
kvnc_client_init() {
    KVNC_CLIENT="$1/rfb_client.py"
}

# kvnc_rfb <outfile> <rfb_client.py args...>
# Run the client, copy its output to the console (bounded) and keep it in the
# evidence file. Sets KVNC_RC.
kvnc_rfb() {
    kr_out="$1"
    shift
    log_info "rfb_client $*"
    python3 "$KVNC_CLIENT" "$@" >"$kr_out" 2>&1
    KVNC_RC=$?
    kr_name=$(basename "$kr_out")
    sed -n '1,20p' "$kr_out" | sed "s|^|    [rfb $kr_name rc=$KVNC_RC] |"
    return "$KVNC_RC"
}

# kvnc_qmp <command>
# Send one QMP command to the current guest and print the reply.
kvnc_qmp() {
    python3 "$KVNC_CLIENT" qmp --port "$KVNC_QMP_PORT" --cmd "$1" --timeout 5 2>&1 | sed "s/^/    [qmp $1] /"
}

# kvnc_gate
# Check prerequisites. Returns 0 ready, 1 with KVNC_SKIP_REASON (provider
# proven absent), 2 with KVNC_FAIL_REASON (present but unusable).
kvnc_gate() {
    KVNC_SKIP_REASON=""
    KVNC_FAIL_REASON=""
    if [ "$(id -u 2>/dev/null)" != "0" ]; then
        KVNC_SKIP_REASON="not running as root (QEMU needs /dev/kvm access and the suite reads the kernel log)"
        return 1
    fi
    # python3 runs the bundled RFB client. Yocto images ship it (the
    # multimedia images install packagegroup-qcom-test-pkgs, python3-dbus);
    # check_dependencies may install it through the package provider on
    # Debian, Ubuntu and CentOS.
    kg_noexit="${CHECK_DEPS_NO_EXIT:-0}"
    CHECK_DEPS_NO_EXIT=1
    check_dependencies python3
    kg_dep=$?
    CHECK_DEPS_NO_EXIT="$kg_noexit"
    if [ "$kg_dep" -ne 0 ]; then
        KVNC_SKIP_REASON="python3 is not installed and could not be provided (the bundled RFB client needs it)"
        return 1
    fi
    # Standard library modules the client imports (OE splits hashlib into
    # python3-crypt and json into python3-json).
    kg_mod=$(python3 -c 'import argparse, array, codecs, collections, hashlib, json, socket, struct' 2>&1)
    if [ -n "$kg_mod" ]; then
        KVNC_SKIP_REASON="python3 lacks a standard library module the RFB client needs: $(printf '%s\n' "$kg_mod" | tail -n 1)"
        return 1
    fi
    if [ ! -e "${LV_KVM_DEV:-/dev/kvm}" ]; then
        KVNC_SKIP_REASON="/dev/kvm is absent (KVM unavailable, for example a Gunyah hypervisor image)"
        return 1
    fi
    if [ ! -c "${LV_KVM_DEV:-/dev/kvm}" ] || [ ! -r "${LV_KVM_DEV:-/dev/kvm}" ] || [ ! -w "${LV_KVM_DEV:-/dev/kvm}" ]; then
        KVNC_FAIL_REASON="/dev/kvm exists but is not a usable character device"
        return 2
    fi
    KVNC_QEMU=$(kvm_find_qemu_binary 2>/dev/null || true)
    if [ -z "$KVNC_QEMU" ]; then
        KVNC_SKIP_REASON="qemu-system-aarch64 (or qemu-kvm) is not installed (Yocto: packagegroup-qcom-virtualization installs qemu on aarch64)"
        return 1
    fi
    if ! kvm_check_qemu_kvm_accel "$KVNC_QEMU"; then
        KVNC_FAIL_REASON="$KVNC_QEMU does not list the kvm accelerator although /dev/kvm exists (-accel help above)"
        return 2
    fi
    if [ -n "${GUEST_KERNEL:-}" ]; then
        if [ ! -r "$GUEST_KERNEL" ] || [ ! -s "$GUEST_KERNEL" ]; then
            KVNC_FAIL_REASON="--kernel $GUEST_KERNEL is not a readable non-empty file"
            return 2
        fi
        KVNC_GUEST=user
    else
        KVNC_GUEST=builtin
    fi
    if [ -n "${GUEST_ROOTFS:-}" ] && [ ! -r "$GUEST_ROOTFS" ]; then
        KVNC_FAIL_REASON="--rootfs $GUEST_ROOTFS is not readable"
        return 2
    fi
    return 0
}

# kvnc_gate_finish
# Gate wrapper for runners: finish the test with SKIP or FAIL.
kvnc_gate_finish() {
    kvnc_gate
    kgf_rc=$?
    if [ "$kgf_rc" -eq 1 ]; then
        test_result_finish SKIP "$KVNC_SKIP_REASON"
    elif [ "$kgf_rc" -eq 2 ]; then
        test_result_finish FAIL "$KVNC_FAIL_REASON"
    fi
    if [ "$KVNC_GUEST" = builtin ]; then
        log_info "guest: built-in console guest (synthesized arm64 Image, prints the marker on the virt PL011); --kernel boots your own kernel"
    else
        log_info "guest: user kernel $GUEST_KERNEL rootfs=${GUEST_ROOTFS:-none}"
    fi
    log_info "assets: qemu=$KVNC_QEMU mem=${GUEST_MEM_MB:-256}MiB vcpus=${GUEST_VCPUS:-1}"
    "$KVNC_QEMU" -version 2>&1 | sed -n '1p' | sed 's/^/[qemu-version] /'
}

# kvnc_clock_prepare
# Seed the wall clock (RTC, then the kernel build time) and wait once for time
# synchronization, so log and evidence timestamps are sane. Durations use the
# monotonic clock regardless.
kvnc_clock_prepare() {
    if ensure_reasonable_clock; then
        log_info "wall clock: $(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null) (plausible)"
    else
        log_warn "wall clock still implausible: $(date -u 2>/dev/null); durations use the monotonic clock"
    fi
    if wait_for_time_sync 20; then
        log_info "time synchronization confirmed"
    else
        log_info "time synchronization not confirmed within 20s (no time source or no network); durations use the monotonic clock"
    fi
}

# kvnc_make_console_guest <file> <text>
# Write a 4 KiB arm64 Image for the QEMU virt machine: the Linux arm64 boot
# header (text_offset 0x80000, image_size 4096, "ARM\x64" magic) and code
# that sets UARTCR = UARTEN|TXE|RXE on the PL011 at 0x09000000 (the virt
# machine's UART0, hw/arm/virt.c base_memmap VIRT_UART), writes <text> and
# CR LF to UARTDR, then loops on wfi. The code is position independent.
kvnc_make_console_guest() {
    kmg_len=$(printf '%s\r\n' "$2" | wc -c | tr -d ' ')
    kmg_pad=$((4096 - 104 - kmg_len - 1))
    if [ "$kmg_pad" -lt 0 ]; then
        return 1
    fi
    {
        # Header: b code (to offset 64); code1 0; text_offset; image_size;
        # flags and reserved 0; magic; res5.
        printf '\020\000\000\024\000\000\000\000\000\000\010\000\000\000\000\000'
        printf '\000\020\000\000\000\000\000\000\000\000\000\000\000\000\000\000'
        printf '\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000'
        printf '\000\000\000\000\000\000\000\000\101\122\115\144\000\000\000\000'
        # mov x1,#0x9000000; mov w4,#0x301; str w4,[x1,#48]; adr x2,msg
        printf '\001\040\241\322\044\140\200\122\044\060\000\271\342\000\000\020'
        # 1: ldrb w3,[x2],#1; cbz w3,2f; str w3,[x1]; b 1b
        printf '\103\024\100\070\143\000\000\064\043\000\000\271\375\377\377\027'
        # 2: wfi; b 2b
        printf '\177\040\003\325\377\377\377\027'
        printf '%s\r\n\000' "$2"
        dd if=/dev/zero bs="$kmg_pad" count=1 2>/dev/null
    } >"$1" 2>/dev/null || return 1
    [ "$(wc -c <"$1" | tr -d ' ')" = 4096 ]
}

# kvnc_start <tag> [vnc-options-suffix like ",share=force-shared"]
# Start a guest paused (-S) in the background; kvnc_resume runs it. Sets
# KVNC_PID, KVNC_PORT, KVNC_TAG, KVNC_MARKER, KVNC_MARKER_LINE, KVNC_SERIAL.
# Returns 0 started, 1 failed to start with KVNC_FAIL_REASON, 3 VNC support
# missing in this QEMU (KVNC_SKIP_REASON).
kvnc_start() {
    KVNC_TAG="$1"
    ks_vnc_extra="${2:-}"
    KVNC_SEQ=$((KVNC_SEQ + 1))
    ks_free=$(python3 "$KVNC_CLIENT" freeport --base "$((20 + $$ % 40))" 2>&1)
    KVNC_DISPLAY=$(printf '%s\n' "$ks_free" | sed -n 's/^display=//p')
    if ! lv_is_uint "$KVNC_DISPLAY"; then
        KVNC_FAIL_REASON="no free VNC display: $ks_free"
        return 1
    fi
    KVNC_PORT=$((5900 + KVNC_DISPLAY))
    # QMP listens on a loopback TCP port: no socket file outside the
    # evidence directory and no AF_UNIX path length limit.
    ks_qfree=$(python3 "$KVNC_CLIENT" freeport --plain --base "$((46000 + $$ % 1000))" 2>&1)
    KVNC_QMP_PORT=$(printf '%s\n' "$ks_qfree" | sed -n 's/^port=//p')
    if ! lv_is_uint "$KVNC_QMP_PORT"; then
        KVNC_FAIL_REASON="no free loopback port for QMP: $ks_qfree"
        return 1
    fi
    KVNC_MARKER="QCOMTKVNC${$}X${KVNC_SEQ}"
    KVNC_SERIAL="$KVNC_EVID/$KVNC_TAG.serial"
    KVNC_QLOG="$KVNC_EVID/$KVNC_TAG.qemu.log"
    : >"$KVNC_SERIAL"
    set -- "$KVNC_QEMU" -enable-kvm -machine virt,gic-version=host -cpu host \
        -m "${GUEST_MEM_MB:-256}" -smp "${GUEST_VCPUS:-1}" -S
    if [ "$KVNC_GUEST" = builtin ]; then
        KVNC_MARKER_LINE="qcom-linux-testkit VNC console marker $KVNC_MARKER"
        ks_img="$KVNC_EVID/$KVNC_TAG.guest-Image"
        if ! kvnc_make_console_guest "$ks_img" "$KVNC_MARKER_LINE"; then
            KVNC_FAIL_REASON="cannot write the built-in console guest $ks_img"
            return 1
        fi
        set -- "$@" -kernel "$ks_img"
    else
        KVNC_MARKER_LINE="qcomtk_vnc_marker=$KVNC_MARKER"
        # panic=0: a guest that panics (no root file system) stays halted
        # with its console, instead of resetting and ending QEMU (-no-reboot).
        ks_cmd="${GUEST_CMDLINE:-console=ttyAMA0 earlycon panic=0}"
        case "${GUEST_ROOTFS:-}" in
            ""|*.cpio|*.cpio.gz|*.cpio.xz|*.cpio.zst|*.cpio.bz2|*initrd*|*initramfs*) ;;
            *)
                case "$ks_cmd" in
                    *root=*) ;;
                    *) ks_cmd="$ks_cmd root=/dev/vda ro" ;;
                esac
                ;;
        esac
        set -- "$@" -kernel "$GUEST_KERNEL" -append "$ks_cmd $KVNC_MARKER_LINE"
        case "${GUEST_ROOTFS:-}" in
            "") ;;
            *.cpio|*.cpio.gz|*.cpio.xz|*.cpio.zst|*.cpio.bz2|*initrd*|*initramfs*)
                set -- "$@" -initrd "$GUEST_ROOTFS" ;;
            *)
                set -- "$@" -drive "file=$GUEST_ROOTFS,format=raw,if=none,id=hd0,readonly=on" -device virtio-blk-pci,drive=hd0 ;;
        esac
    fi
    set -- "$@" -chardev "vc,id=kvncser,logfile=$KVNC_SERIAL,logappend=off" -serial chardev:kvncser \
        -display none -vnc "127.0.0.1:${KVNC_DISPLAY}${ks_vnc_extra}" -monitor none \
        -qmp "tcp:127.0.0.1:$KVNC_QMP_PORT,server=on,wait=off" -no-reboot
    log_info "start guest $KVNC_TAG (paused): $*"
    "$@" >"$KVNC_QLOG" 2>&1 &
    KVNC_PID=$!
    KVNC_PIDS="$KVNC_PIDS $KVNC_PID"
    ks_t0=$(get_monotonic_seconds)
    ks_end=$((ks_t0 + ${VNC_READY_TIMEOUT:-30}))
    ks_probe="$KVNC_EVID/$KVNC_TAG.ready_probe.out"
    while :; do
        if ! kill -0 "$KVNC_PID" 2>/dev/null; then
            wait "$KVNC_PID" 2>/dev/null
            ks_rc=$?
            log_warn "qemu exited early rc=$ks_rc; log tail:"
            tail -n 15 "$KVNC_QLOG" | sed 's/^/    [qemu] /'
            if grep -Eiq 'vnc.*(not (available|supported)|disabled|support)|invalid option.*vnc|unknown option.*vnc' "$KVNC_QLOG"; then
                KVNC_SKIP_REASON="$KVNC_QEMU was built without VNC support: $(head -n 1 "$KVNC_QLOG")"
                return 3
            fi
            KVNC_FAIL_REASON="qemu exited early rc=$ks_rc: $(head -n 1 "$KVNC_QLOG")"
            return 1
        fi
        if python3 "$KVNC_CLIENT" fetch --port "$KVNC_PORT" --timeout 3 --abort-after-request >"$ks_probe" 2>&1; then
            log_info "guest $KVNC_TAG pid=$KVNC_PID vnc=127.0.0.1:$KVNC_DISPLAY (port $KVNC_PORT) qmp=127.0.0.1:$KVNC_QMP_PORT marker=$KVNC_MARKER ready after $(($(get_monotonic_seconds) - ks_t0))s"
            return 0
        fi
        if [ "$(get_monotonic_seconds)" -ge "$ks_end" ]; then
            break
        fi
        sleep 1
    done
    KVNC_FAIL_REASON="VNC server on port $KVNC_PORT served no client within ${VNC_READY_TIMEOUT:-30}s ($(($(get_monotonic_seconds) - ks_t0))s elapsed), last probe: $(kvnc_val "$ks_probe" error)"
    return 1
}

# kvnc_start_or_finish <tag> [vnc-suffix]
# kvnc_start, or finish the test SKIP (no VNC in QEMU) or FAIL.
kvnc_start_or_finish() {
    kvnc_start "$@"
    ksf_rc=$?
    if [ "$ksf_rc" -eq 3 ]; then
        test_result_finish SKIP "$KVNC_SKIP_REASON"
    elif [ "$ksf_rc" -ne 0 ]; then
        test_result_finish FAIL "$KVNC_FAIL_REASON"
    fi
}

# kvnc_resume
# Run the paused guest (QMP cont). Returns the client status.
kvnc_resume() {
    log_info "resume guest $KVNC_TAG (QMP cont)"
    kr_reply=$(python3 "$KVNC_CLIENT" qmp --port "$KVNC_QMP_PORT" --cmd cont --timeout 5 2>&1)
    kr_rc=$?
    printf '%s\n' "$kr_reply" | sed 's/^/    [qmp cont] /'
    return "$kr_rc"
}

# kvnc_wait_marker [timeout-s]
# Wait for the marker in the guest serial log. Returns 0 found, 1 timeout,
# 2 qemu died, 3 guest kernel panic (line in KVNC_FAIL_REASON).
kvnc_wait_marker() {
    kw_n=0
    kw_max="${1:-${GUEST_BOOT_TIMEOUT:-90}}"
    while [ "$kw_n" -lt "$kw_max" ]; do
        if grep -q "$KVNC_MARKER" "$KVNC_SERIAL" 2>/dev/null; then
            return 0
        fi
        if ! kill -0 "$KVNC_PID" 2>/dev/null; then
            return 2
        fi
        if grep -q 'Kernel panic' "$KVNC_SERIAL" 2>/dev/null; then
            KVNC_FAIL_REASON=$(grep -m 1 'Kernel panic' "$KVNC_SERIAL")
            return 3
        fi
        sleep 1
        kw_n=$((kw_n + 1))
    done
    return 1
}

# kvnc_boot_or_finish
# Resume the guest and wait for its marker on the serial console; finish FAIL
# with the serial and qemu log tails when it does not appear.
kvnc_boot_or_finish() {
    if ! kvnc_resume; then
        kvnc_serial_tail 10
        test_result_finish FAIL "QMP cont to start guest $KVNC_TAG failed (reply above)"
    fi
    kvnc_wait_marker "${GUEST_BOOT_TIMEOUT:-90}"
    kbf_rc=$?
    if [ "$kbf_rc" -ne 0 ]; then
        kvnc_serial_tail 25
        tail -n 10 "$KVNC_QLOG" 2>/dev/null | sed 's/^/    [qemu] /'
        case "$kbf_rc" in
            2) test_result_finish FAIL "guest qemu exited before printing the console marker $KVNC_MARKER (serial and qemu tails above)" ;;
            3) test_result_finish FAIL "guest kernel panicked before printing the console marker: $KVNC_FAIL_REASON" ;;
        esac
        test_result_finish FAIL "guest console marker $KVNC_MARKER not seen on serial within ${GUEST_BOOT_TIMEOUT:-90}s"
    fi
    log_info "guest console marker $KVNC_MARKER seen on serial"
    # Give the VNC server one refresh cycle to render the new text.
    sleep "${RENDER_SETTLE:-1}"
}

# kvnc_serial_tail [lines]
kvnc_serial_tail() {
    log_info "guest serial tail ($KVNC_TAG, $(wc -l <"$KVNC_SERIAL" 2>/dev/null | tr -d ' ') lines):"
    tail -n "${1:-20}" "$KVNC_SERIAL" 2>/dev/null | sed 's/^/    [serial] /'
}

# kvnc_alive [pid]
kvnc_alive() {
    kill -0 "${1:-$KVNC_PID}" 2>/dev/null
}

# kvnc_wait_key <file> <key> <pid> <timeout-s>
# Wait until an rfb_client output file has a "<key>=" line. Returns 1 when the
# client exited first or the timeout passed.
kvnc_wait_key() {
    kwk_end=$(($(get_monotonic_seconds) + $4))
    while ! grep -q "^$2=" "$1" 2>/dev/null; do
        if ! kill -0 "$3" 2>/dev/null || [ "$(get_monotonic_seconds)" -ge "$kwk_end" ]; then
            return 1
        fi
        sleep 0.2 2>/dev/null || sleep 1
    done
    return 0
}

# kvnc_stop [pid]
# Stop the current guest at the test's request. The built-in guest has no OS
# to handle a power key, so it gets QMP quit directly; a user kernel first
# gets system_powerdown (the GPIO power key on virt) for SHUTDOWN_TIMEOUT
# seconds. Sets KVNC_STOP_HOW (powerdown, quit, killed or already-exited) and
# KVNC_STOP_RC (the QEMU exit status). Returns 0 only for a requested
# powerdown or quit that ended QEMU with status 0.
kvnc_stop() {
    kst_pid="${1:-$KVNC_PID}"
    KVNC_STOP_HOW=""
    KVNC_STOP_RC=0
    if ! kvnc_alive "$kst_pid"; then
        wait "$kst_pid" 2>/dev/null
        KVNC_STOP_RC=$?
        KVNC_STOP_HOW="already-exited"
        log_fail "guest $KVNC_TAG qemu had already exited (status $KVNC_STOP_RC) before the test stopped it"
        kvnc_serial_tail 15
        tail -n 15 "$KVNC_QLOG" 2>/dev/null | sed 's/^/    [qemu] /'
        return 1
    fi
    if [ "$KVNC_GUEST" = user ]; then
        kvnc_qmp system_powerdown
        kst_n=0
        while [ "$kst_n" -lt "${SHUTDOWN_TIMEOUT:-8}" ] && kvnc_alive "$kst_pid"; do
            sleep 1
            kst_n=$((kst_n + 1))
        done
        KVNC_STOP_HOW=powerdown
    fi
    if kvnc_alive "$kst_pid"; then
        KVNC_STOP_HOW=quit
        kvnc_qmp quit
        kst_n=0
        while [ "$kst_n" -lt 10 ] && kvnc_alive "$kst_pid"; do
            sleep 1
            kst_n=$((kst_n + 1))
        done
    fi
    if kvnc_alive "$kst_pid"; then
        KVNC_STOP_HOW=killed
        kill -9 "$kst_pid" 2>/dev/null
    fi
    wait "$kst_pid" 2>/dev/null
    KVNC_STOP_RC=$?
    log_info "guest $KVNC_TAG ended via $KVNC_STOP_HOW rc=$KVNC_STOP_RC"
    if [ "$KVNC_STOP_HOW" = killed ] || [ "$KVNC_STOP_RC" -ne 0 ]; then
        tail -n 15 "$KVNC_QLOG" 2>/dev/null | sed 's/^/    [qemu] /'
        return 1
    fi
    return 0
}

# kvnc_cleanup
# Kill any guest still running. Safe to call repeatedly.
kvnc_cleanup() {
    for kc_p in $KVNC_PIDS; do
        if kill -0 "$kc_p" 2>/dev/null; then
            kill -9 "$kc_p" 2>/dev/null || true
        fi
        wait "$kc_p" 2>/dev/null || true
    done
    KVNC_PIDS=""
    if command -v lv_stop_load >/dev/null 2>&1; then
        lv_stop_load
    fi
    return 0
}

# kvnc_fb_check <fetch-output-file>
# Sanity checks on a fetch output file: sets KVNC_FB_MSG, returns 0 when the
# client succeeded, dimensions are non-zero and at least one rectangle came.
kvnc_fb_check() {
    kf_out="$1"
    kf_w=$(kvnc_val "$kf_out" width)
    kf_h=$(kvnc_val "$kf_out" height)
    kf_r=$(kvnc_val "$kf_out" rects)
    KVNC_FB_MSG="rc=$KVNC_RC ${kf_w:-?}x${kf_h:-?} rects=${kf_r:-?} hash=$(kvnc_val "$kf_out" hash | cut -c1-16)"
    [ "$KVNC_RC" -eq 0 ] && lv_is_uint "$kf_w" && lv_is_uint "$kf_h" && [ "$kf_w" -gt 0 ] && [ "$kf_h" -gt 0 ] && lv_is_uint "$kf_r" && [ "$kf_r" -ge 1 ]
}

# kvnc_dmesg_record <evidence-dir>
# Scan the kernel log lines added since lv_dmesg_mark for KVM/vGIC/EL2 fault
# lines and record the verdict, printing the window, both patterns, each
# counted line and the totals.
kvnc_dmesg_record() {
    kd_out=$(lv_dmesg_check "$1")
    kd_rc=$?
    printf '%s\n' "$kd_out" | sed -n '1p' | sed 's/^/    [dmesg] /'
    if [ "$kd_rc" -eq 2 ]; then
        test_result_record SKIP "kernel log unreadable (dmesg failed: $(head -n 1 "$1/dmesg_access.log" 2>/dev/null)), KVM fault scan not possible"
        return 0
    fi
    kd_subject='(^|[^[:alnum:]_])(kvm|vgic|gicv[0-9]*|el2)([^[:alnum:]_]|$)'
    kd_fault='error|fail|warn|bug|oops|unhandled|panic|call trace|abort'
    kd_new=$(wc -l <"$1/dmesg_new.log" 2>/dev/null | tr -d ' ')
    grep -Ei "$kd_subject" "$1/dmesg_new.log" >"$1/dmesg_subject.log" 2>/dev/null || true
    grep -vxF -f "$1/dmesg_faults.log" "$1/dmesg_subject.log" >"$1/dmesg_not_counted.log" 2>/dev/null || true
    kd_sub=$(wc -l <"$1/dmesg_subject.log" | tr -d ' ')
    kd_cnt=$(wc -l <"$1/dmesg_faults.log" 2>/dev/null | tr -d ' ')
    log_info "kernel log scan: source=dmesg window=lines after the suite start mark, lines read=${kd_new:-0}"
    log_info "  subject rule (collects a line): $kd_subject"
    log_info "  fault rule (counts a collected line): $kd_fault"
    kernel_log_scan_annotate "dmesg counted" fault "$1/dmesg_faults.log" 40 "$kd_fault"
    kernel_log_scan_annotate "dmesg not counted: no fault word" subject "$1/dmesg_not_counted.log" 20 "$kd_subject"
    log_info "  collected=${kd_sub:-0} counted=${kd_cnt:-0} not counted=$(wc -l <"$1/dmesg_not_counted.log" | tr -d ' ')"
    if [ "$kd_rc" -eq 0 ]; then
        test_result_record PASS "no KVM/vGIC/EL2 fault lines in the kernel log window (${kd_new:-0} lines read)"
    else
        test_result_record FAIL "KVM/vGIC/EL2 fault line in the kernel log during the run: $(head -n 1 "$1/dmesg_faults.log")"
    fi
}

# kvnc_common_opt <args...>
# Parse one option shared by every VNC suite. Sets KVNC_SHIFT.
# Returns 0 consumed, 1 not a common option, 2 missing or invalid value.
kvnc_common_opt() {
    case "$1" in
        --kernel|--rootfs|--cmdline|--mem-mb|--vcpus|--boot-timeout|--shutdown-timeout|--update-timeout)
            [ $# -ge 2 ] || return 2
            case "$1" in
                --kernel) GUEST_KERNEL="$2" ;;
                --rootfs) GUEST_ROOTFS="$2" ;;
                --cmdline) GUEST_CMDLINE="$2" ;;
                --mem-mb) lv_min_uint "$2" 64 || return 2; GUEST_MEM_MB="$2" ;;
                --vcpus) lv_min_uint "$2" 1 || return 2; GUEST_VCPUS="$2" ;;
                --boot-timeout) lv_min_uint "$2" 1 || return 2; GUEST_BOOT_TIMEOUT="$2" ;;
                --shutdown-timeout) lv_min_uint "$2" 1 || return 2; SHUTDOWN_TIMEOUT="$2" ;;
                --update-timeout) lv_min_uint "$2" 1 || return 2; UPDATE_TIMEOUT="$2" ;;
            esac
            KVNC_SHIFT=2
            return 0
            ;;
    esac
    return 1
}

# kvnc_common_usage
# Print the usage lines of the shared options.
kvnc_common_usage() {
    cat <<EOF
  --kernel FILE           boot this guest kernel instead of the built-in console guest
  --rootfs FILE           guest initrd (cpio) or raw disk image for --kernel
  --cmdline STRING        guest kernel command line for --kernel (default console=ttyAMA0 earlycon panic=0; the marker is appended)
  --mem-mb N              guest memory in MiB (default ${GUEST_MEM_MB:-256})
  --vcpus N               guest vCPUs (default ${GUEST_VCPUS:-1})
  --boot-timeout SEC      wait for the guest console marker (default ${GUEST_BOOT_TIMEOUT:-90})
  --shutdown-timeout SEC  --kernel guests: wait after system_powerdown before QMP quit (default ${SHUTDOWN_TIMEOUT:-8})
  --update-timeout SEC    wait for the framebuffer to show the guest output (default ${UPDATE_TIMEOUT:-30})
EOF
}

# kvnc_fd_count
# Print the number of open file descriptors of the current guest's qemu.
kvnc_fd_count() {
    find "/proc/$KVNC_PID/fd" -type l 2>/dev/null | wc -l | tr -d ' '
}

# kvnc_fd_targets
# Print the target of every open file descriptor of the current guest's qemu.
kvnc_fd_targets() {
    find "/proc/$KVNC_PID/fd" -type l -exec readlink {} \; 2>/dev/null
}

# kvnc_rss_kb
# Print VmRSS in kB of the current guest's qemu.
kvnc_rss_kb() {
    awk '/^VmRSS:/ { print $2 }' "/proc/$KVNC_PID/status" 2>/dev/null
}
