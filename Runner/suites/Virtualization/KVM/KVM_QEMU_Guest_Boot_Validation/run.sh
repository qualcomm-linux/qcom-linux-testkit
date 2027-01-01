#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Boot a QEMU/KVM guest to userspace once per requested vCPU count and drive
# it over its virtio console: the guest init prints a ready line (vCPU count,
# online mask, kernel release, uptime) on hvc0, the host sends a command that
# only a running shell can answer, then "poweroff -f", and QEMU must exit 0.
# The time from the QEMU start to the ready line is printed as a KPI line.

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

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kvm.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kvm_guest.sh"

TESTNAME="KVM_QEMU_Guest_Boot_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
# --res-file lets the KPI wrapper keep one result per boot.
prev=""
for arg in "$@"; do
    if [ "$prev" = "--res-file" ]; then
        RES_FILE="$arg"
    fi
    prev="$arg"
done
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

usage() {
    cat <<USAGE
Usage: $0 [options]
  --vcpus LIST        space separated vCPU counts, one guest boot each; "max"
                      is the number of online host CPUs (default: 1 2 max)
  --kernel FILE       guest kernel image (default: the host /boot image)
  --busybox FILE      busybox used for the guest initramfs (default: PATH)
  --mem MiB           guest memory (default: 512)
  --guest-timeout S   bound for each phase: ready line, command answer and
                      power off (default: 120)
  --outdir DIR        evidence directory (default: ./results/$TESTNAME)
  --res-file FILE     result file (default: $TESTNAME.res next to run.sh)
  --allow-tcg         run TCG-emulated guests when /dev/kvm is absent
                      (default: SKIP, a TCG guest is not KVM coverage;
                      also ALLOW_TCG=1 in the environment)
  -h, --help
USAGE
}

VCPUS="1 2 max"
KERNEL_OPT=""
BUSYBOX_OPT=""
GUEST_MEM=512
GUEST_TIMEOUT=120
OUTDIR_OPT=""
ALLOW_TCG="${ALLOW_TCG:-0}"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --vcpus) VCPUS="${2:-}"; shift 2 || break ;;
        --kernel) KERNEL_OPT="${2:-}"; shift 2 || break ;;
        --busybox) BUSYBOX_OPT="${2:-}"; shift 2 || break ;;
        --mem) GUEST_MEM="${2:-}"; shift 2 || break ;;
        --guest-timeout) GUEST_TIMEOUT="${2:-}"; shift 2 || break ;;
        --outdir) OUTDIR_OPT="${2:-}"; shift 2 || break ;;
        --res-file) shift 2 || break ;;
        --allow-tcg) ALLOW_TCG=1; shift ;;
        -h|--help) usage; test_result_finish SKIP "$TESTNAME SKIP - usage requested" ;;
        *) usage; test_result_finish FAIL "$TESTNAME FAIL - unknown or incomplete option: $1" ;;
    esac
done
if [ "$#" -gt 0 ]; then
    usage
    test_result_finish FAIL "$TESTNAME FAIL - option is missing its value"
fi

for v in GUEST_MEM GUEST_TIMEOUT; do
    val=""
    eval "val=\${$v}"
    case "$val" in
        ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME FAIL - $v must be a positive integer, got '$val'" ;;
    esac
done
HOST_CPUS="$(online_cpu_count)"
CELLS=""
for v in $VCPUS; do
    [ "$v" = max ] && v="$HOST_CPUS"
    case "$v" in
        ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME FAIL - --vcpus entries must be positive integers or 'max', got '$v'" ;;
    esac
    if [ "$v" -gt "$HOST_CPUS" ]; then
        test_result_finish FAIL "$TESTNAME FAIL - --vcpus $v exceeds the $HOST_CPUS online host CPUs"
    fi
    case " $CELLS " in
        *" $v "*) ;;
        *) CELLS="$CELLS $v" ;;
    esac
done
CELLS="${CELLS# }"
[ -n "$CELLS" ] || test_result_finish FAIL "$TESTNAME FAIL - empty --vcpus list"

WORK=""
QEMU_PID=""
READER_PID=""

