#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Helpers that boot a QEMU/KVM guest with an emulated i6300esb watchdog.

# kvm_wdg_kernel_usable <file> - 0 for a readable regular file that is not a
# config, signature, checksum or metadata companion of a kernel image.
kvm_wdg_kernel_usable() {
    [ -f "$1" ] && [ -r "$1" ] || return 1
    case "$1" in
        *.config|*.sig|*.sha*|*.json|*.md5|*.txt|*.map|*.hmac|*.sign|*.dtb|*.dtbo) return 1 ;;
    esac
    return 0
}

# kvm_wdg_kernel_matches <file> [release] - 0 when the image belongs to the
# release (default uname -r): the name carries it or the image embeds
# "Linux version <release> " (plain or gzip compressed).
kvm_wdg_kernel_matches() {
    kwm_rel="${2:-$(uname -r)}"
    case "$1" in
        *"$kwm_rel"*) return 0 ;;
    esac
    if grep -aqF "Linux version $kwm_rel " "$1" 2>/dev/null; then
        return 0
    fi
    if command -v gzip >/dev/null 2>&1; then
        if gzip -dc "$1" 2>/dev/null | grep -aqF "Linux version $kwm_rel "; then
            return 0
        fi
    fi
    return 1
}

# kvm_wdg_uki_kernel <file> - print the path of a kernel usable by qemu -kernel.
# A unified kernel image (PE/EFI file with a .linux section, as shipped in
# /boot/EFI/Linux on the systemd-boot images) is unpacked to
# ${WORK_ROOT:-.}/guest-uki-<name>.Image; any other file is printed as is.
# Returns 1 when an .efi file holds no kernel.
kvm_wdg_uki_kernel() {
    case "$1" in
        *.efi) ;;
        *) printf '%s\n' "$1"; return 0 ;;
    esac
    kwu_out="${WORK_ROOT:-.}/guest-uki-$(basename "$1" .efi).Image"
    mkdir -p "$(dirname "$kwu_out")" 2>/dev/null || true
    log_info "cmd: python3 ${TOOLS:-Runner/utils}/kvm_uki_extract.py $1 $kwu_out" >&2
    if ! python3 "${TOOLS:-Runner/utils}/kvm_uki_extract.py" "$1" "$kwu_out" >&2; then
        return 1
    fi
    printf '%s\n' "$kwu_out"
}

# kvm_wdg_find_kernel [explicit] - print a guest kernel image path. An
# explicit path is used as given. Otherwise the first candidate that belongs
# to the running kernel wins (its i6300esb module then loads in the guest);
# when none can be tied to uname -r the first usable candidate is printed and
# the mismatch is logged to stderr.
kvm_wdg_find_kernel() {
    if [ -n "${1:-}" ]; then
        [ -r "$1" ] || return 1
        kvm_wdg_uki_kernel "$1"
        return $?
    fi
    kwf_rel=$(uname -r)
    kwf_first=""
    kwf_list=$(
        for kwf_k in /boot/Image /boot/Image.gz /boot/Image-"$kwf_rel" /boot/vmlinuz-"$kwf_rel" /boot/vmlinuz \
            /usr/lib/modules/"$kwf_rel"/Image /usr/lib/modules/"$kwf_rel"/vmlinuz \
            /lib/modules/"$kwf_rel"/Image /lib/modules/"$kwf_rel"/vmlinuz \
            /boot/ostree/*/Image /boot/ostree/*/vmlinuz* /boot/ostree/*/Image.gz \
            /boot/EFI/Linux/Image /boot/efi/Image; do
            printf '%s\n' "$kwf_k"
        done
        find /boot -maxdepth 4 -type f \( -name 'Image' -o -name 'Image.gz' -o -name 'Image-*' -o -name 'vmlinuz*' \) 2>/dev/null | sort
        find /boot/EFI/Linux /boot/efi/EFI/Linux -maxdepth 1 -type f -name '*.efi' 2>/dev/null | sort
    )
    for kwf_k in $kwf_list; do
        kvm_wdg_kernel_usable "$kwf_k" || continue
        kwf_k=$(kvm_wdg_uki_kernel "$kwf_k") || continue
        if [ -z "$kwf_first" ]; then
            kwf_first="$kwf_k"
        fi
        if kvm_wdg_kernel_matches "$kwf_k" "$kwf_rel"; then
            printf '%s\n' "$kwf_k"
            return 0
        fi
    done
    if [ -n "$kwf_first" ]; then
        echo "guest kernel $kwf_first cannot be tied to uname -r=$kwf_rel; using it as the first usable image" >&2
        printf '%s\n' "$kwf_first"
        return 0
    fi
    return 1
}

# kvm_wdg_stage_module <output> - copy the running kernel's i6300esb module
# (decompressed) to <output>. Returns 1 when the kernel has none, the guest
# then relies on the driver being built in.
kvm_wdg_stage_module() {
    if [ -n "${GUEST_KERNEL:-}" ] && [ -f "$GUEST_KERNEL" ] && ! kvm_wdg_kernel_matches "$GUEST_KERNEL"; then
        log_info "guest kernel $GUEST_KERNEL does not match uname -r=$(uname -r): module not staged, the guest needs i6300esb built in"
        return 1
    fi
    kwm_note="${WORK_ROOT:-.}/i6300esb-stage.txt"
    rm -f "$kwm_note"
    kwm_src=$(find "/lib/modules/$(uname -r)" -name 'i6300esb.ko*' 2>/dev/null | head -n 1)
    [ -n "$kwm_src" ] || return 1
    # gzip and xz use their tool when the image has it, else the python3
    # module (the suite requires python3); zstd has no python3 module.
    case "$kwm_src" in
        *.ko) kwm_cmd="cp $kwm_src $1"; cp "$kwm_src" "$1" ;;
        *.gz)
            if command -v gzip >/dev/null 2>&1; then
                kwm_cmd="gzip -dc $kwm_src"; gzip -dc "$kwm_src" >"$1"
            else
                kwm_cmd="python3 gzip -d $kwm_src"
                python3 -c 'import gzip,shutil,sys; shutil.copyfileobj(gzip.open(sys.argv[1]), open(sys.argv[2], "wb"))' "$kwm_src" "$1"
            fi ;;
        *.xz)
            if command -v xz >/dev/null 2>&1; then
                kwm_cmd="xz -dc $kwm_src"; xz -dc "$kwm_src" >"$1"
            else
                kwm_cmd="python3 lzma -d $kwm_src"
                python3 -c 'import lzma,shutil,sys; shutil.copyfileobj(lzma.open(sys.argv[1]), open(sys.argv[2], "wb"))' "$kwm_src" "$1"
            fi ;;
        *.zst)
            if ! command -v zstd >/dev/null 2>&1; then
                printf 'module %s found but could not be decompressed (zstd missing)\n' "$kwm_src" >"$kwm_note"
                log_warn "$(cat "$kwm_note")"
                return 1
            fi
            kwm_cmd="zstd -dc $kwm_src"; zstd -dc "$kwm_src" >"$1" ;;
        *) printf 'module %s has an unknown compression\n' "$kwm_src" >"$kwm_note"; log_warn "$(cat "$kwm_note")"; return 1 ;;
    esac 2>/dev/null
    kwm_rc=$?
    log_info "cmd: $kwm_cmd (rc=$kwm_rc)"
    if [ "$kwm_rc" -ne 0 ] || [ ! -s "$1" ]; then
        rm -f "$1"
        printf 'module %s found but staging it failed (%s rc=%s)\n' "$kwm_src" "$kwm_cmd" "$kwm_rc" >"$kwm_note"
        log_warn "$(cat "$kwm_note")"
        return 1
    fi
    log_info "guest initrd carries module $kwm_src for insmod when the driver is not built in"
    return 0
}

# kvm_wdg_pid_alive <pid> - 0 when the process runs. A zombie (exited, not yet
# reaped, as dash and BusyBox ash only reap on wait) or a missing entry is dead.
kvm_wdg_pid_alive() {
    if [ ! -r "/proc/$1/status" ]; then
        [ -d /proc/self ] && return 1
        kill -0 "$1" 2>/dev/null
        return $?
    fi
    kwl_st=$(sed -n 's/^State:[[:space:]]*\(.\).*/\1/p' "/proc/$1/status" 2>/dev/null)
    case "$kwl_st" in
        ''|Z|X) return 1 ;;
    esac
    return 0
}

