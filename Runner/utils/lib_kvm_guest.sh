#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# QEMU guest helpers for host/guest sharing and network validation.
# Source after functestlib.sh and lib_kvm.sh (kvm_uki_extract_linux,
# kvm_image_is_arm64, kvm_initramfs_write).
#
# A guest is a direct-boot QEMU VM running the host kernel image with a small
# initramfs built from the host busybox. The guest /init reads its job from the
# kernel command line (tk_mode, tk_token, tk_ip, tk_peer, tk_hold) and prints
# TK_* marker lines on the serial console, which the host reads from a file.
# tk_mode=boot prints its ready line on the virtio console (hvc0) instead and
# leaves an interactive shell there for the host to drive.

# kvm_guest_is_uki FILE
# True when FILE is a unified kernel image (a PE file, not an arm64 Image).
kvm_guest_is_uki() {
    case "$1" in
        *.efi|*.EFI) return 0 ;;
    esac
    return 1
}

# kvm_guest_image_release_match FILE RELEASE
# True when the raw kernel FILE embeds "Linux version RELEASE ".
kvm_guest_image_release_match() {
    grep -aq "Linux version $2 " "$1" 2>/dev/null
}

# kvm_guest_find_kernel [EXPLICIT]
# Print the guest kernel image: EXPLICIT or the first readable host image.
kvm_guest_find_kernel() {
    if [ -n "${1:-}" ]; then
        [ -r "$1" ] || return 1
        printf '%s\n' "$1"
        return 0
    fi
    kgk_rel=$(uname -r 2>/dev/null)
    for kgk_f in /boot/Image "/boot/Image-$kgk_rel" /boot/Image.gz \
        "/boot/vmlinuz-$kgk_rel" /boot/vmlinuz \
        "/usr/lib/modules/$kgk_rel/Image" "/usr/lib/modules/$kgk_rel/vmlinuz" \
        "/lib/modules/$kgk_rel/Image" "/lib/modules/$kgk_rel/vmlinuz"; do
        if [ -r "$kgk_f" ] && [ ! -d "$kgk_f" ]; then
            printf '%s\n' "$kgk_f"
            return 0
        fi
    done
    # Layouts with a deployment directory: prefer a path naming the running
    # release, then fall back to any match with a console warning.
    if [ -n "$kgk_rel" ]; then
        for kgk_f in /boot/ostree/*/*"$kgk_rel"* /boot/*/*"$kgk_rel"*; do
            case "$kgk_f" in
                */config-*|*/System.map*|*/initr*|*.dtb) continue ;;
            esac
            if [ -r "$kgk_f" ] && [ ! -d "$kgk_f" ]; then
                printf '%s\n' "$kgk_f"
                return 0
            fi
        done
    fi
    for kgk_f in /boot/ostree/*/Image /boot/ostree/*/Image-* \
        /boot/ostree/*/vmlinuz* /boot/*/Image /boot/*/vmlinuz* \
        /boot/efi/Image /boot/efi/vmlinuz*; do
        if [ -r "$kgk_f" ] && [ ! -d "$kgk_f" ]; then
            printf 'WARN: guest kernel %s does not name the running release %s; it may differ from the running kernel\n' "$kgk_f" "$kgk_rel" >&2
            printf '%s\n' "$kgk_f"
            return 0
        fi
    done
    # UKI layouts (systemd-boot images): the kernel is the .linux section of
    # the unified image, extracted by the caller (kvm_uki_extract_linux).
    if [ -n "$kgk_rel" ]; then
        for kgk_f in /boot/EFI/Linux/*"$kgk_rel"*.efi /boot/efi/EFI/Linux/*"$kgk_rel"*.efi; do
            if [ -r "$kgk_f" ] && [ ! -d "$kgk_f" ]; then
                printf '%s\n' "$kgk_f"
                return 0
            fi
        done
    fi
    for kgk_f in /boot/EFI/Linux/*.efi /boot/efi/EFI/Linux/*.efi; do
        if [ -r "$kgk_f" ] && [ ! -d "$kgk_f" ]; then
            printf 'WARN: unified kernel image %s does not name the running release %s; it may differ from the running kernel\n' "$kgk_f" "$kgk_rel" >&2
            printf '%s\n' "$kgk_f"
            return 0
        fi
    done
    return 1
}

# kvm_guest_kernel_diag
# Print what is under /boot and the module directory so a missing guest kernel
# can be diagnosed from the console log alone.
kvm_guest_kernel_diag() {
    kgd_rel=$(uname -r 2>/dev/null)
    printf 'uname -r: %s\n' "$kgd_rel"
    find /boot -maxdepth 3 2>&1 | head -40
    find "/usr/lib/modules/$kgd_rel" "/lib/modules/$kgd_rel" -maxdepth 1 2>&1 | head -15
}

# kvm_guest_missing_builtin <CONFIG_SYM[:module]...>
# Print the CONFIG_ symbols the guest kernel (the running kernel) cannot
# provide. A symbol is provided when built in (=y), or, when written
# CONFIG_X:module, when it is =m and the module name is listed in
# KVM_GUEST_STAGED_MODS (modules copied into the guest initramfs).
# Returns 0 when all are provided, 1 when some are not, 2 without a config.
kvm_guest_missing_builtin() {
    kgm_cfg=""
    if [ -r /proc/config.gz ] && command -v zcat >/dev/null 2>&1; then
        kgm_cfg=$(zcat /proc/config.gz 2>/dev/null)
    fi
    if [ -z "$kgm_cfg" ]; then
        kgm_rel=$(uname -r 2>/dev/null)
        for kgm_f in "/boot/config-$kgm_rel" "/lib/modules/$kgm_rel/build/.config"; do
            if [ -r "$kgm_f" ]; then
                kgm_cfg=$(cat "$kgm_f" 2>/dev/null)
                break
            fi
        done
    fi
    [ -n "$kgm_cfg" ] || return 2
    kgm_miss=""
    for kgm_a in "$@"; do
        kgm_s="${kgm_a%%:*}"
        kgm_m=""
        case "$kgm_a" in
            *:*) kgm_m="${kgm_a#*:}" ;;
        esac
        if printf '%s\n' "$kgm_cfg" | grep -q "^${kgm_s}=y$"; then
            continue
        fi
        if [ -n "$kgm_m" ] && printf '%s\n' "$kgm_cfg" | grep -q "^${kgm_s}=m$"; then
            case " ${KVM_GUEST_STAGED_MODS:-} " in
                *" $kgm_m "*) continue ;;
            esac
            kgm_miss="$kgm_miss $kgm_s(=m,module-$kgm_m-not-staged)"
            continue
        fi
        kgm_miss="$kgm_miss $kgm_s"
    done
    if [ -n "$kgm_miss" ]; then
        printf '%s\n' "${kgm_miss# }"
        return 1
    fi
    return 0
}

# kvm_guest_stage_modules <stage-dir> <module...>
# Copy the listed modules of the running kernel and their dependencies into
# <stage-dir>/modules, decompressed, and write <stage-dir>/modules.list in
# load order. Prints the staged module names (space separated). Built-in or
# unresolvable modules and undecompressable files are left out.
kvm_guest_stage_modules() {
    kgs_dir="$1"
    shift
    mkdir -p "$kgs_dir/modules" || return 1
    : >"$kgs_dir/modules.list"
    command -v modprobe >/dev/null 2>&1 || return 0
    kgs_names=""
    for kgs_mod in "$@"; do
        kgs_deps=$(modprobe --show-depends "$kgs_mod" 2>/dev/null | grep '^insmod ' | cut -d' ' -f2)
        [ -n "$kgs_deps" ] || continue
        kgs_ok=1
        kgs_batch=""
        for kgs_f in $kgs_deps; do
            kgs_b="${kgs_f##*/}"
            kgs_n=$(printf '%s' "${kgs_b%%.ko*}" | tr '-' '_')
            if grep -qx "$kgs_n.ko" "$kgs_dir/modules.list"; then
                continue
            fi
            case "$kgs_f" in
                *.ko) cp "$kgs_f" "$kgs_dir/modules/$kgs_n.ko" 2>/dev/null || kgs_ok=0 ;;
                *.ko.xz) xz -dc "$kgs_f" >"$kgs_dir/modules/$kgs_n.ko" 2>/dev/null || kgs_ok=0 ;;
                *.ko.zst) zstd -dc "$kgs_f" >"$kgs_dir/modules/$kgs_n.ko" 2>/dev/null || kgs_ok=0 ;;
                *.ko.gz) gzip -dc "$kgs_f" >"$kgs_dir/modules/$kgs_n.ko" 2>/dev/null || kgs_ok=0 ;;
                *) kgs_ok=0 ;;
            esac
            [ "$kgs_ok" -eq 1 ] || break
            kgs_batch="$kgs_batch $kgs_n"
        done
        if [ "$kgs_ok" -eq 1 ]; then
            for kgs_n in $kgs_batch; do
                printf '%s.ko\n' "$kgs_n" >>"$kgs_dir/modules.list"
                kgs_names="$kgs_names $kgs_n"
            done
        fi
    done
    printf '%s\n' "${kgs_names# }"
}

