#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Real-time latency of a PREEMPT_RT guest under QEMU/KVM: launch the guest
# kernel (--guest-kernel, by default the host kernel) with the host cyclictest
# in its initramfs, confirm from the guest shell that the guest is PREEMPT_RT,
# then run cyclictest in the guest WARMUP + SAMPLES times in the same guest and
# report the min, median and max of the per-run worst-case latency.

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

TESTNAME="KVM_QEMU_Guest_RT_Latency_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

usage() {
    cat <<USAGE
Usage: $0 [options]
  --guest-kernel FILE  guest kernel: a raw arm64 Image or a unified kernel
                       image; default: the host kernel
  --cyclictest FILE    cyclictest copied into the guest (default: PATH)
  --samples N          measured cyclictest runs, at least 3 (default: 5)
  --warmup N           unmeasured runs before them (default: 1)
  --guest-seconds S    duration of each cyclictest run (default: 10)
  --vcpus N            guest vCPUs and cyclictest threads, or "max" (default: 2)
  --mem MiB            guest memory (default: 512)
  --max-latency-us N   goal for the worst run's max latency, 0 = none (default: 0)
  --busybox FILE       busybox for the guest initramfs (default: PATH)
  --guest-timeout S    bound for the ready line and power off (default: 120)
  --outdir DIR         evidence directory (default: ./results/$TESTNAME)
  --allow-tcg          run a TCG-emulated guest when /dev/kvm is missing
  -h, --help
USAGE
}

GUEST_KERNEL_OPT=""
CYCLICTEST_OPT=""
SAMPLES=5
WARMUP=1
GUEST_SECONDS=10
VCPUS=2
GUEST_MEM=512
GOAL=0
BUSYBOX_OPT=""
GUEST_TIMEOUT=120
OUTDIR_OPT=""
ALLOW_TCG="${ALLOW_TCG:-0}"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --guest-kernel) GUEST_KERNEL_OPT="${2:-}"; shift 2 || break ;;
        --cyclictest) CYCLICTEST_OPT="${2:-}"; shift 2 || break ;;
        --samples) SAMPLES="${2:-}"; shift 2 || break ;;
        --warmup) WARMUP="${2:-}"; shift 2 || break ;;
        --guest-seconds) GUEST_SECONDS="${2:-}"; shift 2 || break ;;
        --vcpus) VCPUS="${2:-}"; shift 2 || break ;;
        --mem) GUEST_MEM="${2:-}"; shift 2 || break ;;
        --max-latency-us) GOAL="${2:-}"; shift 2 || break ;;
        --busybox) BUSYBOX_OPT="${2:-}"; shift 2 || break ;;
        --guest-timeout) GUEST_TIMEOUT="${2:-}"; shift 2 || break ;;
        --outdir) OUTDIR_OPT="${2:-}"; shift 2 || break ;;
        --allow-tcg) ALLOW_TCG=1; shift ;;
        -h|--help) usage; test_result_finish SKIP "$TESTNAME SKIP - usage requested" ;;
        *) usage; test_result_finish FAIL "$TESTNAME FAIL - unknown or incomplete option: $1" ;;
    esac
done
if [ "$#" -gt 0 ]; then
    usage
    test_result_finish FAIL "$TESTNAME FAIL - option is missing its value"
fi
for v in GUEST_SECONDS GUEST_MEM GUEST_TIMEOUT; do
    val=""
    eval "val=\${$v}"
    case "$val" in
        ''|*[!0-9]*|0) test_result_finish FAIL "$TESTNAME FAIL - $v must be a positive integer, got '$val'" ;;
    esac
done
for v in SAMPLES WARMUP GOAL; do
    val=""
    eval "val=\${$v}"
    case "$val" in
        ''|*[!0-9]*) test_result_finish FAIL "$TESTNAME FAIL - $v must be a non-negative integer, got '$val'" ;;
    esac
done
if [ "$SAMPLES" -lt 3 ]; then
    test_result_finish FAIL "$TESTNAME FAIL - --samples must be at least 3 for a median, got $SAMPLES"
fi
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
log_info "Selection: guest-kernel='${GUEST_KERNEL_OPT:-host kernel}' samples=$SAMPLES warmup=$WARMUP guest-seconds=$GUEST_SECONDS vcpus=$VCPUS mem=${GUEST_MEM}M goal=${GOAL}us (0 = none)"
ensure_reasonable_clock || :
wait_for_time_sync || :
log_info "Host: kernel=$(uname -r 2>/dev/null) version='$(uname -v 2>/dev/null)' evidence=$RESULT_DIR"

