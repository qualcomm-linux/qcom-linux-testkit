#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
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

TESTNAME="KVM_QEMU_Guest_Sharing_Network_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
# --res-file lets the concurrency and stability wrappers keep one result per run.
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
  --transports LIST   space separated subset of: 9p virtiofs libvirt network
                      (default: 9p virtiofs libvirt network)
  --kernel FILE       guest kernel image (default: host /boot image)
  --busybox FILE      busybox used for the guest initramfs (default: PATH)
  --mem MiB           guest memory (default: 512)
  --payload-kb N      size of the shared checksum file (default: 1024)
  --guest-timeout S   bound for each guest run (default: 120)
  --tap-if NAME       host tap interface for the network case (default: tap0)
  --host-ip ADDR      host tap address, /24 (default: 192.168.77.1)
  --guest-ip ADDR     guest address, /24 (default: 192.168.77.2)
  --ping-min-replies N  replies of 5 pings required each way (default: 1)
  --outdir DIR        evidence directory (default: ./results/$TESTNAME)
  --res-file FILE     result file (default: $TESTNAME.res next to run.sh)
  -h, --help
USAGE
}

TRANSPORTS="9p virtiofs libvirt network"
KERNEL_OPT=""
BUSYBOX_OPT=""
GUEST_MEM=512
PAYLOAD_KB=1024
GUEST_TIMEOUT=120
TAP_IF=tap0
HOST_IP=192.168.77.1
GUEST_IP=192.168.77.2
PING_MIN=1
OUTDIR_OPT=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --transports) TRANSPORTS="${2:-}"; shift 2 || break ;;
        --kernel) KERNEL_OPT="${2:-}"; shift 2 || break ;;
        --busybox) BUSYBOX_OPT="${2:-}"; shift 2 || break ;;
        --mem) GUEST_MEM="${2:-}"; shift 2 || break ;;
        --payload-kb) PAYLOAD_KB="${2:-}"; shift 2 || break ;;
        --guest-timeout) GUEST_TIMEOUT="${2:-}"; shift 2 || break ;;
        --tap-if) TAP_IF="${2:-}"; shift 2 || break ;;
        --host-ip) HOST_IP="${2:-}"; shift 2 || break ;;
        --guest-ip) GUEST_IP="${2:-}"; shift 2 || break ;;
        --ping-min-replies) PING_MIN="${2:-}"; shift 2 || break ;;
        --outdir) OUTDIR_OPT="${2:-}"; shift 2 || break ;;
        --res-file) shift 2 || break ;;
        -h|--help) usage; test_result_finish SKIP "$TESTNAME SKIP - usage requested" ;;
        *) usage; test_result_finish FAIL "$TESTNAME FAIL - unknown or incomplete option: $1" ;;
    esac
done
if [ "$#" -gt 0 ]; then
    usage
    test_result_finish FAIL "$TESTNAME FAIL - option is missing its value"
fi

for v in GUEST_MEM PAYLOAD_KB GUEST_TIMEOUT PING_MIN; do
    val=""
    eval "val=\${$v}"
    case "$val" in
        ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME FAIL - $v must be a positive integer, got '$val'" ;;
    esac
done
for t in $TRANSPORTS; do
    case "$t" in
        9p|virtiofs|libvirt|network) ;;
        *) test_result_finish FAIL "$TESTNAME FAIL - unknown transport '$t'" ;;
    esac
done
[ -n "$TRANSPORTS" ] || test_result_finish FAIL "$TESTNAME FAIL - empty transport list"

WORK=""
QEMU_PID=""
QEMU_EXIT=""
VFSD_PID=""
VIRSH_DOM=""
TAP_CREATED=0
SELF_PID=$$