# kvm_guest_write_init <file>
# Write the guest /init script.
kvm_guest_write_init() {
    cat >"$1" <<'INIT'
#!/bin/busybox sh
/bin/busybox mkdir -p /proc /sys /dev /mnt
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
MODE=""; TOKEN=""; IP=""; PEER=""; HOLD=20
for a in $(cat /proc/cmdline); do
    case "$a" in
        tk_mode=*) MODE="${a#tk_mode=}" ;;
        tk_token=*) TOKEN="${a#tk_token=}" ;;
        tk_ip=*) IP="${a#tk_ip=}" ;;
        tk_peer=*) PEER="${a#tk_peer=}" ;;
        tk_hold=*) HOLD="${a#tk_hold=}" ;;
    esac
done
echo "TK_BOOT mode=$MODE kernel=$(uname -r)"
if [ -r /modules.list ]; then
    while read -r m; do
        [ -n "$m" ] || continue
        if insmod "/modules/$m" 2>/dev/null; then
            echo "TK_MODULE=$m ok"
        else
            echo "TK_MODULE=$m insmod-failed"
        fi
    done </modules.list
fi
case "$MODE" in
    9p|virtiofs)
        if [ "$MODE" = 9p ]; then
            mount -t 9p -o trans=virtio,version=9p2000.L tkshare /mnt
        else
            mount -t virtiofs tkshare /mnt
        fi
        rc=$?
        if [ "$rc" -ne 0 ]; then
            echo "TK_MOUNT=fail rc=$rc"
        else
            echo "TK_MOUNT=ok"
            sum=$(sha256sum /mnt/payload.bin | cut -d' ' -f1)
            echo "TK_GUEST_SUM=$sum"
            echo "TK_EXPECT_SUM=$(cut -d' ' -f1 /mnt/payload.sha256)"
            echo "guest-token-$TOKEN" >/mnt/guest_out.txt && echo "TK_WRITE=ok" || echo "TK_WRITE=fail"
            cp /mnt/payload.bin /mnt/guest_copy.bin && echo "TK_COPY=ok" || echo "TK_COPY=fail"
            sync
        fi
        echo "TK_DONE"
        ;;
    net)
        ifc=""
        for n in /sys/class/net/*; do
            n="${n##*/}"
            [ "$n" = lo ] || { ifc="$n"; break; }
        done
        echo "TK_NET_IF=$ifc"
        ip link set lo up
        if [ -z "$ifc" ]; then
            echo "TK_NET_FAIL=no interface other than lo in /sys/class/net"
        elif ! ip link set "$ifc" up; then
            echo "TK_NET_FAIL=ip link set $ifc up failed"
        elif ! ip addr add "$IP/24" dev "$ifc"; then
            echo "TK_NET_FAIL=ip addr add $IP/24 dev $ifc failed"
        else
            echo "TK_NET_UP"
            if ping -c 3 -W 2 "$PEER"; then
                echo "TK_PING_HOST=ok"
            else
                echo "TK_PING_HOST=fail"
            fi
        fi
        echo "TK_DONE"
        sleep "$HOLD"
        ;;
    boot)
        # Boot to userspace: report the vCPUs, kernel and uptime on the virtio
        # console (hvc0), then hand it to an interactive shell the host drives.
        t=0
        while [ ! -c /dev/hvc0 ] && [ "$t" -lt 10 ]; do
            sleep 1
            t=$((t + 1))
        done
        if [ -c /dev/hvc0 ]; then
            echo "TK_HVC=ok"
            n=0
            while read -r k _; do
                [ "$k" = processor ] && n=$((n + 1))
            done </proc/cpuinfo
            online=""
            read -r online </sys/devices/system/cpu/online
            exec </dev/hvc0 >/dev/hvc0 2>&1
            up=""
            read -r up _ </proc/uptime
            echo "TK_READY vcpus=$n online=$online kernel=$(uname -r) uptime=$up"
            exec sh
        fi
        echo "TK_HVC=missing after ${t}s"
        ;;