WORK="$(mktemp -d "$RESULT_DIR/kvm-rt-kpi.XXXXXX")" || test_result_finish SKIP "$TESTNAME SKIP - cannot create a work directory under $RESULT_DIR"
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
# cyclictest comes from rt-tests, which the Yocto images install only with the
# linux-qcom-rt kernel (meta-qcom-distro qcom-minimal-image.bb).
if [ -n "$CYCLICTEST_OPT" ]; then
    [ -x "$CYCLICTEST_OPT" ] || { cleanup; test_result_finish FAIL "$TESTNAME FAIL - --cyclictest $CYCLICTEST_OPT is not executable"; }
    CYC="$CYCLICTEST_OPT"
else
    CYC="$(command -v cyclictest 2>/dev/null || true)"
    [ -n "$CYC" ] || {
        cleanup
        test_result_finish SKIP "$TESTNAME SKIP - cyclictest (rt-tests) is not installed: the image ships rt-tests only with the linux-qcom-rt kernel (meta-qcom-distro qcom-minimal-image.bb CORE_IMAGE_EXTRA_INSTALL), so this image provides no guest latency tool; pass --cyclictest or run on the RT distro image"
    }
fi

msg="$(kvm_rt_stage_binary "$KVM_RT_ROOT" "$CYC" cyclictest)" || {
    cleanup
    test_result_finish FAIL "$TESTNAME FAIL - cannot stage $CYC in the guest initramfs: $msg"
}
log_info "Guest initramfs: $msg"
kvm_initramfs_write "$KVM_RT_ROOT" "$KVM_RT_INITRD" || {
    cleanup
    test_result_finish FAIL "$TESTNAME FAIL - cannot rewrite the guest initramfs with cyclictest"
}
chmod 644 "$KVM_RT_INITRD"
POLL="$(kvm_guest_poll_interval)"
TIMEOUT_MS=$((GUEST_TIMEOUT * 1000))
RUN_MS=$(( (GUEST_SECONDS + GUEST_TIMEOUT) * 1000 ))
KLOG_MARK="$(kernel_log_mark 2>/dev/null || true)"
G="$WORK/guest"

finish_guest() {
    if kvm_rt_guest_poweroff "$G" "$TIMEOUT_MS" "$POLL"; then
        log_info "shutdown: the guest powered off ('reboot: Power down') and QEMU exited 0"
        kvm_rt_show_guest "$G" guest
    else
        kvm_rt_show_guest "$G" guest tail
        test_result_record FAIL "shutdown: $KVM_RT_WHY"
    fi
}

kvm_rt_guest_start "$G" "$VCPUS" "$GUEST_MEM" || {
    cleanup
    test_result_finish FAIL "$TESTNAME FAIL - cannot create the virtio console FIFOs in $G"
}
if ! kvm_guest_console_wait "$G/console.log" '^TK_READY ' "$TIMEOUT_MS" "$KVM_RT_QEMU_PID" "$POLL"; then
    kvm_rt_guest_stop
    kvm_rt_show_guest "$G" launch tail
    kvm_host_log_since "$KLOG_MARK" "$RESULT_DIR/dmesg-window.log" host-dmesg
    cleanup
    test_result_finish FAIL "$TESTNAME FAIL - guest kernel $KVM_RT_SOURCE did not reach userspace within ${GUEST_TIMEOUT}s"
fi
log_info "Guest ready: $(tr -d '\r' <"$G/console.log" | grep -m 1 '^TK_READY ')"
sleep 1
if ! kvm_rt_guest_identity "$G" "$TIMEOUT_MS" "$POLL"; then
    kvm_rt_guest_stop
    kvm_rt_show_guest "$G" guest tail
    cleanup
    test_result_finish FAIL "$TESTNAME FAIL - cannot read uname from the guest shell"
fi
log_info "Guest: uname -r '$KVM_RT_G_REL', uname -v '$KVM_RT_G_VER', preemption model $KVM_RT_G_MODEL"
if [ "$KVM_RT_G_MODEL" != PREEMPT_RT ]; then
    finish_guest
    cleanup
    [ "${TEST_RESULT_FAIL_COUNT:-0}" -gt 0 ] && test_result_finish
    test_result_finish SKIP "$TESTNAME SKIP - the guest kernel is not PREEMPT_RT (uname -v '$KVM_RT_G_VER', model $KVM_RT_G_MODEL): a real-time latency KPI needs an RT guest; pass --guest-kernel with a linux-qcom-rt Image or UKI, or run on the RT distro image"
fi