stop_guest() {
    kvm_guest_stop "$QEMU_PID"
    QEMU_PID=""
    kvm_guest_stop "$READER_PID"
    READER_PID=""
}
cleanup() {
    stop_guest
    if [ -n "$WORK" ] && [ -d "$WORK" ]; then
        rm -rf "$WORK"
    fi
    WORK=""
}
on_signal() {
    cleanup
    test_result_finish FAIL "$TESTNAME FAIL - interrupted"
}
trap on_signal HUP INT TERM

test_path=$(find_test_case_by_name "$TESTNAME")
if [ -n "$test_path" ] && [ -d "$test_path" ]; then
    cd "$test_path" || test_result_finish SKIP "$TESTNAME SKIP - cannot cd into $test_path"
fi
RESULT_DIR="${OUTDIR_OPT:-$PWD/results/$TESTNAME}"
mkdir -p "$RESULT_DIR" || test_result_finish FAIL "$TESTNAME FAIL - cannot create $RESULT_DIR"

log_info "-------------------Starting $TESTNAME Testcase----------------------------"
log_info "Selection: vcpus='$VCPUS' -> cells '$CELLS' (host online CPUs $HOST_CPUS) mem=${GUEST_MEM}M timeout=${GUEST_TIMEOUT}s per phase"
# Seed the wall clock and give time synchronization a bounded chance
# (TIME_SYNC_WAIT, 0 from the KPI wrapper, which waited already). Every
# duration below is monotonic.
ensure_reasonable_clock || :
wait_for_time_sync || :
log_info "Host: kernel=$(uname -r 2>/dev/null) arch=$(uname -m 2>/dev/null) uid=$(id -u 2>/dev/null) evidence=$RESULT_DIR"

skip_all() {
    test_result_record SKIP "$1"
    cleanup
    test_result_finish
}

for dep in mkfifo cat tr grep tail wc mktemp; do
    command -v "$dep" >/dev/null 2>&1 || skip_all "host tool '$dep' is missing"
done

QEMU_BIN="$(kvm_find_qemu_binary 2>/dev/null || true)"
[ -n "$QEMU_BIN" ] ||
    skip_all "qemu-system binary is not installed: this image does not ship QEMU (Yocto ships it through packagegroup-qcom-virtualization; the native distro images do not, see the README Image applicability)"
case "${QEMU_BIN##*/}" in
    qemu-system-aarch64) ;;
    *) skip_all "only qemu-system-aarch64 guests are supported, found $QEMU_BIN" ;;
esac
QEMU_HELP_DEVICES="$("$QEMU_BIN" -device help 2>&1 || true)"
for qdev in virtio-serial-pci virtconsole; do
    case "$QEMU_HELP_DEVICES" in
        *"\"$qdev\""*) ;;
        *) skip_all "$QEMU_BIN has no $qdev device (virtio console)" ;;
    esac
done

KERNEL_ERR="$RESULT_DIR/kernel-find.err"
GUEST_KERNEL="$(kvm_guest_find_kernel "$KERNEL_OPT" 2>"$KERNEL_ERR" || true)"
if [ -s "$KERNEL_ERR" ]; then
    while IFS= read -r kline; do
        log_warn "guest kernel lookup: $kline"
    done <"$KERNEL_ERR"
fi
rm -f "$KERNEL_ERR"
if [ -z "$GUEST_KERNEL" ]; then
    kvm_guest_kernel_diag
    skip_all "no readable guest kernel image (/boot/Image, /boot/vmlinuz, a /boot deployment directory, UKI or module dir, or --kernel)"
fi
BUSYBOX_BIN="$BUSYBOX_OPT"
[ -n "$BUSYBOX_BIN" ] || BUSYBOX_BIN="$(command -v busybox 2>/dev/null || true)"
if [ -z "$BUSYBOX_BIN" ] || [ ! -x "$BUSYBOX_BIN" ]; then
    skip_all "busybox is not installed (needed for the guest initramfs)"
fi

kvm_guest_select_accel "$ALLOW_TCG" "$RESULT_DIR/kvm-host"
case $? in
    0) ;;
    1)
        kvm_check_device_node
        test_result_finish FAIL "$TESTNAME FAIL - /dev/kvm exists but is not a usable character device: $(ls -l /dev/kvm 2>&1)"
        ;;
    3)
        test_result_finish FAIL "$TESTNAME FAIL - /dev/kvm is not present although this kernel should provide KVM: $KVM_GUEST_ACCEL_WHY"
        ;;
    *)
        skip_all "/dev/kvm is not present and KVM is not available or not established on this boot ($KVM_GUEST_ACCEL_WHY); a TCG guest is not KVM coverage, --allow-tcg runs one"
        ;;