cleanup() {
    kvm_guest_stop "$QEMU_PID"
    QEMU_PID=""
    kvm_guest_stop "$VFSD_PID"
    VFSD_PID=""
    if [ -n "$VIRSH_DOM" ]; then
        virsh -c qemu:///system destroy "$VIRSH_DOM" >/dev/null 2>&1
        VIRSH_DOM=""
    fi
    if [ "$TAP_CREATED" -eq 1 ]; then
        ip link del "$TAP_IF" >/dev/null 2>&1
        TAP_CREATED=0
    fi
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
log_info "Selection: transports='$TRANSPORTS' mem=${GUEST_MEM}M payload=${PAYLOAD_KB}KiB timeout=${GUEST_TIMEOUT}s tap=$TAP_IF host=$HOST_IP guest=$GUEST_IP ping_min=$PING_MIN"
log_info "Host: kernel=$(uname -r 2>/dev/null) arch=$(uname -m 2>/dev/null) uid=$(id -u 2>/dev/null) evidence=$RESULT_DIR"

skip_all() {
    for st in $TRANSPORTS; do
        test_result_record SKIP "$st: $1"
    done
    cleanup
    test_result_finish
}

for dep in sha256sum dd cut grep tail wc mktemp find cpio gzip; do
    command -v "$dep" >/dev/null 2>&1 || skip_all "host tool '$dep' is missing"
done

QEMU_BIN="$(kvm_find_qemu_binary 2>/dev/null || true)"
[ -n "$QEMU_BIN" ] || skip_all "qemu-system binary is not installed"
case "${QEMU_BIN##*/}" in
    qemu-system-aarch64) ;;
    *) skip_all "only qemu-system-aarch64 guests are supported, found $QEMU_BIN" ;;
esac
KERNEL_ERR="$(mktemp "${TMPDIR:-/tmp}/kvm-kernel-find.XXXXXX" 2>/dev/null || true)"
if [ -n "$KERNEL_ERR" ]; then
    GUEST_KERNEL="$(kvm_guest_find_kernel "$KERNEL_OPT" 2>"$KERNEL_ERR" || true)"
    if [ -s "$KERNEL_ERR" ]; then
        while IFS= read -r kline; do
            log_warn "guest kernel lookup: $kline"
        done <"$KERNEL_ERR"
    fi
    rm -f "$KERNEL_ERR"
else
    GUEST_KERNEL="$(kvm_guest_find_kernel "$KERNEL_OPT" 2>/dev/null || true)"
fi
if [ -z "$GUEST_KERNEL" ]; then
    kvm_guest_kernel_diag
    skip_all "no readable guest kernel image (/boot/Image, vmlinuz, ostree or module dir, or --kernel)"
fi
BUSYBOX_BIN="$BUSYBOX_OPT"
[ -n "$BUSYBOX_BIN" ] || BUSYBOX_BIN="$(command -v busybox 2>/dev/null || true)"
if [ -z "$BUSYBOX_BIN" ] || [ ! -x "$BUSYBOX_BIN" ]; then
    skip_all "busybox is not installed (needed for the guest initramfs)"
fi

if kvm_check_device_node >/dev/null 2>&1; then
    ACCEL="kvm"
    QEMU_MACH="-machine virt,accel=kvm,gic-version=host -cpu host"
else
    ACCEL="tcg"
    QEMU_MACH="-machine virt,accel=tcg -cpu max"
    log_warn "/dev/kvm is not usable, guests run with TCG emulation"