# kvm_wdg_pid_fds <pid> - number of open descriptors of the process.
kvm_wdg_pid_fds() {
    kwn_n=0
    for kwn_e in "/proc/$1"/fd/*; do
        [ -e "$kwn_e" ] && kwn_n=$((kwn_n + 1))
    done
    printf '%s\n' "$kwn_n"
}

# kvm_wdg_pid_rss_kb <pid> - VmRSS in kB, 0 when unreadable.
kvm_wdg_pid_rss_kb() {
    kwr_v=$(sed -n 's/^VmRSS:[[:space:]]*\([0-9]*\).*/\1/p' "/proc/$1/status" 2>/dev/null)
    printf '%s\n' "${kwr_v:-0}"
}

# kvm_wdg_count_guests <dir> - number of live QEMU processes started by
# kvm_wdg_start in <dir>: the command line names the relative qmp.sock and the
# working directory is <dir> (this run's guests only, zombies excluded).
kvm_wdg_count_guests() {
    kwq_n=0
    kwq_want=$(cd "$1" 2>/dev/null && pwd -P) || kwq_want="$1"
    for kwq_d in /proc/[0-9]*; do
        [ -r "$kwq_d/cmdline" ] || continue
        if tr '\0' ' ' <"$kwq_d/cmdline" 2>/dev/null | grep -q -- "unix:qmp.sock,"; then
            kwq_cwd=$(cd "$kwq_d/cwd" 2>/dev/null && pwd -P) || continue
            [ "$kwq_cwd" = "$kwq_want" ] || continue
            kvm_wdg_pid_alive "${kwq_d#/proc/}" && kwq_n=$((kwq_n + 1))
        fi
    done
    printf '%s\n' "$kwq_n"
}

# Seconds the guest init waits for /dev/watchdog, a built-in driver included:
# the i6300esb PCI device binds during boot, possibly after init has started.
KWD_GUEST_DEV_WAIT=15

# kvm_wdg_busybox_applet <applet> <busybox> - print the busybox binary that
# provides <applet>: <busybox> itself, else a sibling of its resolved path or
# another busybox* binary in /bin, /usr/bin or /sbin. oe-core splits BusyBox
# (BUSYBOX_SPLIT_SUID): /bin/busybox is busybox.nosuid, and an applet marked
# BB_SUID_MAYBE (mount, with CONFIG_DESKTOP=y) is only in busybox.suid.
# Returns 1 when no binary lists the applet in "--list".
kvm_wdg_busybox_applet() {
    kba_real=$(readlink -f "$2" 2>/dev/null || printf '%s' "$2")
    for kba_b in "$2" "${kba_real%/*}"/busybox* /bin/busybox* /usr/bin/busybox* /sbin/busybox*; do
        if [ ! -f "$kba_b" ] || [ ! -x "$kba_b" ]; then
            continue
        fi
        if "$kba_b" --list 2>/dev/null | grep -qx "$1"; then
            printf '%s\n' "$kba_b"
            return 0
        fi
    done
    return 1
}

# kvm_wdg_esb_host_driver - print "present" when the running kernel has the
# i6300esb driver (registered as "i6300ESB timer" on the PCI bus,
# drivers/watchdog/i6300esb.c ESB_MODULE_NAME, or /sys/module/i6300esb for its
# parameters), else "absent".
kvm_wdg_esb_host_driver() {
    for keh_d in /sys/module/i6300esb /sys/bus/pci/drivers/i6300[eE][sS][bB]*; do
        if [ -d "$keh_d" ]; then
            printf 'present\n'
            return 0
        fi
    done
    printf 'absent\n'
}