esac
[ "$KVM_GUEST_ACCEL" = tcg ] && log_warn "/dev/kvm is not present, guests run with TCG emulation (--allow-tcg); these results are not KVM coverage"
POLL="$(kvm_guest_poll_interval)"
log_info "Guest: qemu=$QEMU_BIN accel=$KVM_GUEST_ACCEL kernel=$GUEST_KERNEL busybox=$BUSYBOX_BIN console poll=${POLL}s"

WORK="$(mktemp -d "$RESULT_DIR/kvm-guest-boot.XXXXXX")" || skip_all "cannot create a work directory under $RESULT_DIR"
chmod 755 "$WORK"
EXPLICIT=0
[ -n "$KERNEL_OPT" ] && EXPLICIT=1
stage_msg="$(kvm_guest_stage_kernel "$GUEST_KERNEL" "$WORK/kernel" "$EXPLICIT")"
case $? in
    0) log_info "Guest kernel: $stage_msg" ;;
    2) skip_all "$stage_msg" ;;
    *)
        cleanup
        test_result_finish FAIL "$TESTNAME FAIL - cannot stage the guest kernel $GUEST_KERNEL"
        ;;
esac
chmod 644 "$WORK/kernel"
HOST_REL="$(uname -r 2>/dev/null)"
EXPECT_REL=""
if kvm_guest_image_release_match "$WORK/kernel" "$HOST_REL"; then
    EXPECT_REL="$HOST_REL"
    log_info "Guest kernel embeds the running release $HOST_REL: the guest must report it"
else
    log_info "Guest kernel does not embed 'Linux version $HOST_REL ' (compressed or another build): its release is printed, not compared"
fi
# A kernel with the virtio console as a module gets it from the initramfs
# (only for the running kernel, whose modules match its vermagic).
KVM_GUEST_STAGED_MODS=""
if [ "$EXPLICIT" -eq 0 ] && [ -n "$EXPECT_REL" ] &&
   { "$BUSYBOX_BIN" --list 2>/dev/null | grep -qx insmod || command -v insmod >/dev/null 2>&1; }; then
    KVM_GUEST_STAGED_MODS="$(kvm_guest_stage_modules "$WORK/modstage" virtio_console 2>/dev/null || true)"
fi
log_info "Guest modules staged in the initramfs: ${KVM_GUEST_STAGED_MODS:-none}"
cfg_miss="$(kvm_guest_missing_builtin CONFIG_BLK_DEV_INITRD CONFIG_DEVTMPFS CONFIG_PROC_FS CONFIG_SYSFS CONFIG_PCI CONFIG_PCI_HOST_GENERIC CONFIG_VIRTIO_PCI CONFIG_SERIAL_AMBA_PL011_CONSOLE CONFIG_VIRTIO_CONSOLE:virtio_console)"
case $? in
    0) log_info "Guest kernel config: initramfs, devtmpfs, PCI, virtio-pci, PL011 console and virtio console present" ;;
    1) skip_all "guest kernel lacks: $cfg_miss (only modules staged in the initramfs count: ${KVM_GUEST_STAGED_MODS:-none})" ;;
    *) log_warn "kernel config is not readable, guest kernel features are not verified; a guest that does not boot is judged on its console" ;;
esac
miss_init="$(kvm_guest_build_initrd "$BUSYBOX_BIN" "$WORK" "$WORK/initrd.cpio" "$WORK/modstage")"
irc=$?
if [ "$irc" -eq 2 ]; then
    skip_all "neither busybox nor the host provides applet '$miss_init' needed by the guest init"
elif [ "$irc" -ne 0 ]; then
    cleanup
    test_result_finish FAIL "$TESTNAME FAIL - cannot build the guest initramfs"
fi
chmod 644 "$WORK/initrd.cpio"
log_info "Guest initramfs: $(wc -c <"$WORK/initrd.cpio" | tr -d ' ') bytes"

KLOG_MARK="$(kernel_log_mark 2>/dev/null || true)"
TIMEOUT_MS=$((GUEST_TIMEOUT * 1000))