fi
log_info "Guest: qemu=$QEMU_BIN accel=$ACCEL kernel=$GUEST_KERNEL busybox=$BUSYBOX_BIN"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/kvm-guest-share.XXXXXX")" || skip_all "cannot create a work directory"
chmod 755 "$WORK"
KERNEL_FROM_UKI=0
if kvm_guest_is_uki "$GUEST_KERNEL"; then
    uki_sz="$(kvm_guest_uki_extract "$GUEST_KERNEL" "$WORK/kernel" 2>&1)" || uki_sz=""
    if [ -n "$uki_sz" ] && [ -s "$WORK/kernel" ]; then
        log_info "Guest kernel: extracted .linux section ($uki_sz bytes) from $GUEST_KERNEL"
        if kvm_guest_is_arm64_image "$WORK/kernel"; then
            log_info "Guest kernel: extracted section has the arm64 Image magic"
            KERNEL_FROM_UKI=1
        else
            skip_all "the .linux section of $GUEST_KERNEL is not a raw arm64 Image (no ARM,0x64 magic at offset 56, possibly compressed); pass --kernel with a raw Image"
        fi
    elif [ -n "$KERNEL_OPT" ]; then
        log_warn "No .linux section in $GUEST_KERNEL ($uki_sz), using the file as the guest kernel"
        rm -f "$WORK/kernel"
        if ! cp "$GUEST_KERNEL" "$WORK/kernel"; then
            cleanup
            test_result_finish FAIL "$TESTNAME FAIL - cannot stage guest kernel"
        fi
    else
        skip_all "cannot extract a .linux kernel section from the discovered image $GUEST_KERNEL ($uki_sz); pass --kernel with a raw Image"
    fi
elif ! cp "$GUEST_KERNEL" "$WORK/kernel"; then
    cleanup
    test_result_finish FAIL "$TESTNAME FAIL - cannot stage guest kernel"
fi
chmod 644 "$WORK/kernel"
# Distro kernels build 9p, fuse and virtio-fs as modules: stage them (the guest
# kernel is the running kernel only when --kernel is not given).
KVM_GUEST_STAGED_MODS=""
STAGE_MODS=1
if [ "$KERNEL_FROM_UKI" -eq 1 ] && ! kvm_guest_image_release_match "$WORK/kernel" "$(uname -r)"; then
    log_warn "WARN: UKI kernel does not report release $(uname -r); host modules are not staged (vermagic would mismatch)"
    STAGE_MODS=0
fi
if [ -z "$KERNEL_OPT" ] && [ "$STAGE_MODS" -eq 1 ] && "$BUSYBOX_BIN" --list 2>/dev/null | grep -qx insmod; then
    KVM_GUEST_STAGED_MODS="$(kvm_guest_stage_modules "$WORK/modstage" 9pnet 9pnet_virtio 9p fuse virtiofs virtio_net 2>/dev/null || true)"
fi
log_info "Guest modules staged in the initramfs: ${KVM_GUEST_STAGED_MODS:-none}"
miss_init="$(kvm_guest_build_initrd "$BUSYBOX_BIN" "$WORK" "$WORK/initrd.gz" "$WORK/modstage")"
irc=$?
if [ "$irc" -eq 2 ]; then
    skip_all "busybox lacks applet '$miss_init' needed by the guest init"
elif [ "$irc" -ne 0 ]; then
    cleanup
    test_result_finish FAIL "$TESTNAME FAIL - cannot build the guest initramfs"
fi
chmod 644 "$WORK/initrd.gz"
log_info "Guest initramfs: $(wc -c <"$WORK/initrd.gz" | tr -d ' ') bytes"

KLOG_MARK="$(kernel_log_mark 2>/dev/null || true)"

QEMU_HELP_DEVICES="$("$QEMU_BIN" -device help 2>&1 || true)"
guest_config_check() {
    # $1 label, rest: CONFIG symbols. Sets CFG_UNVERIFIED. Returns 1 when SKIP.
    gcc_label="$1"
    shift
    CFG_UNVERIFIED=0
    gcc_miss="$(kvm_guest_missing_builtin CONFIG_BLK_DEV_INITRD CONFIG_DEVTMPFS CONFIG_TMPFS CONFIG_PROC_FS CONFIG_SYSFS CONFIG_PCI CONFIG_PCI_HOST_GENERIC CONFIG_VIRTIO_PCI CONFIG_SERIAL_AMBA_PL011_CONSOLE "$@")"
    gcc_rc=$?
    if [ "$gcc_rc" -eq 2 ]; then
        CFG_UNVERIFIED=1
        log_warn "$gcc_label: kernel config is not readable, guest kernel features are not verified"
        return 0
    fi
    if [ "$gcc_rc" -ne 0 ]; then
        test_result_record SKIP "$gcc_label: guest kernel lacks: $gcc_miss (only modules staged in the initramfs count: ${KVM_GUEST_STAGED_MODS:-none})"
        return 1
    fi
    return 0
}