CYC_CMD="cyclictest -q -m -p 80 -i 1000 -t $VCPUS -a -D $GUEST_SECONDS"
SAMPLES_FILE="$RESULT_DIR/max_us.txt"
: >"$SAMPLES_FILE"
TOTAL=$((WARMUP + SAMPLES))
i=1
while [ "$i" -le "$TOTAL" ]; do
    kind=sample
    [ "$i" -le "$WARMUP" ] && kind=warmup
    log_info "run $i/$TOTAL ($kind): guest# $CYC_CMD"
    kvm_rt_guest_exec "$G" CYC "$CYC_CMD" "$RUN_MS" "$POLL"
    erc=$?
    sed 's/^/[cyclictest run '"$i"'] /' "$KVM_RT_OUT" 2>/dev/null | grep -v 'TK_CYC\|^\[cyclictest run [0-9]*\] *$'
    if [ "$erc" -ne 0 ]; then
        test_result_record FAIL "run $i/$TOTAL: cyclictest gave no end line within $((RUN_MS / 1000))s (wait status $erc)"
        break
    fi
    if [ "$KVM_RT_RC" != 0 ]; then
        test_result_record FAIL "run $i/$TOTAL: cyclictest exited with status $KVM_RT_RC in the guest"
        break
    fi
    if ! max="$(kvm_rt_cyclictest_max "$KVM_RT_OUT" "$VCPUS")"; then
        test_result_record FAIL "run $i/$TOTAL: cyclictest printed not exactly $VCPUS thread summary lines with a Max value"
        break
    fi
    log_info "run $i/$TOTAL ($kind): worst thread max latency ${max} us"
    [ "$kind" = sample ] && echo "$max" >>"$SAMPLES_FILE"
    i=$((i + 1))
done

if [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ]; then
    stats="$(numeric_min_median_max "$SAMPLES_FILE")"
    # numeric_min_median_max prints "<count> <min> <median> <max>".
    cnt="$(printf '%s\n' "$stats" | awk '{ print $1 + 0 }')"
    # min and max are integers (cyclictest prints us); an even sample count
    # can give a fractional median, printed as such.
    mn="$(printf '%s\n' "$stats" | awk '{ print $2 + 0 }')"
    md="$(printf '%s\n' "$stats" | awk '{ print $3 + 0 }')"
    mx="$(printf '%s\n' "$stats" | awk '{ print $4 + 0 }')"
    printf 'metric\tcount\tmin_us\tmedian_us\tmax_us\tgoal_us\n' >"$RESULT_DIR/kpi_summary.tsv"
    printf 'guest_cyclictest_max\t%s\t%s\t%s\t%s\t%s\n' "$cnt" "$mn" "$md" "$mx" "$GOAL" >>"$RESULT_DIR/kpi_summary.tsv"
    echo "[KPI] kvm_rt_guest_cyclictest_max_us samples=$cnt min=$mn median=$md max=$mx vcpus=$VCPUS seconds=$GUEST_SECONDS accel=$KVM_GUEST_ACCEL"
    if [ "$cnt" -ne "$SAMPLES" ]; then
        test_result_record FAIL "measured $cnt of $SAMPLES samples"
    elif [ "$GOAL" -gt 0 ] && [ "$mx" -gt "$GOAL" ]; then
        test_result_record FAIL "worst guest cyclictest max ${mx} us exceeds the goal ${GOAL} us (median ${md} us, $cnt samples)"
    else
        test_result_record PASS "PREEMPT_RT guest cyclictest max latency min=${mn} us median=${md} us max=${mx} us over $cnt runs of ${GUEST_SECONDS}s, $VCPUS vCPUs (goal ${GOAL} us, 0 = none)"
    fi
fi
finish_guest

log_info "=== host kernel log window ==="
if [ -n "$KLOG_MARK" ] && kernel_log_since "$KLOG_MARK" "$RESULT_DIR/dmesg-window.log" 2>/dev/null; then
    log_info "host kernel log window since the run start mark: $KERNEL_LOG_SINCE_STATUS"
    kvm_kernel_log_scan "$RESULT_DIR/dmesg-window.log" "$RESULT_DIR" "the guest latency run"
    if [ "$KVM_SCAN_ERR_N" -gt 0 ]; then
        test_result_record FAIL "host kernel logged $KVM_SCAN_ERR_N KVM error line(s) during the guest latency run, first: $KVM_SCAN_ERR_FIRST"
    fi
    if [ "$KVM_SCAN_FAULT_RC" -eq 0 ]; then
        test_result_record FAIL "host kernel fault block attributed to kvm/vgic during the guest latency run ($KVM_SCAN_FAULT_N fault header line(s)), first: $KVM_SCAN_FAULT_FIRST"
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
cleanup
test_result_finish