# show_guest <cell-dir> <label>
# Print the guest evidence of one boot: the whole virtio console and the key
# lines of the kernel console, and keep both in the results directory.
show_guest() {
    sg_dir="$1"
    tr -d '\r' <"$sg_dir/console.log" 2>/dev/null | while IFS= read -r l; do log_info "[hvc0 $2] $l"; done
    grep -E 'Linux version|smp: Brought up|psci: |Run /init|TK_|reboot: |Kernel panic' "$sg_dir/serial.log" 2>/dev/null |
        tr -d '\r' | head -n 40 | while IFS= read -r l; do log_info "[ttyAMA0 $2] $l"; done
    cp "$sg_dir/console.log" "$RESULT_DIR/console-$2.log" 2>/dev/null
    cp "$sg_dir/serial.log" "$RESULT_DIR/serial-$2.log" 2>/dev/null
    cp "$sg_dir/qemu.out" "$RESULT_DIR/qemu-$2.out" 2>/dev/null
}

# fail_tail <cell-dir> <label>
# Print the bounded kernel console tail and the QEMU output of a failed boot.
fail_tail() {
    kvm_guest_log_tail "$1/serial.log" "$2" 60
    if [ -s "$1/qemu.out" ]; then
        log_info "$2: qemu output (last 20 lines):"
        tail -n 20 "$1/qemu.out"
    fi
}

# wait_qemu_exit <timeout-ms>: 0 when QEMU exited, 1 when it still runs.
wait_qemu_exit() {
    monotonic_ms_now
    wqe_end=$((MONOTONIC_MS + $1))
    while kill -0 "$QEMU_PID" 2>/dev/null; do
        monotonic_ms_now
        [ "$MONOTONIC_MS" -lt "$wqe_end" ] || return 1
        sleep "$POLL"
    done
    return 0
}