# run_guest <label> <log> <cmdline-extra> <qemu-extra...>
# Start the guest in the background; sets QEMU_PID.
start_guest() {
    sg_label="$1"
    sg_log="$2"
    sg_cmd="$3"
    shift 3
    : >"$sg_log"
    chmod 666 "$sg_log"
    log_info "$sg_label: $QEMU_BIN $QEMU_MACH -m ${GUEST_MEM}M -smp 2 -append 'console=ttyAMA0 rdinit=/init $sg_cmd' $*"
    # shellcheck disable=SC2086
    "$QEMU_BIN" $QEMU_MACH -m "${GUEST_MEM}M" -smp 2 -display none -monitor none \
        -serial "file:$sg_log" -no-reboot -kernel "$WORK/kernel" -initrd "$WORK/initrd.gz" \
        -append "console=ttyAMA0 rdinit=/init panic=-1 $sg_cmd" "$@" \
        </dev/null >"$WORK/qemu-$sg_label.out" 2>&1 &
    QEMU_PID=$!
}

finish_guest() {
    QEMU_EXIT="qemu was still running at the end of the guest window"
    if [ -n "$QEMU_PID" ] && ! kill -0 "$QEMU_PID" 2>/dev/null; then
        wait "$QEMU_PID" 2>/dev/null
        QEMU_EXIT="qemu had already exited with status $?"
    fi
    kvm_guest_stop "$QEMU_PID"
    QEMU_PID=""
    kvm_guest_stop "$VFSD_PID"
    VFSD_PID=""
    cp "$1" "$RESULT_DIR/guest-$2.log" 2>/dev/null
    if [ -s "$WORK/qemu-$2.out" ]; then
        cp "$WORK/qemu-$2.out" "$RESULT_DIR/qemu-$2.out" 2>/dev/null
        if ! grep -q '^TK_BOOT' "$1" 2>/dev/null; then
            log_info "$2: $QEMU_EXIT; qemu output (last 20 lines):"
            tail -n 20 "$WORK/qemu-$2.out"
        fi
    fi
    return 0
}

make_payload() {
    mp_dir="$1"
    rm -rf "$mp_dir"
    mkdir -p "$mp_dir" && chmod 777 "$mp_dir" || return 1
    dd if=/dev/urandom of="$mp_dir/payload.bin" bs=1024 count="$PAYLOAD_KB" 2>/dev/null || return 1
    (cd "$mp_dir" && sha256sum payload.bin >payload.sha256) || return 1
    HOST_SUM="$(cut -d' ' -f1 "$mp_dir/payload.sha256")"
    TOKEN="$$$(date +%s 2>/dev/null)"
    chmod 666 "$mp_dir/payload.bin" "$mp_dir/payload.sha256"
    log_info "host payload: ${PAYLOAD_KB}KiB sha256=$HOST_SUM token=$TOKEN"
}