# kvm_wdg_build_initrd <busybox> <workdir> <output>
# Build an uncompressed newc initramfs whose init arms /dev/watchdog and stops
# feeding it. kvm_initramfs.py copies the busybox interpreter and libraries and
# writes the archive, so neither ldd nor the cpio -o applet option (left out of
# the oe-core BusyBox defconfig) is needed. Its summary line goes to stdout.
# Without /dev/watchdog after KWD_GUEST_DEV_WAIT seconds the init prints the
# guest's driver, watchdog class and PCI device state (WDT_EVID lines), then
# WDT_DEV_ABSENT, and idles until the host stops QEMU (the oe-core BusyBox has
# no poweroff applet, and an init that exits panics the guest).
# The guest's /bin/busybox is a binary with sh; when that one lacks mount, the
# binary that has it is copied too as /bin/busybox.mount. A failed mount is
# reported as WDT_SETUP_FAIL so the host never judges an unmounted /sys or /dev.
kvm_wdg_build_initrd() {
    kwb_root="$2/initrd-root"
    kwb_out="$3"
    if ! kwb_bb=$(kvm_wdg_busybox_applet sh "$1"); then
        echo "no busybox binary next to $1 has the sh applet for the guest init"
        return 1
    fi
    if ! kwb_mb=$(kvm_wdg_busybox_applet mount "$kwb_bb"); then
        echo "no busybox binary next to $kwb_bb has the mount applet the guest init needs for /proc, /sys and /dev"
        return 1
    fi
    rm -rf "$kwb_root"
    mkdir -p "$kwb_root/bin" "$kwb_root/proc" "$kwb_root/sys" "$kwb_root/dev" || return 1
    cp "$kwb_bb" "$kwb_root/bin/busybox" || return 1
    kwb_mguest=/bin/busybox
    if [ "$(readlink -f "$kwb_mb")" != "$(readlink -f "$kwb_bb")" ]; then
        cp "$kwb_mb" "$kwb_root/bin/busybox.mount" || return 1
        chmod 755 "$kwb_root/bin/busybox.mount" || return 1
        kwb_mguest=/bin/busybox.mount
    fi
    echo "guest busybox: sh from $kwb_bb, mount from $kwb_mb"
    kvm_wdg_stage_module "$kwb_root/i6300esb.ko" || true
    printf '#!/bin/busybox sh\ndevwait=%s\nmb=%s\n' "$KWD_GUEST_DEV_WAIT" "$kwb_mguest" >"$kwb_root/init" || return 1
    cat >>"$kwb_root/init" <<'INIT'
bb=/bin/busybox
$mb mount -t proc proc /proc || echo "WDT_SETUP_FAIL mount proc rc=$?"
$mb mount -t sysfs sysfs /sys || echo "WDT_SETUP_FAIL mount sysfs rc=$?"
$mb mount -t devtmpfs dev /dev || echo "WDT_SETUP_FAIL mount devtmpfs rc=$?"
echo WDT_GUEST_BOOT
echo "WDT_GUEST_KERNEL $($bb uname -r)"
if [ ! -c /dev/watchdog ] && [ -f /i6300esb.ko ]; then
    hb=""
    for a in $($bb cat /proc/cmdline); do
        case "$a" in i6300esb.heartbeat=*) hb="heartbeat=${a#*=}" ;; esac
    done
    $bb insmod /i6300esb.ko ${hb:+"$hb"}
    echo "WDT_INSMOD rc=$?"
fi
n=0
while [ ! -c /dev/watchdog ] && [ "$n" -lt "$devwait" ]; do $bb sleep 1; n=$((n + 1)); done
echo "WDT_WAIT ${n}s"
if [ -c /dev/watchdog ]; then
    echo WDT_DEV_PRESENT
    exec 3>/dev/watchdog
    echo WDT_ARMED
    while true; do $bb sleep 3600; done
fi
drvdir=""
for d in /sys/bus/pci/drivers/*; do
    case "${d##*/}" in i6300[eE][sS][bB]*) drvdir=$d ;; esac
done
if [ -n "$drvdir" ]; then echo "WDT_EVID driver=present dir=$drvdir"; else echo "WDT_EVID driver=absent"; fi
for w in /sys/class/watchdog/*; do [ -e "$w" ] && echo "WDT_EVID watchdog_class ${w##*/}"; done
for d in /sys/bus/pci/devices/*; do
    [ -r "$d/vendor" ] || continue
    drv=none
    if [ -e "$d/driver" ]; then drv=$($bb readlink "$d/driver"); drv=${drv##*/}; fi
    echo "WDT_EVID pci ${d##*/} $($bb cat "$d/vendor"):$($bb cat "$d/device") driver=${drv:-bound}"
done
$bb dmesg | $bb grep -iE 'esb|watchdog|pci|defer' | $bb tail -n 20 | $bb sed 's/^/WDT_EVID dmesg /'
echo WDT_DEV_ABSENT
while true; do $bb sleep 3600; done
INIT
    chmod 755 "$kwb_root/init" || return 1
    if [ "$kwb_mguest" = /bin/busybox ]; then
        log_info "cmd: python3 ${TOOLS:-Runner/utils}/kvm_initramfs.py $kwb_root $kwb_out --elf /bin/busybox"
        python3 "${TOOLS:-Runner/utils}/kvm_initramfs.py" "$kwb_root" "$kwb_out" --elf /bin/busybox || return 1
    else
        log_info "cmd: python3 ${TOOLS:-Runner/utils}/kvm_initramfs.py $kwb_root $kwb_out --elf /bin/busybox --elf $kwb_mguest"
        python3 "${TOOLS:-Runner/utils}/kvm_initramfs.py" "$kwb_root" "$kwb_out" --elf /bin/busybox --elf "$kwb_mguest" || return 1
    fi
    [ -s "$kwb_out" ]
}