run_cell() {
    rc_n="$1"
    lbl="vcpus=$rc_n"
    cdir="$WORK/cell-$rc_n"
    mkdir -p "$cdir" || { test_result_record FAIL "$lbl: cannot create $cdir"; return 0; }
    if ! mkfifo "$cdir/con.in" "$cdir/con.out"; then
        test_result_record FAIL "$lbl: cannot create the virtio console FIFOs in $cdir"
        return 0
    fi
    : >"$cdir/serial.log"
    : >"$cdir/console.log"
    # QEMU opens both FIFOs read-write, so the guest console input never sees
    # an end of file and the reader below ends when QEMU exits.
    cat "$cdir/con.out" >"$cdir/console.log" 2>/dev/null &
    READER_PID=$!
    exp_online=0
    [ "$rc_n" -gt 1 ] && exp_online="0-$((rc_n - 1))"
    # KVM_GUEST_QEMU_MACH holds several options and is split on purpose.
    # shellcheck disable=SC2086
    set -- "$QEMU_BIN" $KVM_GUEST_QEMU_MACH -smp "$rc_n" -m "${GUEST_MEM}M" -display none -monitor none \
        -no-reboot -nic none -serial "file:$cdir/serial.log" \
        -device virtio-serial-pci,id=vser0 -chardev "pipe,id=tkcon,path=$cdir/con" \
        -device virtconsole,chardev=tkcon \
        -kernel "$WORK/kernel" -initrd "$WORK/initrd.cpio" \
        -append "console=ttyAMA0 rdinit=/init panic=-1 tk_mode=boot"
    log_info "=== $lbl: run: $(shell_quote_args "$@") </dev/null >$(shell_quote_args "$cdir/qemu.out") 2>&1 & ==="
    monotonic_ms_now
    t0=$MONOTONIC_MS
    "$@" </dev/null >"$cdir/qemu.out" 2>&1 &
    QEMU_PID=$!
    log_info "$lbl: qemu pid=$QEMU_PID, virtio console pipe $cdir/con.in (host to guest) and $cdir/con.out (guest to host)"

    kvm_guest_console_wait "$cdir/console.log" '^TK_READY ' "$TIMEOUT_MS" "$QEMU_PID" "$POLL"
    wrc=$?
    if [ "$wrc" -ne 0 ]; then
        why="no ready line on the virtio console within ${GUEST_TIMEOUT}s"
        if [ "$wrc" -eq 1 ]; then
            wait "$QEMU_PID" 2>/dev/null
            why="QEMU exited with status $? before the ready line"
            qerr="$(grep -m 1 'qemu-system-[a-z0-9_]*:' "$cdir/qemu.out" 2>/dev/null | tr -d '\r' | cut -c1-200)"
            [ -n "$qerr" ] || qerr="$(grep -v '^[[:space:]]*$' "$cdir/qemu.out" 2>/dev/null | tail -n 1 | tr -d '\r' | cut -c1-200)"
            [ -n "$qerr" ] && why="$why (qemu: $qerr)"
        fi
        if grep -q '^TK_HVC=missing' "$cdir/serial.log" 2>/dev/null; then
            why="$why; the guest init found no /dev/hvc0 ($(grep -m 1 '^TK_HVC' "$cdir/serial.log" | tr -d '\r'))"
        elif ! grep -q '^TK_BOOT' "$cdir/serial.log" 2>/dev/null; then
            why="$why; the guest never reached its init"
        fi
        stop_guest
        show_guest "$cdir" "$rc_n"
        fail_tail "$cdir" "$lbl"
        test_result_record FAIL "$lbl: $why"
        return 0
    fi
    ready_ms=$((KVM_GUEST_SEEN_MS - t0))
    tr -d '\r' <"$cdir/console.log" >"$cdir/console.txt"
    line="$(grep -m 1 '^TK_READY ' "$cdir/console.txt")"
    # kv_lines_tsv prints "-" for a key the ready line lacks, and an empty
    # cell for a key with no value, so split by column, never by whitespace.
    ready_row="$(kv_lines_tsv "$cdir/console.txt" TK_READY vcpus online kernel uptime | head -n 1)"
    g_vcpus="$(printf '%s\n' "$ready_row" | cut -f1)"
    g_online="$(printf '%s\n' "$ready_row" | cut -f2)"
    g_kernel="$(printf '%s\n' "$ready_row" | cut -f3)"
    g_up="$(printf '%s\n' "$ready_row" | cut -f4)"
    [ "$g_vcpus" = - ] && g_vcpus=""
    [ "$g_online" = - ] && g_online=""
    [ "$g_kernel" = - ] && g_kernel=""
    [ "$g_up" = - ] && g_up=""
    test_result_record PASS "$lbl: guest reached userspace and printed its ready line on hvc0 in ${ready_ms} ms (guest uptime ${g_up:-?} s, poll ${POLL}s)"
    echo "[KPI] kvm_guest_ready vcpus=$rc_n ready_ms=$ready_ms guest_uptime_s=${g_up:-unknown} accel=$KVM_GUEST_ACCEL poll_s=$POLL"

    smp="$(grep -m 1 'smp: Brought up' "$cdir/serial.log" 2>/dev/null | tr -d '\r' | sed 's/^\[[^]]*\] *//')"
    smp_note=""
    [ -n "$smp" ] && smp_note="; kernel: $smp"
    if [ "$g_vcpus" = "$rc_n" ] && [ "$g_online" = "$exp_online" ]; then
        test_result_record PASS "$lbl: guest has $g_vcpus vCPUs online ($g_online)$smp_note"
    else
        test_result_record FAIL "$lbl: guest reports vcpus=${g_vcpus:-none} online=${g_online:-none}, expected $rc_n and $exp_online$smp_note"
    fi

    if [ -z "$g_kernel" ]; then
        test_result_record FAIL "$lbl: the ready line carries no kernel release: '$line'"
    elif [ -n "$EXPECT_REL" ] && [ "$g_kernel" != "$EXPECT_REL" ]; then
        test_result_record FAIL "$lbl: guest runs kernel $g_kernel, the staged image is $EXPECT_REL"
    elif [ -n "$EXPECT_REL" ]; then
        test_result_record PASS "$lbl: guest kernel release $g_kernel matches the staged image"
    else
        test_result_record PASS "$lbl: guest kernel release $g_kernel"
    fi

    # The console echoes the command line as typed; only a shell evaluating it
    # prints the product next to the nonce.
    nonce="$$-$rc_n"
    sleep 1
    # shellcheck disable=SC2016
    cmd_text='echo "TK_CMD n='"$nonce"' $((6 * 7))"'
    log_info "$lbl: send over hvc0: $cmd_text (expect 'TK_CMD n=$nonce 42' within ${GUEST_TIMEOUT}s)"
    kvm_guest_console_send "$cdir/con.in" "$cmd_text" 5000 "$POLL" ||
        log_warn "$lbl: the command could not be written to the virtio console input"
    monotonic_ms_now
    t_cmd=$MONOTONIC_MS
    kvm_guest_console_wait "$cdir/console.log" "^TK_CMD n=$nonce 42\$" "$TIMEOUT_MS" "$QEMU_PID" "$POLL"
    crc=$?
    cwhy="${GUEST_TIMEOUT}s timeout"
    [ "$crc" -eq 1 ] && cwhy="QEMU exited"
    if [ "$crc" -eq 0 ]; then
        test_result_record PASS "$lbl: guest shell evaluated the command sent over the virtio console (TK_CMD n=$nonce 42) in $((KVM_GUEST_SEEN_MS - t_cmd)) ms"
    else
        test_result_record FAIL "$lbl: no 'TK_CMD n=$nonce 42' answer on the virtio console ($cwhy)"
    fi

    log_info "$lbl: send over hvc0: poweroff -f (expect QEMU exit 0 and 'reboot: Power down' within ${GUEST_TIMEOUT}s)"
    kvm_guest_console_send "$cdir/con.in" 'poweroff -f' 5000 "$POLL" ||
        log_warn "$lbl: poweroff -f could not be written to the virtio console input"
    monotonic_ms_now
    t_off=$MONOTONIC_MS
    if wait_qemu_exit "$TIMEOUT_MS"; then
        wait "$QEMU_PID" 2>/dev/null
        qrc=$?
        monotonic_ms_now
        off_ms=$((MONOTONIC_MS - t_off))
        QEMU_PID=""
        stop_guest
        show_guest "$cdir" "$rc_n"
        if grep -q 'Kernel panic' "$cdir/serial.log" 2>/dev/null; then
            fail_tail "$cdir" "$lbl"
            test_result_record FAIL "$lbl: guest kernel panicked instead of powering off ($(grep -m 1 'Kernel panic' "$cdir/serial.log" | tr -d '\r'))"
        elif [ "$qrc" -ne 0 ]; then
            fail_tail "$cdir" "$lbl"
            test_result_record FAIL "$lbl: QEMU exited with status $qrc after poweroff -f, expected 0"
        elif ! grep -q 'reboot: Power down' "$cdir/serial.log" 2>/dev/null; then
            fail_tail "$cdir" "$lbl"
            test_result_record FAIL "$lbl: QEMU exited 0 but the guest kernel printed no 'reboot: Power down', the power-off path is not proven"
        else
            test_result_record PASS "$lbl: guest powered off ('reboot: Power down') and QEMU exited 0 in $off_ms ms"
        fi
    else
        stop_guest
        show_guest "$cdir" "$rc_n"
        fail_tail "$cdir" "$lbl"
        test_result_record FAIL "$lbl: QEMU still running ${GUEST_TIMEOUT}s after poweroff -f"
    fi
    rm -f "$cdir/con.in" "$cdir/con.out"
    return 0
}

