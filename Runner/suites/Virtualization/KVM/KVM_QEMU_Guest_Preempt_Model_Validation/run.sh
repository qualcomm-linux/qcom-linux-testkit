#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Launch a guest kernel under QEMU/KVM (--guest-kernel, by default the host
# kernel) and check the build the guest runs: uname -r and uname -v from the
# guest shell must equal the banner of the staged image, and when that build is
# a real-time (PREEMPT_RT) kernel, the guest must report it (uname -v, and
# /sys/kernel/realtime = 1 when the kernel has that attribute). A guest kernel
# that is not real-time records the RT identity case as SKIP with its uname -v;
# the launch and identity cases still run.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_kvm_rt.sh"

TESTNAME="KVM_QEMU_Guest_Preempt_Model_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
# --res-file lets the Stability wrapper keep one result per launch.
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
  --guest-kernel FILE  guest kernel: a raw arm64 Image or a unified kernel
                       image (its .linux section is booted); default: the
                       host kernel (/boot Image, the booted deployment or a UKI)
  --vcpus N            guest vCPUs, a positive integer or "max" (default: 2)
  --mem MiB            guest memory (default: 512)
  --busybox FILE       busybox for the guest initramfs (default: PATH)
  --guest-timeout S    bound for each phase: ready line, each guest command
                       and power off (default: 120)
  --outdir DIR         evidence directory (default: ./results/$TESTNAME)
  --res-file FILE      result file (default: $TESTNAME.res next to run.sh)
  --allow-tcg          run a TCG-emulated guest when /dev/kvm is missing
                       (default: SKIP, a TCG guest is not KVM coverage)
  -h, --help
USAGE
}

GUEST_KERNEL_OPT=""
VCPUS=2
GUEST_MEM=512
BUSYBOX_OPT=""
GUEST_TIMEOUT=120
OUTDIR_OPT=""
ALLOW_TCG="${ALLOW_TCG:-0}"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --guest-kernel) GUEST_KERNEL_OPT="${2:-}"; shift 2 || break ;;
        --vcpus) VCPUS="${2:-}"; shift 2 || break ;;
        --mem) GUEST_MEM="${2:-}"; shift 2 || break ;;
        --busybox) BUSYBOX_OPT="${2:-}"; shift 2 || break ;;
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
[ "$VCPUS" = max ] && VCPUS="$HOST_CPUS"
case "$VCPUS" in
    ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME FAIL - --vcpus must be a positive integer or 'max', got '$VCPUS'" ;;
esac
if [ "$VCPUS" -gt "$HOST_CPUS" ]; then
    test_result_finish FAIL "$TESTNAME FAIL - --vcpus $VCPUS exceeds the $HOST_CPUS online host CPUs"
fi

WORK=""
cleanup() {
    kvm_rt_guest_stop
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
log_info "Selection: guest-kernel='${GUEST_KERNEL_OPT:-host kernel}' vcpus=$VCPUS mem=${GUEST_MEM}M timeout=${GUEST_TIMEOUT}s per phase"
ensure_reasonable_clock || :
wait_for_time_sync || :
log_info "Host: kernel=$(uname -r 2>/dev/null) version='$(uname -v 2>/dev/null)' arch=$(uname -m 2>/dev/null) uid=$(id -u 2>/dev/null) evidence=$RESULT_DIR"

WORK="$(mktemp -d "$RESULT_DIR/kvm-preempt.XXXXXX")" || test_result_finish SKIP "$TESTNAME SKIP - cannot create a work directory under $RESULT_DIR"
chmod 755 "$WORK"
kvm_rt_prepare "$WORK" "$GUEST_KERNEL_OPT" "$BUSYBOX_OPT" "$ALLOW_TCG"
case $? in
    0) ;;
    2)
        cleanup
        test_result_finish SKIP "$TESTNAME SKIP - $KVM_RT_WHY"
        ;;
    *)
        cleanup
        test_result_finish FAIL "$TESTNAME FAIL - $KVM_RT_WHY"
        ;;