# kvm_wdg_prepare
# Inputs (globals): QEMU_BIN GUEST_KERNEL GUEST_INITRD WORK_ROOT.
# Resolves QEMU, the guest kernel and the initramfs. Sets QEMU_BIN,
# GUEST_KERNEL, GUEST_INITRD, WD_STYLE and KWD_MSG.
# Returns 0 ready, 1 FAIL (KWD_MSG says why), 2 SKIP (KWD_MSG says why).
# shellcheck disable=SC2034 # KWD_MSG is read by the callers.
kvm_wdg_prepare() {
    # shellcheck disable=SC2034 # Consumed by check_dependencies.
    CHECK_DEPS_RECOVER=0
    if ! check_dependencies grep awk sed mkdir uname python3 cat; then
        KWD_MSG="Image lacks tools needed to drive the guest (grep awk sed python3)"
        return 2
    fi
    kwp_dev=0
    kvm_check_device_node || kwp_dev=$?
    if [ "$kwp_dev" -ne 0 ]; then
        kwp_line=$(kvm_host_mode_line) || kwp_line="no kvm or CPU exception-level line in the kernel log"
        log_info "KVM host boot evidence: $kwp_line"
        if [ "$kwp_dev" -eq 2 ]; then
            KWD_MSG="No /dev/kvm on this target (kernel: $kwp_line)"
            return 2
        fi
        if [ ! -c /dev/kvm ]; then
            kwp_why="not a character device"
        elif [ ! -r /dev/kvm ]; then
            kwp_why="not readable by $(id -un 2>/dev/null || echo this user)"
        else
            kwp_why="not writable by $(id -un 2>/dev/null || echo this user)"
        fi
        KWD_MSG="/dev/kvm exists but is $kwp_why (kernel: $kwp_line)"
        return 1
    fi
    case "$QEMU_BIN" in
        ''|auto) QEMU_BIN=$(kvm_find_qemu_binary) || QEMU_BIN="" ;;
        *)
            kwp_req="$QEMU_BIN"
            QEMU_BIN=$(command -v "$kwp_req" 2>/dev/null || true)
            if [ -z "$QEMU_BIN" ] || [ ! -f "$QEMU_BIN" ] || [ ! -x "$QEMU_BIN" ]; then
                KWD_MSG="requested QEMU binary (--qemu/QEMU_BIN) '$kwp_req' is not found or not executable"
                return 1
            fi
            log_info "QEMU binary from --qemu/QEMU_BIN: $QEMU_BIN"
            ;;
    esac
    if [ -z "$QEMU_BIN" ]; then
        KWD_MSG="No qemu-system-aarch64 on this image"
        return 2
    fi
    if ! kvm_check_qemu_kvm_accel "$QEMU_BIN"; then
        KWD_MSG="$QEMU_BIN does not offer KVM acceleration"
        return 2
    fi
    if ! "$QEMU_BIN" -device help 2>&1 | grep -q i6300esb; then
        KWD_MSG="$QEMU_BIN has no i6300esb watchdog device"
        return 2
    fi
    if "$QEMU_BIN" -help 2>&1 | grep -q -- '^-action '; then
        WD_STYLE=action
    else
        WD_STYLE=legacy
    fi
    if ! GUEST_KERNEL=$(kvm_wdg_find_kernel "$GUEST_KERNEL"); then
        log_info "guest kernel search: uname -r=$(uname -r)"
        log_info "guest kernel search: /boot listing: $(find /boot -maxdepth 3 2>/dev/null | head -n 30 | tr '\n' ' ')"
        log_info "guest kernel search: modules dir: $(find /usr/lib/modules/"$(uname -r)" /lib/modules/"$(uname -r)" -maxdepth 1 2>/dev/null | head -n 20 | tr '\n' ' ')"
        KWD_MSG="No readable guest kernel image (set GUEST_KERNEL; looked in /boot, /boot/EFI/Linux (UKI), /boot/ostree, /usr/lib/modules/$(uname -r))"
        return 2
    fi
    if [ -z "$GUEST_INITRD" ]; then
        kwp_bb=$(command -v busybox 2>/dev/null || true)
        if [ -z "$kwp_bb" ]; then
            KWD_MSG="No GUEST_INITRD given and no busybox to build one from"
            return 2
        fi
        GUEST_INITRD="$WORK_ROOT/guest-initrd.cpio"
        if ! kwp_out=$(kvm_wdg_build_initrd "$kwp_bb" "$WORK_ROOT" "$GUEST_INITRD" 2>&1); then
            printf '%s\n' "$kwp_out"
            KWD_MSG="Could not build the guest initramfs from $kwp_bb: $(printf '%s\n' "$kwp_out" | tail -n 1)"
            return 1
        fi
        printf '%s\n' "$kwp_out"
    fi
    if [ ! -r "$GUEST_INITRD" ]; then
        KWD_MSG="Guest initrd not readable: $GUEST_INITRD"
        return 1
    fi
    log_info "guest kernel=$GUEST_KERNEL initrd=$GUEST_INITRD qemu=$QEMU_BIN action-option-style=$WD_STYLE"
    return 0
}