for c in $CELLS; do
    run_cell "$c"
done

log_info "=== host kernel log window ==="
WIN="$RESULT_DIR/dmesg-window.log"
if [ -n "$KLOG_MARK" ] && kernel_log_since "$KLOG_MARK" "$WIN" 2>/dev/null; then
    log_info "host kernel log window since the run start mark: $KERNEL_LOG_SINCE_STATUS"
    kvm_kernel_log_scan "$WIN" "$RESULT_DIR" "the KVM guest boots"
    if [ "$KVM_SCAN_ERR_N" -gt 0 ]; then
        test_result_record FAIL "host kernel logged $KVM_SCAN_ERR_N KVM error line(s) during the guest boots, first: $KVM_SCAN_ERR_FIRST"
    fi
    if [ "$KVM_SCAN_FAULT_RC" -eq 0 ]; then
        test_result_record FAIL "host kernel fault block attributed to kvm/vgic during the guest boots ($KVM_SCAN_FAULT_N fault header line(s)), first: $KVM_SCAN_FAULT_FIRST"
    elif [ "$KVM_SCAN_FAULT_RC" -eq 2 ]; then
        log_warn "host kernel log window could not be split, fault window not checked"
    fi
else
    log_warn "host kernel log unavailable, fault window not checked"
fi
if [ "${TEST_RESULT_FAIL_COUNT:-0}" -gt 0 ]; then
    kvm_host_log_since "$KLOG_MARK" "$RESULT_DIR/dmesg-window.log" host-dmesg
fi

cleanup
test_result_finish