esac
POLL="$(kvm_guest_poll_interval)"
TIMEOUT_MS=$((GUEST_TIMEOUT * 1000))
KLOG_MARK="$(kernel_log_mark 2>/dev/null || true)"
G="$WORK/guest"
BANNER_MODEL="none"
[ -n "$KVM_RT_BANNER" ] && BANNER_MODEL="$(kvm_rt_preempt_model "$KVM_RT_BANNER")"

kvm_rt_guest_start "$G" "$VCPUS" "$GUEST_MEM" || {
    cleanup
    test_result_finish FAIL "$TESTNAME FAIL - cannot create the virtio console FIFOs in $G"
}
kvm_guest_console_wait "$G/console.log" '^TK_READY ' "$TIMEOUT_MS" "$KVM_RT_QEMU_PID" "$POLL"
wrc=$?
if [ "$wrc" -ne 0 ]; then
    why="no ready line on the virtio console within ${GUEST_TIMEOUT}s"
    if [ "$wrc" -eq 1 ]; then
        wait "$KVM_RT_QEMU_PID" 2>/dev/null
        why="QEMU exited with status $? before the ready line"
    fi
    if grep -q '^TK_HVC=missing' "$G/serial.log" 2>/dev/null; then
        why="$why; the guest init found no /dev/hvc0"
    elif ! grep -q '^TK_BOOT' "$G/serial.log" 2>/dev/null; then
        why="$why; the guest never reached its init"
    fi
    kvm_rt_guest_stop
    kvm_rt_show_guest "$G" launch tail
    test_result_record FAIL "launch: guest kernel $KVM_RT_SOURCE did not reach userspace under $KVM_GUEST_ACCEL: $why"
    kvm_host_log_since "$KLOG_MARK" "$RESULT_DIR/dmesg-window.log" host-dmesg
    cleanup
    test_result_finish
fi
ready_ms=$((KVM_GUEST_SEEN_MS - KVM_RT_T0))
ready="$(tr -d '\r' <"$G/console.log" | grep -m 1 '^TK_READY ')"
test_result_record PASS "launch: guest kernel $KVM_RT_SOURCE reached userspace under $KVM_GUEST_ACCEL with $VCPUS vCPUs in ${ready_ms} ms ($ready)"

sleep 1
kvm_rt_guest_identity "$G" "$TIMEOUT_MS" "$POLL"
irc=$?
if [ "$irc" -ne 0 ]; then
    case "$irc" in
        1) why="QEMU exited" ;;
        2) why="no answer within ${GUEST_TIMEOUT}s" ;;
        3) why="the command could not be written to the virtio console" ;;
        *) why="the answer lacks uname -r or uname -v: $(tr '\n' ' ' <"$KVM_RT_OUT" 2>/dev/null)" ;;
    esac
    test_result_record FAIL "identity: cannot read uname from the guest shell ($why)"