# judge_share <label> <log> <sharedir> <config-verified 0|1>
judge_share() {
    js_label="$1"; js_log="$2"; js_dir="$3"
    js_fail=""
    if ! grep -q '^TK_BOOT' "$js_log" 2>/dev/null; then
        if [ "$CFG_UNVERIFIED" -eq 1 ]; then
            kvm_guest_log_tail "$js_log" "$js_label"
            test_result_record SKIP "$js_label: guest never reached its init and the guest kernel config could not be verified"
        else
            kvm_guest_log_tail "$js_log" "$js_label"
            test_result_record FAIL "$js_label: guest did not boot to its init (${QEMU_EXIT:-libvirt domain}; timeout ${GUEST_TIMEOUT}s) although the kernel config has the needed features"
        fi
        return 0
    fi
    grep '^TK_' "$js_log" | tr -d '\r' | while IFS= read -r l; do log_info "$js_label console: $l"; done
    if ! grep -q '^TK_MOUNT=ok' "$js_log"; then
        kvm_guest_log_tail "$js_log" "$js_label"
        test_result_record FAIL "$js_label: guest mount of the share failed ($(grep '^TK_MOUNT' "$js_log" | tr -d '\r' | head -n 1))"
        return 0
    fi
    js_gsum="$(grep '^TK_GUEST_SUM=' "$js_log" | tr -d '\r' | head -n 1 | cut -d= -f2)"
    if [ "$js_gsum" != "$HOST_SUM" ]; then
        js_fail="guest read checksum '$js_gsum' != host '$HOST_SUM'"
    fi
    if [ -z "$js_fail" ]; then
        js_out="$(tr -d '\r' <"$js_dir/guest_out.txt" 2>/dev/null)"
        if [ "$js_out" != "guest-token-$TOKEN" ]; then
            js_fail="guest-written file on host is '$js_out', expected 'guest-token-$TOKEN'"
        fi
    fi
    if [ -z "$js_fail" ]; then
        js_csum="$(sha256sum "$js_dir/guest_copy.bin" 2>/dev/null | cut -d' ' -f1)"
        if [ "$js_csum" != "$HOST_SUM" ]; then
            js_fail="guest-written copy sha256 '$js_csum' != host '$HOST_SUM'"
        fi
    fi
    if [ -n "$js_fail" ]; then
        kvm_guest_log_tail "$js_log" "$js_label"
        test_result_record FAIL "$js_label: $js_fail"
    else
        test_result_record PASS "$js_label: guest read matches host sha256 $HOST_SUM, guest write and ${PAYLOAD_KB}KiB copy verified on host"
    fi
}

run_9p() {
    lbl=9p
    case "$QEMU_HELP_DEVICES" in
        *virtio-9p-pci*) ;;
        *) test_result_record SKIP "$lbl: $QEMU_BIN has no virtio-9p-pci device"; return 0 ;;
    esac
    guest_config_check "$lbl" CONFIG_NET_9P:9pnet CONFIG_NET_9P_VIRTIO:9pnet_virtio CONFIG_9P_FS:9p || return 0
    sd="$WORK/share-9p"
    make_payload "$sd" || { test_result_record FAIL "$lbl: cannot create the host payload"; return 0; }
    lg="$WORK/console-9p.log"
    start_guest "$lbl" "$lg" "tk_mode=9p tk_token=$TOKEN" \
        -virtfs "local,path=$sd,mount_tag=tkshare,security_model=none,id=fs0"
    kvm_guest_wait_marker "$lg" '^TK_DONE' "$GUEST_TIMEOUT" "$QEMU_PID" || log_warn "$lbl: no TK_DONE within ${GUEST_TIMEOUT}s"
    finish_guest "$lg" "$lbl"
    judge_share "$lbl" "$lg" "$sd"
}

start_virtiofsd() {
    # $1 shared dir, $2 socket. Sets VFSD_PID. Returns 0, 1 on failure.
    VFSD_BIN="$(kvm_guest_find_virtiofsd 2>/dev/null || true)"
    [ -n "$VFSD_BIN" ] || return 2
    rm -f "$2"
    if "$VFSD_BIN" --help 2>&1 | grep -q -- '--shared-dir'; then
        "$VFSD_BIN" --socket-path="$2" --shared-dir="$1" --sandbox none --cache auto \
            </dev/null >"$WORK/virtiofsd.out" 2>&1 &
    else
        "$VFSD_BIN" --socket-path="$2" -o "source=$1" -o cache=auto -o no_posix_lock \
            </dev/null >"$WORK/virtiofsd.out" 2>&1 &
    fi
    VFSD_PID=$!
    vt=0
    while [ "$vt" -lt 10 ] && [ ! -S "$2" ]; do
        kill -0 "$VFSD_PID" 2>/dev/null || break
        sleep 1
        vt=$((vt + 1))
    done
    [ -S "$2" ] && return 0
    log_info "virtiofsd output:"
    tail -n 20 "$WORK/virtiofsd.out" 2>/dev/null
    return 1
}