# kvm_wdg_abspath <path> - print <path> made absolute against $PWD.
kvm_wdg_abspath() {
    case "$1" in
        /*) printf '%s\n' "$1" ;;
        *) printf '%s/%s\n' "$PWD" "$1" ;;
    esac
}

# kvm_wdg_start <action> <dir>
# Start a guest in the background. Writes <dir>/qemu.pid, sets KWG_PID.
# QEMU runs with <dir> as its working directory and gets the QMP socket and
# the serial log as relative names: a Unix socket path must fit sun_path
# (108 bytes), and the LAVA test directory alone is longer than that.
# Inputs (globals): QEMU_BIN WD_STYLE GUEST_KERNEL GUEST_INITRD GUEST_MEM WDT_TIMEOUT.
kvm_wdg_start() {
    mkdir -p "$2" || return 1
    kws_kernel=$(kvm_wdg_abspath "$GUEST_KERNEL")
    kws_initrd=$(kvm_wdg_abspath "$GUEST_INITRD")
    : >"$2/console.log"
    if [ "$WD_STYLE" = action ]; then
        kws_a1="-action"
        kws_a2="watchdog=$1"
    else
        kws_a1="-watchdog-action"
        kws_a2="$1"
    fi
    kws_append="console=ttyAMA0 earlycon rdinit=/init i6300esb.heartbeat=$WDT_TIMEOUT"
    rm -f "$2/qmp.sock"
    log_info "qemu: cd $2 && $QEMU_BIN -machine virt,gic-version=host -cpu host -enable-kvm -smp 1 -m $GUEST_MEM -display none -monitor none -serial file:console.log -qmp unix:qmp.sock,server,nowait -device i6300esb $kws_a1 $kws_a2 -kernel $kws_kernel -initrd $kws_initrd -append '$kws_append' >qemu.out 2>&1"
    (
        cd "$2" || exit 1
        exec "$QEMU_BIN" -machine virt,gic-version=host -cpu host -enable-kvm -smp 1 \
            -m "$GUEST_MEM" -display none -monitor none -serial "file:console.log" \
            -qmp "unix:qmp.sock,server,nowait" -device i6300esb "$kws_a1" "$kws_a2" \
            -kernel "$kws_kernel" -initrd "$kws_initrd" \
            -append "$kws_append" \
            >qemu.out 2>&1
    ) &
    KWG_PID=$!
    printf '%s\n' "$KWG_PID" >"$2/qemu.pid"
}

# kvm_wdg_stop <dir> - kill and reap the guest recorded in <dir>/qemu.pid.
kvm_wdg_stop() {
    kwx_pid=$(cat "$1/qemu.pid" 2>/dev/null || true)
    [ -n "$kwx_pid" ] || return 0
    kill "$kwx_pid" 2>/dev/null || true
    wait "$kwx_pid" 2>/dev/null || true
    rm -f "$1/qemu.pid"
    return 0
}

# kvm_wdg_stop_all <root> - stop every guest below <root> (cleanup trap).
kvm_wdg_stop_all() {
    for kwa_p in "$1"/*/qemu.pid "$1"/*/*/qemu.pid; do
        [ -f "$kwa_p" ] || continue
        kwa_pid=$(cat "$kwa_p" 2>/dev/null || true)
        [ -n "$kwa_pid" ] && kill "$kwa_pid" 2>/dev/null
        rm -f "$kwa_p"
    done
    return 0
}

# kvm_wdg_tail <file> <lines> <label> - print the last lines of <file> to
# stdout, each prefixed with [<label>] (the label may hold any character).
kvm_wdg_tail() {
    tail -n "$2" "$1" 2>/dev/null | awk -v p="$3" '{ print "[" p "] " $0 }'
}

# kvm_wdg_qemu_exit <pid> <dir> - reap an exited QEMU started by this shell
# and set KWE_RC to its exit status. Call it directly, not in $(...): a
# command substitution is a subshell that cannot wait for the parent's child.
# A QEMU killed by a signal (rc > 128) gets its stack printed through
# coredump_log_backtrace (functestlib), kept under <dir>.
kvm_wdg_qemu_exit() {
    wait "$1" 2>/dev/null
    KWE_RC=$?
    rm -f "$2/qemu.pid"
    if [ "$KWE_RC" -gt 128 ]; then
        log_info "QEMU pid $1 was killed by signal $((KWE_RC - 128)), printing its crash stack"
        coredump_log_backtrace "$1" qemu "$2" || log_warn "no crash stack for QEMU pid $1 (see the lines above)"
    fi
}