else
    log_info "Guest: uname -r '$KVM_RT_G_REL', uname -v '$KVM_RT_G_VER', preemption model $KVM_RT_G_MODEL, /sys/kernel/realtime '$KVM_RT_G_REALTIME'"
    echo "GUEST_IDENTITY release=$KVM_RT_G_REL model=$KVM_RT_G_MODEL version=$KVM_RT_G_VER"
    if [ -z "$KVM_RT_BANNER" ]; then
        log_warn "identity: the staged image has no readable banner, the guest build is not compared"
    else
        case "$KVM_RT_BANNER" in
            "Linux version $KVM_RT_G_REL "*" $KVM_RT_G_VER")
                test_result_record PASS "identity: the guest runs the staged kernel build (uname -r $KVM_RT_G_REL, uname -v '$KVM_RT_G_VER' match the image banner, preemption model $KVM_RT_G_MODEL)"
                ;;
            *)
                test_result_record FAIL "identity: the guest reports uname -r '$KVM_RT_G_REL' uname -v '$KVM_RT_G_VER', the staged image banner is '$KVM_RT_BANNER'"
                ;;
        esac
    fi
    # RT identity: a real-time build must be real-time in the guest; any other
    # build is not an RT guest and never passes this case.
    if [ "$KVM_RT_G_MODEL" = PREEMPT_RT ]; then
        case "$KVM_RT_G_REALTIME" in
            1) test_result_record PASS "rt: the guest kernel is PREEMPT_RT (uname -v '$KVM_RT_G_VER') and /sys/kernel/realtime is 1" ;;
            # declared state: the qcom kernel has no realtime attribute, kernel/ksysfs.c at https://github.com/qualcomm-linux/kernel/blob/67aa54e02ff685aca400e379dc97090196b9d9a6/kernel/ksysfs.c
            none) test_result_record PASS "rt: the guest kernel is PREEMPT_RT (uname -v '$KVM_RT_G_VER'); this kernel has no /sys/kernel/realtime attribute, uname -v is the RT identity" ;;
            *) test_result_record FAIL "rt: the guest uname -v says PREEMPT_RT but /sys/kernel/realtime is '$KVM_RT_G_REALTIME', expected 1" ;;
        esac
    elif [ "$BANNER_MODEL" = PREEMPT_RT ]; then
        test_result_record FAIL "rt: the staged image is a PREEMPT_RT build ('$KVM_RT_BANNER') but the guest reports uname -v '$KVM_RT_G_VER'"
    else
        test_result_record SKIP "rt: the guest kernel is not a real-time build (uname -v '$KVM_RT_G_VER', preemption model $KVM_RT_G_MODEL), so the PREEMPT_RT identity does not apply to it; pass --guest-kernel with a linux-qcom-rt Image or UKI, or run on the RT distro image"
    fi
fi

if kvm_rt_guest_poweroff "$G" "$TIMEOUT_MS" "$POLL"; then
    log_info "shutdown: the guest powered off ('reboot: Power down') and QEMU exited 0"
    kvm_rt_show_guest "$G" guest
else
    kvm_rt_show_guest "$G" guest tail
    test_result_record FAIL "shutdown: $KVM_RT_WHY"
fi

log_info "=== host kernel log window ==="
if [ -n "$KLOG_MARK" ] && kernel_log_since "$KLOG_MARK" "$RESULT_DIR/dmesg-window.log" 2>/dev/null; then
    log_info "host kernel log window since the run start mark: $KERNEL_LOG_SINCE_STATUS"
    kvm_kernel_log_scan "$RESULT_DIR/dmesg-window.log" "$RESULT_DIR" "the guest preemption model run"
    if [ "$KVM_SCAN_ERR_N" -gt 0 ]; then
        test_result_record FAIL "host kernel logged $KVM_SCAN_ERR_N KVM error line(s) during the guest preemption model run, first: $KVM_SCAN_ERR_FIRST"
    fi
    if [ "$KVM_SCAN_FAULT_RC" -eq 0 ]; then
        test_result_record FAIL "host kernel fault block attributed to kvm/vgic during the guest preemption model run ($KVM_SCAN_FAULT_N fault header line(s)), first: $KVM_SCAN_FAULT_FIRST"
    elif [ "$KVM_SCAN_FAULT_RC" -eq 2 ]; then
        log_warn "host kernel log window could not be split, fault window not checked"
    fi
else
    log_warn "host kernel log unavailable, fault window not checked"
fi
if [ "${TEST_RESULT_FAIL_COUNT:-0}" -gt 0 ]; then
    kvm_host_log_since "$KLOG_MARK" "$RESULT_DIR/dmesg-window.log" host-dmesg
fi
cp "$G/console.log" "$RESULT_DIR/console.log" 2>/dev/null
cp "$G/serial.log" "$RESULT_DIR/serial.log" 2>/dev/null
cleanup
test_result_finish