run_virtiofs() {
    lbl=virtiofs
    case "$QEMU_HELP_DEVICES" in
        *vhost-user-fs-pci*) ;;
        *) test_result_record SKIP "$lbl: $QEMU_BIN has no vhost-user-fs-pci device"; return 0 ;;
    esac
    if ! kvm_guest_find_virtiofsd >/dev/null 2>&1; then
        test_result_record SKIP "$lbl: virtiofsd is not installed"
        return 0
    fi
    guest_config_check "$lbl" CONFIG_FUSE_FS:fuse CONFIG_VIRTIO_FS:virtiofs || return 0
    sd="$WORK/share-vfs"
    make_payload "$sd" || { test_result_record FAIL "$lbl: cannot create the host payload"; return 0; }
    sock="$WORK/vfsd.sock"
    start_virtiofsd "$sd" "$sock"
    vrc=$?
    if [ "$vrc" -ne 0 ]; then
        kvm_guest_stop "$VFSD_PID"
        VFSD_PID=""
        test_result_record FAIL "$lbl: virtiofsd did not create $sock"
        return 0
    fi
    lg="$WORK/console-vfs.log"
    start_guest "$lbl" "$lg" "tk_mode=virtiofs tk_token=$TOKEN" \
        -object "memory-backend-memfd,id=mem,size=${GUEST_MEM}M,share=on" -numa node,memdev=mem \
        -chardev "socket,id=char0,path=$sock" -device vhost-user-fs-pci,chardev=char0,tag=tkshare
    kvm_guest_wait_marker "$lg" '^TK_DONE' "$GUEST_TIMEOUT" "$QEMU_PID" || log_warn "$lbl: no TK_DONE within ${GUEST_TIMEOUT}s"
    finish_guest "$lg" "$lbl"
    judge_share "$lbl" "$lg" "$sd"
}

run_libvirt() {
    lbl=virtiofs-libvirt
    if ! command -v virsh >/dev/null 2>&1; then
        test_result_record SKIP "$lbl: virsh (libvirt) is not installed"
        return 0
    fi
    if ! virsh -c qemu:///system version >"$WORK/virsh-version.out" 2>&1; then
        test_result_record SKIP "$lbl: libvirt daemon qemu:///system is not reachable ($(head -n 1 "$WORK/virsh-version.out"))"
        return 0
    fi
    if ! kvm_guest_find_virtiofsd >/dev/null 2>&1; then
        test_result_record SKIP "$lbl: virtiofsd is not installed"
        return 0
    fi
    guest_config_check "$lbl" CONFIG_FUSE_FS:fuse CONFIG_VIRTIO_FS:virtiofs || return 0
    sd="$WORK/share-lv"
    make_payload "$sd" || { test_result_record FAIL "$lbl: cannot create the host payload"; return 0; }
    lg="$WORK/console-lv.log"
    : >"$lg"
    chmod 666 "$lg"
    if [ "$ACCEL" = kvm ]; then
        dtype=kvm; cpu="<cpu mode='host-passthrough'>"; gic=host
    else
        dtype=qemu; cpu="<cpu mode='custom'><model>max</model>"; gic=3
    fi
    VIRSH_DOM="tk-kvm-share-$$"
    cat >"$WORK/domain.xml" <<XML
<domain type='$dtype'>
  <name>$VIRSH_DOM</name>
  <memory unit='MiB'>$GUEST_MEM</memory>
  <memoryBacking><source type='memfd'/><access mode='shared'/></memoryBacking>
  <vcpu>2</vcpu>
  <os>
    <type arch='aarch64' machine='virt'>hvm</type>
    <kernel>$WORK/kernel</kernel>
    <initrd>$WORK/initrd.gz</initrd>
    <cmdline>console=ttyAMA0 rdinit=/init panic=-1 tk_mode=virtiofs tk_token=$TOKEN</cmdline>
  </os>
  <features><gic version='$gic'/></features>
  $cpu<numa><cell id='0' cpus='0-1' memory='$GUEST_MEM' unit='MiB' memAccess='shared'/></numa></cpu>
  <on_poweroff>destroy</on_poweroff>
  <on_reboot>destroy</on_reboot>
  <on_crash>destroy</on_crash>
  <devices>
    <emulator>$QEMU_BIN</emulator>
    <filesystem type='mount' accessmode='passthrough'>
      <driver type='virtiofs'/>
      <source dir='$sd'/>
      <target dir='tkshare'/>
    </filesystem>
    <serial type='file'>
      <source path='$lg'/>
      <target type='system-serial' port='0'><model name='pl011'/></target>
    </serial>
  </devices>
</domain>
XML
    if ! virsh -c qemu:///system create "$WORK/domain.xml" >"$WORK/virsh-create.out" 2>&1; then
        log_info "virsh create output:"
        tail -n 20 "$WORK/virsh-create.out"
        VIRSH_DOM=""
        test_result_record FAIL "$lbl: virsh create of the virtiofs domain failed: $(tail -n 1 "$WORK/virsh-create.out")"
        return 0
    fi
    kvm_guest_wait_marker "$lg" '^TK_DONE' "$GUEST_TIMEOUT" "$SELF_PID" || log_warn "$lbl: no TK_DONE within ${GUEST_TIMEOUT}s"
    virsh -c qemu:///system destroy "$VIRSH_DOM" >/dev/null 2>&1
    VIRSH_DOM=""
    cp "$lg" "$RESULT_DIR/guest-$lbl.log" 2>/dev/null
    judge_share "$lbl" "$lg" "$sd"
}