# kvm_wdg_guest_run <action> <dir> [label]
# Boot one guest, let it stop feeding the watchdog and judge the action.
# Writes <dir>/reason. Returns 0 PASS, 1 FAIL, 2 SKIP (guest has no driver).
# Inputs (globals): BOOT_TIMEOUT WDT_TIMEOUT MARGIN TOOLS plus kvm_wdg_start's.
kvm_wdg_guest_run() {
    kgr_act="$1"
    kgr_dir="$2"
    kgr_tag="${3:-$1}"
    kgr_con="$kgr_dir/console.log"
    kgr_qmp="$kgr_dir/qmp.log"
    kgr_reason() { printf '%s\n' "$1" >"$kgr_dir/reason"; log_info "[$kgr_tag] $1"; }
    log_info "[$kgr_tag] starting guest with watchdog action $kgr_act"
    if ! kvm_wdg_start "$kgr_act" "$kgr_dir"; then
        kgr_reason "cannot create $kgr_dir"
        return 1
    fi
    kgr_pid=$KWG_PID
    kvm_wdg_wait_marker WDT_GUEST_BOOT "$kgr_con" "$BOOT_TIMEOUT" 1 "$kgr_pid"
    kgr_w=$?
    if [ "$kgr_w" -eq 3 ]; then
        kvm_wdg_boot_evidence "$kgr_con" "$kgr_tag boot"
        kvm_wdg_tail "$kgr_con" 20 "$kgr_tag console"
        kvm_wdg_stop "$kgr_dir"
        kgr_reason "guest kernel panicked before reaching userspace: $(kvm_wdg_panic_line "$kgr_con")"
        return 1
    fi
    if [ "$kgr_w" -eq 2 ]; then
        kvm_wdg_qemu_exit "$kgr_pid" "$kgr_dir"
        kvm_wdg_tail "$kgr_con" 20 "$kgr_tag console"
        kvm_wdg_tail "$kgr_dir/qemu.out" 20 "$kgr_tag qemu"
        kgr_reason "QEMU exited before the guest booted (rc=$KWE_RC): $(tail -n 1 "$kgr_dir/qemu.out" 2>/dev/null)"
        return 1
    fi
    if [ "$kgr_w" -ne 0 ]; then
        kvm_wdg_boot_evidence "$kgr_con" "$kgr_tag boot"
        kvm_wdg_tail "$kgr_con" 20 "$kgr_tag console"
        kvm_wdg_tail "$kgr_dir/qemu.out" 10 "$kgr_tag qemu"
        kvm_wdg_stop "$kgr_dir"
        kgr_reason "guest did not reach userspace within ${BOOT_TIMEOUT}s"
        return 1
    fi
    kvm_wdg_dev_check "$kgr_con" "$kgr_pid" "$kgr_tag"
    kgr_d=$?
    if [ "$kgr_d" -ne 0 ]; then
        kvm_wdg_stop "$kgr_dir"
        kgr_reason "$KWD_MSG"
        return "$kgr_d"
    fi
    if ! kvm_wdg_wait_marker WDT_ARMED "$kgr_con" 20 1 "$kgr_pid"; then
        kvm_wdg_tail "$kgr_con" 20 "$kgr_tag console"
        kvm_wdg_tail "$kgr_dir/qemu.out" 10 "$kgr_tag qemu"
        kvm_wdg_stop "$kgr_dir"
        kgr_reason "guest did not print WDT_ARMED within 20s after /dev/watchdog appeared (last guest console line: $(grep -v '^[[:space:]]*$' "$kgr_con" 2>/dev/null | tail -n 1))"
        return 1
    fi
    kgr_armed=$(get_monotonic_seconds)
    log_info "[$kgr_tag] qmp client: python3 $TOOLS/kvm_qmp_watchdog_client.py $kgr_dir/qmp.sock $((WDT_TIMEOUT + MARGIN)) >$kgr_qmp 2>&1"
    python3 "$TOOLS/kvm_qmp_watchdog_client.py" "$kgr_dir/qmp.sock" "$((WDT_TIMEOUT + MARGIN))" >"$kgr_qmp" 2>&1
    kgr_rc=$?
    kgr_end=$(get_monotonic_seconds)
    log_info "[$kgr_tag] qmp client rc=$kgr_rc elapsed=$((kgr_end - kgr_armed))s (timeout ${WDT_TIMEOUT}s + margin ${MARGIN}s)"
    awk -v p="$kgr_tag qmp" '{ print "[" p "] " $0 }' "$kgr_qmp"
    kgr_boots=$(kvm_wdg_count WDT_GUEST_BOOT "$kgr_con")
    if [ "$kgr_act" = reset ] && [ "$kgr_boots" -lt 2 ]; then
        kvm_wdg_wait_marker WDT_GUEST_BOOT "$kgr_con" "$BOOT_TIMEOUT" 2 "$kgr_pid"
        kgr_w=$?
        kgr_boots=$(kvm_wdg_count WDT_GUEST_BOOT "$kgr_con")
        if [ "$kgr_w" -eq 2 ]; then
            kvm_wdg_qemu_exit "$kgr_pid" "$kgr_dir"
            kvm_wdg_tail "$kgr_con" 15 "$kgr_tag console"
            kvm_wdg_tail "$kgr_dir/qemu.out" 20 "$kgr_tag qemu"
            kgr_reason "QEMU exited during the watchdog reset (rc=$KWE_RC, boots=$kgr_boots): $(tail -n 1 "$kgr_dir/qemu.out" 2>/dev/null)"
            return 1
        fi
        if [ "$kgr_w" -eq 3 ]; then
            kvm_wdg_tail "$kgr_con" 20 "$kgr_tag console"
            kvm_wdg_stop "$kgr_dir"
            kgr_reason "guest kernel panicked after the watchdog reset: $(kvm_wdg_panic_line "$kgr_con")"
            return 1
        fi
    fi
    kgr_exited=0
    kgr_exit_rc=""
    if [ "$kgr_act" = poweroff ]; then
        kgr_w=0
        while [ "$kgr_w" -lt 10 ]; do
            if ! kvm_wdg_pid_alive "$kgr_pid"; then
                # Reap it here, not in $(...), so its exit status is known.
                kvm_wdg_qemu_exit "$kgr_pid" "$kgr_dir"
                kgr_exited=1
                kgr_exit_rc=$KWE_RC
                break
            fi
            sleep 1
            kgr_w=$((kgr_w + 1))
        done
    fi
    log_info "[$kgr_tag] guest boots=$kgr_boots qemu_exited=$kgr_exited qemu_exit_status=${kgr_exit_rc:-n/a}"
    if kgr_msg=$(kvm_wdg_verdict "$kgr_act" "$kgr_qmp" "$kgr_con" "$kgr_exited" "$kgr_boots" "$kgr_exit_rc"); then
        kvm_wdg_stop "$kgr_dir"
        kgr_reason "$kgr_msg"
        return 0
    fi
    kvm_wdg_tail "$kgr_con" 15 "$kgr_tag console"
    kvm_wdg_tail "$kgr_dir/qemu.out" 10 "$kgr_tag qemu"
    kvm_wdg_stop "$kgr_dir"
    kgr_reason "$kgr_msg"
    return 1
}