esac
echo o >/proc/sysrq-trigger
poweroff -f
INIT
    chmod 755 "$1"
}

# kvm_guest_build_initrd <busybox> <workdir> <out.cpio> [<module-stage-dir>]
# Build the initramfs as an uncompressed newc archive (kvm_initramfs_write of
# lib_kvm.sh, so neither "cpio -o" nor gzip is needed). Every applet the init
# uses is a symlink to busybox, because image busybox builds lack
# "--install" (FEATURE_INSTALLER), or the host binary when busybox lacks it;
# insmod is staged only with modules to load. The program interpreter and
# shared libraries of busybox and of each host binary are staged with them
# (elf_runtime_libs), so a dynamically linked busybox runs in the guest.
# Returns 0, 1 on failure, 2 when neither busybox nor the host has an applet.
kvm_guest_build_initrd() {
    kbi_bb="$1"
    kbi_stage="$2/initrd-root"
    kbi_out="$3"
    kbi_extra=""
    kbi_links=""
    kbi_list="$("$kbi_bb" --list 2>/dev/null)"
    if printf '%s\n' "$kbi_list" | grep -qx insmod; then
        kbi_links="insmod"
    elif [ -n "${4:-}" ] && [ -s "$4/modules.list" ]; then
        # Staged modules need insmod: use the host one (kmod dispatches on
        # its name); without it the init reports each module insmod-failed.
        kbi_h="$(command -v insmod 2>/dev/null || true)"
        case "$kbi_h" in
            /*) [ -x "$kbi_h" ] && kbi_extra="insmod=$kbi_h" ;;
        esac
    fi
    for kbi_a in sh mount sha256sum cut ip ping sleep cat cp sync poweroff uname mkdir; do
        if printf '%s\n' "$kbi_list" | grep -qx "$kbi_a"; then
            kbi_links="$kbi_links $kbi_a"
        else
            # The distro busybox may split suid applets (mount, ping) into
            # busybox.suid or leave them to util-linux: use the host binary.
            kbi_h="$(command -v "$kbi_a" 2>/dev/null || true)"
            case "$kbi_h" in
                /*) [ -x "$kbi_h" ] || kbi_h="" ;;
                *) kbi_h="" ;;
            esac
            if [ -z "$kbi_h" ]; then
                printf '%s\n' "$kbi_a"
                return 2
            fi
            kbi_extra="$kbi_extra $kbi_a=$kbi_h"
        fi
    done
    rm -rf "$kbi_stage"
    mkdir -p "$kbi_stage/bin" "$kbi_stage/proc" "$kbi_stage/sys" "$kbi_stage/dev" "$kbi_stage/mnt" || return 1
    cp "$kbi_bb" "$kbi_stage/bin/busybox" || return 1
    for kbi_a in $kbi_links; do
        ln -sf busybox "$kbi_stage/bin/$kbi_a" || return 1
    done
    kbi_bins="$kbi_bb"
    for kbi_e in $kbi_extra; do
        cp -L "${kbi_e#*=}" "$kbi_stage/bin/${kbi_e%%=*}" || return 1
        printf '[INFO] guest applet %s taken from host %s\n' "${kbi_e%%=*}" "${kbi_e#*=}" >&2
        kbi_bins="$kbi_bins ${kbi_e#*=}"
    done
    # A dynamically linked busybox or host applet needs its interpreter and
    # libraries in the guest, or the kernel cannot execute /init ("No working
    # init found"). Images without ldd list them with the interpreter itself.
    kbi_staged=""
    for kbi_b in $kbi_bins; do
        if ! kbi_libs=$(elf_runtime_libs "$kbi_b"); then
            printf '[FAIL] cannot resolve the program interpreter and shared libraries of %s for the guest initramfs\n' "$kbi_b" >&2
            return 1
        fi
        for kbi_l in $kbi_libs; do
            case " $kbi_staged " in
                *" $kbi_l "*) continue ;;
            esac
            mkdir -p "$kbi_stage$(dirname "$kbi_l")" || return 1
            cp -L "$kbi_l" "$kbi_stage$kbi_l" || return 1
            kbi_staged="$kbi_staged $kbi_l"
        done
    done
    kbi_staged="${kbi_staged# }"
    printf '[INFO] guest runtime libraries staged: %s\n' "${kbi_staged:-none (static binaries)}" >&2
    if [ -n "${4:-}" ] && [ -s "$4/modules.list" ]; then
        cp -r "$4/modules" "$kbi_stage/modules" || return 1
        cp "$4/modules.list" "$kbi_stage/modules.list" || return 1
    fi
    kvm_guest_write_init "$kbi_stage/init" || return 1
    kvm_initramfs_write "$kbi_stage" "$kbi_out" >&2 || return 1
}

# kvm_guest_find_virtiofsd
kvm_guest_find_virtiofsd() {
    for kfv_b in virtiofsd /usr/libexec/virtiofsd /usr/lib/qemu/virtiofsd /usr/lib/virtiofsd; do
        if command -v "$kfv_b" >/dev/null 2>&1; then
            command -v "$kfv_b"
            return 0
        fi
    done
    return 1
}

# kvm_guest_wait_marker <log> <regex> <timeout-s> <pid>
# Wait until the console log matches or the QEMU pid exits. Returns 0 when
# matched, 1 on timeout or exit without match.
kvm_guest_wait_marker() {
    kwm_t=0
    while [ "$kwm_t" -lt "$3" ]; do
        if grep -q "$2" "$1" 2>/dev/null; then
            return 0
        fi
        if ! kill -0 "$4" 2>/dev/null; then
            grep -q "$2" "$1" 2>/dev/null
            return $?
        fi
        sleep 1
        kwm_t=$((kwm_t + 1))
    done
    return 1
}

# kvm_guest_stop <pid>
# Stop a background process: TERM, bounded wait, then KILL. "Gone" is clean.
kvm_guest_stop() {
    [ -n "${1:-}" ] || return 0
    kill -0 "$1" 2>/dev/null || return 0
    kill "$1" 2>/dev/null
    kgs_t=0
    while [ "$kgs_t" -lt 10 ] && kill -0 "$1" 2>/dev/null; do
        sleep 1
        kgs_t=$((kgs_t + 1))
    done
    kill -0 "$1" 2>/dev/null && kill -9 "$1" 2>/dev/null
    wait "$1" 2>/dev/null
    return 0
}

# kvm_guest_select_accel <allow-tcg 0|1> <host-dir>
# Choose the QEMU accelerator from /dev/kvm (kvm_check_device_node). Sets
# KVM_GUEST_ACCEL (kvm or tcg), KVM_GUEST_QEMU_MACH (the -machine and -cpu
# options) and KVM_GUEST_ACCEL_WHY (the reason and the kernel line behind a
# missing /dev/kvm). For an absent node it takes the kvm_check_host_ready
# verdict, with its kernel log evidence under <host-dir>: no EL2 (HYP mode not
# available), KVM disabled on the command line or a kernel without KVM is
# inapplicable, as is a boot whose kernel log no longer reaches the KVM init
# lines (the ring buffer wrapped and no journal boot log is readable) or is
# unreadable, because KVM availability cannot be established; a KVM-enabled
# kernel whose KVM failed to initialize, or that has no recorded opt-out in a
# complete boot log, is a fault. Returns 0 when guests can run, 1 when
# /dev/kvm exists but is not a usable character device, 2 when KVM is
# inapplicable or not established on this boot and TCG is not allowed (a TCG
# guest does not exercise KVM), 3 when KVM should be there and is not (a
# fault, never run as TCG).
# shellcheck disable=SC2034 # the KVM_GUEST_* results are read by callers.
kvm_guest_select_accel() {
    KVM_GUEST_ACCEL=""
    KVM_GUEST_QEMU_MACH=""
    KVM_GUEST_ACCEL_WHY=""
    kvm_check_device_node >/dev/null 2>&1
    kgsa_rc=$?
    if [ "$kgsa_rc" -eq 0 ]; then
        KVM_GUEST_ACCEL=kvm
        KVM_GUEST_QEMU_MACH="-machine virt,accel=kvm,gic-version=host -cpu host"
        return 0
    fi
    [ "$kgsa_rc" -eq 1 ] && return 1
    kgsa_dir="${2:-./kvm-host}"
    mkdir -p "$kgsa_dir" 2>/dev/null || :
    # kvm_check_host_ready rewrites kvm_errors.log and kvm_boot.log only on
    # the paths that reach their checks; drop copies left by an earlier run in
    # <host-dir> so the kernel line quoted below is from this boot.
    rm -f "$kgsa_dir/kvm_boot.log" "$kgsa_dir/kvm_errors.log"
    kgsa_host=0
    kvm_check_host_ready "$kgsa_dir" || kgsa_host=$?
    kgsa_line="$(grep -m 1 -E 'kvm([[:space:]]+\[[0-9]+\])?:' "$kgsa_dir/kvm_errors.log" 2>/dev/null || true)"
    # kvm_boot.log is the boot kernel log kvm_check_host_ready captured
    # (the journal when the ring buffer wrapped).
    [ -n "$kgsa_line" ] || kgsa_line="$(grep -m 1 -E 'kvm([[:space:]]+\[[0-9]+\])?:.*(not available|disabled|error|fail)' "$kgsa_dir/kvm_boot.log" 2>/dev/null || true)"
    # Else the exception level the CPUs were handed (EL1: no EL2 for KVM; EL2:
    # KVM should have initialized).
    [ -n "$kgsa_line" ] || kgsa_line="$(grep -m 1 -E 'started at EL[0-9]' "$kgsa_dir/kvm_boot.log" 2>/dev/null || true)"
    KVM_GUEST_ACCEL_WHY="${KVM_HOST_REASON:-no KVM host verdict}${kgsa_line:+; kernel: $kgsa_line}"
    if [ "$kgsa_host" -eq 1 ]; then
        return 3
    fi
    if [ "${1:-0}" = 1 ]; then
        KVM_GUEST_ACCEL=tcg
        KVM_GUEST_QEMU_MACH="-machine virt,accel=tcg -cpu max"
        return 0
    fi
    return 2
}

# kvm_guest_stage_kernel <image> <dest> <explicit 0|1>
# Stage the guest kernel at <dest>: the .linux section of a unified kernel
# image, which must be a raw arm64 Image, else a copy of <image>. An explicit
# (user given) file without a .linux section is used as it is. Prints what
# was staged. Returns 0 when staged, 1 when the copy failed, 2 when <image> is
# not usable (the reason is printed).
kvm_guest_stage_kernel() {
    rm -f "$2"
    if kvm_guest_is_uki "$1"; then
        kgsk_sz="$(kvm_uki_extract_linux "$1" "$2" 2>&1)" || kgsk_sz=""
        if [ -n "$kgsk_sz" ] && [ -s "$2" ]; then
            if ! kvm_image_is_arm64 "$2"; then
                printf 'the .linux section of %s is not a raw arm64 Image (no ARM,0x64 magic at offset 56, possibly compressed); pass --kernel with a raw Image\n' "$1"
                return 2
            fi
            printf 'extracted the .linux section (%s bytes, arm64 Image magic) of %s\n' "$kgsk_sz" "$1"
            return 0
        fi
        if [ "${3:-0}" != 1 ]; then
            printf 'cannot extract a .linux kernel section from the discovered image %s (%s); pass --kernel with a raw Image\n' "$1" "$kgsk_sz"
            return 2
        fi
        rm -f "$2"
        printf 'no .linux section in %s (%s), using the file as the guest kernel\n' "$1" "$kgsk_sz"
    fi
    cp "$1" "$2" || return 1
    printf 'copied %s (%s bytes)\n' "$1" "$(wc -c <"$2" | tr -d ' ')"
}

# kvm_guest_poll_interval
# Print the console poll interval in seconds: 0.1 when sleep accepts a
# fraction (GNU coreutils, BusyBox with FEATURE_FLOAT_SLEEP), else 1.
kvm_guest_poll_interval() {
    if sleep 0.1 2>/dev/null; then
        echo 0.1
    else
        echo 1
    fi
}

# kvm_guest_console_wait <log> <ERE> <timeout-ms> <pid> [poll-s]
# Poll <log>, carriage returns stripped, every [poll-s] seconds (default 1)
# until a line matches <ERE>. Sets KVM_GUEST_SEEN_MS to the monotonic time
# (milliseconds since boot) of the poll that saw it. Returns 0 when matched,
# 1 when <pid> exited without a match, 2 on timeout.
# shellcheck disable=SC2034 # KVM_GUEST_SEEN_MS is read by callers.
kvm_guest_console_wait() {
    monotonic_ms_now
    kgcw_end=$((MONOTONIC_MS + $3))
    while :; do
        monotonic_ms_now
        if tr -d '\r' <"$1" 2>/dev/null | grep -Eq "$2"; then
            KVM_GUEST_SEEN_MS=$MONOTONIC_MS
            return 0
        fi
        if ! kill -0 "$4" 2>/dev/null; then
            if tr -d '\r' <"$1" 2>/dev/null | grep -Eq "$2"; then
                KVM_GUEST_SEEN_MS=$MONOTONIC_MS
                return 0
            fi
            return 1
        fi
        [ "$MONOTONIC_MS" -lt "$kgcw_end" ] || return 2
        sleep "${5:-1}"
    done
}

# kvm_guest_console_send <fifo> <text> [timeout-ms] [poll-s]
# Write <text> and a newline to the input FIFO of a QEMU pipe chardev. QEMU
# holds that FIFO open read-write while it runs, so the open returns at once;
# the write runs in the background and is abandoned after [timeout-ms]
# (default 5000) when no reader is left, so a QEMU that died cannot hang the
# caller. Returns 0 when written, 1 otherwise.
kvm_guest_console_send() {
    ( printf '%s\n' "$2" >"$1" ) 2>/dev/null &
    kgcs_pid=$!
    monotonic_ms_now
    kgcs_end=$((MONOTONIC_MS + ${3:-5000}))
    while kill -0 "$kgcs_pid" 2>/dev/null; do
        monotonic_ms_now
        if [ "$MONOTONIC_MS" -ge "$kgcs_end" ]; then
            kill "$kgcs_pid" 2>/dev/null
            wait "$kgcs_pid" 2>/dev/null
            return 1
        fi
        sleep "${4:-1}"
    done
    wait "$kgcs_pid"
}

# kvm_guest_log_tail <log> <label> [lines]
# Print the bounded tail of a guest console log.
kvm_guest_log_tail() {
    if [ ! -s "$1" ]; then
        printf '[guest %s] console log is empty\n' "$2"
        return 0
    fi
    printf '[guest %s] last %s console lines of %s:\n' "$2" "${3:-40}" "$(wc -l <"$1" | tr -d ' ')"
    tail -n "${3:-40}" "$1" | tr -d '\r'
}