ping_count_replies() {
    # stdin: ping output. Prints the number of replies.
    grep -c 'bytes from'
}

run_network() {
    lbl=network
    if [ ! -c /dev/net/tun ]; then
        test_result_record SKIP "$lbl: /dev/net/tun is not present on the host"
        return 0
    fi
    for c in ip ping; do
        command -v "$c" >/dev/null 2>&1 || { test_result_record SKIP "$lbl: host tool '$c' is missing"; return 0; }
    done
    case "$QEMU_HELP_DEVICES" in
        *virtio-net-pci*) ;;
        *) test_result_record SKIP "$lbl: $QEMU_BIN has no virtio-net-pci device"; return 0 ;;
    esac
    guest_config_check "$lbl" CONFIG_NET CONFIG_VIRTIO_NET:virtio_net || return 0
    if ip link show "$TAP_IF" >/dev/null 2>&1; then
        test_result_record SKIP "$lbl: host interface $TAP_IF already exists and is owned by another component, use --tap-if"
        return 0
    fi
    if ! ip tuntap add dev "$TAP_IF" mode tap >"$WORK/tap.out" 2>&1; then
        test_result_record FAIL "$lbl: ip tuntap add $TAP_IF failed with /dev/net/tun present: $(head -n 1 "$WORK/tap.out")"
        return 0
    fi
    TAP_CREATED=1
    if ! ip addr add "$HOST_IP/24" dev "$TAP_IF" || ! ip link set "$TAP_IF" up; then
        test_result_record FAIL "$lbl: cannot configure $TAP_IF with $HOST_IP/24"
        cleanup_tap
        return 0
    fi
    log_info "$lbl: host $TAP_IF configured: $(ip -o addr show dev "$TAP_IF" 2>/dev/null | head -n 2 | tr '\n' ' ')"
    lg="$WORK/console-net.log"
    start_guest "$lbl" "$lg" "tk_mode=net tk_ip=$GUEST_IP tk_peer=$HOST_IP tk_hold=$GUEST_TIMEOUT" \
        -netdev "tap,id=n0,ifname=$TAP_IF,script=no,downscript=no" -device virtio-net-pci,netdev=n0
    g2h=""
    h2g=0
    if kvm_guest_wait_marker "$lg" '^TK_NET_UP' "$GUEST_TIMEOUT" "$QEMU_PID"; then
        ping -c 5 -W 2 "$GUEST_IP" >"$WORK/ping-h2g.out" 2>&1
        h2g="$(ping_count_replies <"$WORK/ping-h2g.out")"
        log_info "$lbl: host -> guest $GUEST_IP: $h2g/5 replies"
        tail -n 3 "$WORK/ping-h2g.out"
        kvm_guest_wait_marker "$lg" '^TK_PING_HOST=' 60 "$QEMU_PID"
        g2h="$(grep '^TK_PING_HOST=' "$lg" | tr -d '\r' | head -n 1)"
    else
        log_warn "$lbl: guest did not report TK_NET_UP within ${GUEST_TIMEOUT}s"
    fi
    finish_guest "$lg" "$lbl"
    cp "$WORK/ping-h2g.out" "$RESULT_DIR/ping-host-to-guest.out" 2>/dev/null
    grep '^TK_' "$lg" 2>/dev/null | tr -d '\r' | while IFS= read -r l; do log_info "$lbl console: $l"; done
    cleanup_tap
    if ! grep -q '^TK_BOOT' "$lg"; then
        kvm_guest_log_tail "$lg" "$lbl"
        if [ "$CFG_UNVERIFIED" -eq 1 ]; then
            test_result_record SKIP "$lbl: guest never reached its init and the guest kernel config could not be verified"
        else
            test_result_record FAIL "$lbl: guest did not boot to its init (${QEMU_EXIT}; timeout ${GUEST_TIMEOUT}s)"
        fi
    elif ! grep -q '^TK_NET_UP' "$lg"; then
        kvm_guest_log_tail "$lg" "$lbl"
        test_result_record FAIL "$lbl: guest booted but never brought its interface up"
    elif [ "$h2g" -lt "$PING_MIN" ]; then
        kvm_guest_log_tail "$lg" "$lbl"
        test_result_record FAIL "$lbl: host -> guest ping got $h2g/5 replies, need $PING_MIN"
    elif [ "$g2h" != "TK_PING_HOST=ok" ]; then
        kvm_guest_log_tail "$lg" "$lbl"
        test_result_record FAIL "$lbl: guest -> host ping failed (${g2h:-no result reported})"
    else
        test_result_record PASS "$lbl: ping works both ways over $TAP_IF/virtio-net-pci (host->guest $h2g/5, guest->host ok)"
    fi
}