# kvm_wdg_dev_check <console-log> <qemu-pid> <label>
# Wait for the guest init's /dev/watchdog report (WDT_DEV_PRESENT or
# WDT_DEV_ABSENT, after its own wait of up to KWD_GUEST_DEV_WAIT seconds).
# Returns 0 when the node is present, 1 FAIL or 2 SKIP with KWD_MSG set.
# A guest init setup failure (WDT_SETUP_FAIL, a BusyBox applet not found) is a
# FAIL: the guest's /sys and /dev cannot be judged. On absence the guest
# evidence and console tail are printed. SKIP only when the guest kernel has no
# i6300esb driver (no "i6300ESB timer" PCI driver, no init line), no module was
# staged and the host does not run the same kernel with the driver (a driver
# the image ships that does not give /dev/watchdog is a FAIL).
# shellcheck disable=SC2034 # KWD_MSG is read by the callers.
kvm_wdg_dev_check() {
    kdc_t=$((KWD_GUEST_DEV_WAIT + 15))
    kvm_wdg_wait_marker WDT_DEV_ "$1" "$kdc_t" 1 "$2"
    kdc_w=$?
    if [ "$kdc_w" -ne 0 ]; then
        kvm_wdg_boot_evidence "$1" "$3 boot"
        kvm_wdg_tail "$1" 30 "$3 console"
        case "$kdc_w" in
            2) KWD_MSG="QEMU exited before the guest reported /dev/watchdog" ;;
            3) KWD_MSG="guest kernel panicked before reporting /dev/watchdog: $(kvm_wdg_panic_line "$1")" ;;
            *) KWD_MSG="guest init did not report /dev/watchdog within ${kdc_t}s" ;;
        esac
        return 1
    fi
    kdc_setup=$(grep -m1 -E 'WDT_SETUP_FAIL|applet not found' "$1" 2>/dev/null | tr -d '\r')
    if [ -n "$kdc_setup" ]; then
        grep -E 'WDT_|applet not found' "$1" 2>/dev/null | tr -d '\r' | awk -v p="$3 guest" '{ print "[" p "] " $0 }'
        KWD_MSG="guest init setup failed, /dev/watchdog cannot be judged: $kdc_setup"
        return 1
    fi
    if [ "$(kvm_wdg_count WDT_DEV_PRESENT "$1")" -gt 0 ]; then
        log_info "[$3] guest /dev/watchdog present ($(grep -m1 WDT_WAIT "$1" | tr -d '\r'))"
        return 0
    fi
    grep -E 'WDT_(EVID|INSMOD|WAIT|GUEST_KERNEL)' "$1" 2>/dev/null | tr -d '\r' | awk -v p="$3 guest" '{ print "[" p "] " $0 }'
    kvm_wdg_tail "$1" 40 "$3 console"
    kdc_drv=$(grep -m1 'WDT_EVID driver=' "$1" 2>/dev/null | tr -d '\r' | sed 's/.*driver=\([a-z]*\).*/\1/')
    if grep -q 'i6300ESB timer .*initialized' "$1" 2>/dev/null; then
        kdc_drv=present
    fi
    kdc_esb=$(grep -m1 'WDT_EVID pci .*0x8086:0x25ab' "$1" 2>/dev/null | tr -d '\r' | sed 's/.*WDT_EVID //')
    kdc_mod=$(grep -m1 WDT_INSMOD "$1" 2>/dev/null | tr -d '\r')
    kdc_host=$(kvm_wdg_esb_host_driver)
    log_info "[$3] guest driver=${kdc_drv:-unreported} esb=${kdc_esb:-none} insmod=${kdc_mod:-no module staged} host i6300esb driver=$kdc_host"
    if [ "$kdc_drv" = present ]; then
        KWD_MSG="guest kernel registers the i6300esb driver but no /dev/watchdog appeared within ${KWD_GUEST_DEV_WAIT}s (${kdc_esb:-no 8086:25ab PCI device enumerated})"
        return 1
    fi
    if [ -n "$kdc_mod" ]; then
        KWD_MSG="staged i6300esb module gave no /dev/watchdog in the guest ($kdc_mod, guest driver=${kdc_drv:-unreported})"
        return 1
    fi
    if [ "$kdc_host" = present ] && kvm_wdg_kernel_matches "$GUEST_KERNEL"; then
        KWD_MSG="host kernel $(uname -r) has the i6300esb driver (\"i6300ESB timer\" PCI driver or /sys/module/i6300esb) but the same kernel in the guest gives no /dev/watchdog (guest driver=${kdc_drv:-unreported})"
        return 1
    fi
    KWD_MSG="guest kernel has no i6300esb driver: guest \"i6300ESB timer\" PCI driver ${kdc_drv:-not reported by this initrd}, $(cat "${WORK_ROOT:-.}/i6300esb-stage.txt" 2>/dev/null || printf 'no i6300esb module for %s to stage' "$(uname -r)"), host driver $kdc_host"
    return 2
}

# kvm_wdg_host_fault_gate <mark> <dir> - FAIL gate on host KVM faults in the window.
# Saves the host kernel log logged after <mark> as <dir>/host-dmesg.log and
# splits its fault blocks with kernel_log_filter_faults (functestlib): blocks
# with a kvm_*/vgic_* header or stack symbol are counted, every other fault
# block is collected but not counted. Prints the scan parameters, the header
# of each collected block with the rule that counted it or not, and a summary.
# Sets KWH_FIRST to the first counted block header. Returns 0 clean, 1
# attributed fault (blocks printed), 2 host kernel log unreadable or the split
# failed (not evaluated, warned).
# shellcheck disable=SC2034 # KWH_FIRST is read by the callers.
kvm_wdg_host_fault_gate() {
    KWH_FIRST=""
    kwh_log="$2/host-dmesg.log"
    kwh_kvm="$2/host-faults-kvm.log"
    kwh_other="$2/host-faults-other.log"
    kwh_heads="$2/host-faults-counted.log"
    kwh_oheads="$2/host-faults-not-counted.log"
    kwh_re='(^|[^[:alnum:]_])(kvm_[a-z_0-9]*|vgic_[a-z_0-9]*)\+'
    if [ -z "$1" ] || ! kernel_log_since "$1" "$kwh_log" 2>/dev/null; then
        log_warn "host fault scan: source=dmesg mark=${1:-none}: host kernel log unreadable, KVM fault scan not evaluated"
        return 2
    fi
    kwh_lines=$(awk 'END { print NR }' "$kwh_log")
    log_info "host fault scan: source=dmesg window=after mark '$1' lines_read=$kwh_lines block_headers=KERNEL_FAULT_HEADER_ERE ($KERNEL_FAULT_HEADER_ERE) count_rule=block header or stack symbol matches $kwh_re not_counted_rule=fault block with no KVM symbol file=$kwh_log"
    if ! printf '' 2>/dev/null >"$kwh_heads" || ! printf '' 2>/dev/null >"$kwh_oheads" ||
        ! printf '' 2>/dev/null >"$kwh_other"; then
        log_warn "host fault scan: cannot write the scan files in $2, KVM fault scan not evaluated"
        return 2
    fi
    if ! kernel_log_filter_faults "$kwh_log" "$kwh_re" "" "$kwh_other" "" "$kwh_heads" >"$kwh_kvm" 2>/dev/null; then
        log_warn "host fault scan: kernel_log_filter_faults could not read $kwh_log, KVM fault scan not evaluated"
        return 2
    fi
    # Headers of the blocks that were not counted, one per block.
    if [ -s "$kwh_other" ]; then
        kernel_log_filter_faults "$kwh_other" '.*' "" "" "" "$kwh_oheads" >/dev/null 2>&1 || true
    fi
    kwh_cnt=$(awk 'END { print NR }' "$kwh_heads")
    kwh_nc=$(awk 'END { print NR }' "$kwh_oheads")
    while IFS= read -r kwh_l; do
        [ -n "$kwh_l" ] || continue
        log_info "host fault scan: collected, counted (rule: KVM symbol $kwh_re in its block): $kwh_l"
    done <"$kwh_heads"
    while IFS= read -r kwh_l; do
        [ -n "$kwh_l" ] || continue
        log_info "host fault scan: collected, not counted (rule: no KVM symbol in its block): $kwh_l"
    done <"$kwh_oheads"
    log_info "host fault scan summary: lines_read=$kwh_lines collected=$((kwh_cnt + kwh_nc)) not_counted=$kwh_nc counted=$kwh_cnt"
    if [ -s "$kwh_kvm" ]; then
        KWH_FIRST=$(head -n 1 "$kwh_heads")
        [ -n "$KWH_FIRST" ] || KWH_FIRST=$(head -n 1 "$kwh_kvm")
        head -n 40 "$kwh_kvm" | awk '{ print "[host-fault] " $0 }'
        return 1
    fi
    return 0
}

# kvm_wdg_count <marker> <file> - print the number of lines holding marker.
kvm_wdg_count() {
    kwc_n=$(grep -c "$1" "$2" 2>/dev/null || true)
    printf '%s\n' "${kwc_n:-0}"
}

# kvm_wdg_wait_marker <marker> <file> <seconds> [min-count] [qemu-pid]
# Returns 0 when <file> holds at least min-count marker lines, 1 on timeout,
# 2 as soon as the given QEMU process has exited without the marker, and 3 as
# soon as the guest console of that QEMU shows a kernel panic while the marker
# count is still below min-count (a panicked guest never prints the marker, so
# the rest of the wait would only use up the budget).
kvm_wdg_wait_marker() {
    kww_i=0
    kww_min="${4:-1}"
    kww_pid="${5:-}"
    while [ "$kww_i" -lt "$3" ]; do
        kww_n=$(kvm_wdg_count "$1" "$2")
        if [ "$kww_n" -ge "$kww_min" ]; then
            return 0
        fi
        if [ -n "$kww_pid" ] && ! kvm_wdg_pid_alive "$kww_pid"; then
            [ "$(kvm_wdg_count "$1" "$2")" -ge "$kww_min" ] && return 0
            return 2
        fi
        if [ -n "$kww_pid" ] && [ "$(kvm_wdg_count 'Kernel panic - not syncing' "$2")" -gt 0 ]; then
            sleep 1
            [ "$(kvm_wdg_count "$1" "$2")" -ge "$kww_min" ] && return 0
            return 3
        fi
        sleep 1
        kww_i=$((kww_i + 1))
    done
    [ "$(kvm_wdg_count "$1" "$2")" -ge "$kww_min" ]
}

# kvm_wdg_boot_evidence <console-log> <label> - print the guest boot lines that
# show how far the guest got: initramfs unpacking, the init it ran or failed to
# run, why it exited (loader, applet or console errors) and the panic line.
# Prints nothing for a console without them.
kvm_wdg_boot_evidence() {
    grep -E 'Unpacking initramfs|Initramfs unpacking failed|Freeing initrd memory|Run /init|Run .* as init process|Failed to execute|No working init found|unable to open an initial console|error while loading shared libraries|applet not found|Kernel panic - not syncing' "$1" 2>/dev/null |
        head -n 16 | awk -v p="$2" '{ print "[" p "] " $0 }'
}

# kvm_wdg_panic_line <console-log> - print the first guest kernel panic line.
kvm_wdg_panic_line() {
    grep -m1 'Kernel panic - not syncing' "$1" 2>/dev/null | sed 's/^.*Kernel panic - not syncing: *//'
}

# kvm_wdg_verdict <action> <qmp-log> <console-log> <qemu-exited 0|1> <boots> [qemu-exit-status]
# Print the reason on stdout. Returns 0 PASS, 1 FAIL. For poweroff, QEMU must
# have exited with status 0.
kvm_wdg_verdict() {
    kwv_act="$1"
    kwv_qmp="$2"
    if ! grep -q "^WATCHDOG " "$kwv_qmp" 2>/dev/null; then
        printf 'no WATCHDOG event within the timeout for action %s\n' "$kwv_act"
        return 1
    fi
    kwv_got=$(awk '/^WATCHDOG /{print $3; exit}' "$kwv_qmp")
    if [ "$kwv_got" != "$kwv_act" ]; then
        printf 'WATCHDOG event reported action %s, expected %s\n' "$kwv_got" "$kwv_act"
        return 1
    fi
    case "$kwv_act" in
        pause)
            kwv_st=$(awk '/^STATUS /{print $2 " " $3; exit}' "$kwv_qmp")
            case "$kwv_st" in
                "watchdog running=false"|"paused running=false") ;;
                *)
                    printf 'query-status after pause was "%s", expected watchdog/paused with running=false\n' "$kwv_st"
                    return 1
                    ;;
            esac
            ;;
        poweroff)
            if [ "$4" -ne 1 ]; then
                printf 'QEMU did not exit after the poweroff action\n'
                return 1
            fi
            # The watchdog poweroff action ends QEMU with exit(0)
            # (watchdog_perform_action); any other status is a crash or error.
            if [ "${6:-0}" -gt 128 ]; then
                printf 'QEMU was killed by signal %s after the poweroff action (status %s)\n' "$((${6} - 128))" "$6"
                return 1
            fi
            if [ "${6:-0}" -ne 0 ]; then
                printf 'QEMU exited with status %s after the poweroff action, expected 0\n' "$6"
                return 1
            fi
            ;;
        shutdown)
            if ! grep -q "^EVENT [0-9.]* POWERDOWN" "$kwv_qmp"; then
                printf 'no POWERDOWN event after the shutdown action\n'
                return 1
            fi
            ;;
        reset)
            if [ "${5:-0}" -lt 2 ]; then
                printf 'guest booted %s time(s), expected a second boot after reset\n' "${5:-0}"
                return 1
            fi
            ;;
    esac
    printf 'action %s taken (%s)\n' "$kwv_act" "$(grep -m1 '^WATCHDOG ' "$kwv_qmp")"
    return 0
}

# kvm_wdg_count_procs - print the number of processes in /proc.
kvm_wdg_count_procs() {
    kwn_n=0
    for kwn_e in /proc/[0-9]*; do
        [ -d "$kwn_e" ] && kwn_n=$((kwn_n + 1))
    done
    printf '%s\n' "$kwn_n"
}