cleanup_tap() {
    if [ "$TAP_CREATED" -eq 1 ]; then
        ip link del "$TAP_IF" >/dev/null 2>&1
        TAP_CREATED=0
    fi
}

for t in $TRANSPORTS; do
    log_info "=== transport: $t ==="
    case "$t" in
        9p) run_9p ;;
        virtiofs) run_virtiofs ;;
        libvirt) run_libvirt ;;
        network) run_network ;;
    esac
done

log_info "=== host kernel log window ==="
if [ -n "$KLOG_MARK" ] && kernel_log_since "$KLOG_MARK" "$RESULT_DIR/dmesg-window.log" 2>/dev/null; then
    faults="$(kernel_log_filter_faults "$RESULT_DIR/dmesg-window.log" '(^|[^[:alnum:]_])(kvm[a-z_]*|vhost[a-z_]*|virtio[a-z_]*|p9_[a-z_]*|v9fs_[a-z_]*|virtio_fs[a-z_]*|fuse_[a-z_]*|tun_[a-z_]*|tap_[a-z_]*)' 2>/dev/null || true)"
    if [ -n "$faults" ]; then
        printf '%s\n' "$faults" | head -n 60
        test_result_record FAIL "host kernel fault block attributed to KVM/vhost/virtio/9p/fuse/tun during the run"
    else
        log_info "no attributed host kernel fault in the run window"
    fi
else
    log_warn "host kernel log unavailable, fault window not checked"
fi

cleanup
test_result_finish
