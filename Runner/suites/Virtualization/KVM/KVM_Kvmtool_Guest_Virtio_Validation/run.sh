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

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kvm.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kvmtool.sh"

TESTNAME="KVM_Kvmtool_Guest_Virtio_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM
CLEAN_PIDS=""

cleanup() {
    for cl_p in $CLEAN_PIDS; do
        if kill -0 "$cl_p" 2>/dev/null; then
            kill -TERM "$cl_p" 2>/dev/null || true
            sleep 1
            kill -KILL "$cl_p" 2>/dev/null || true
        fi
    done
    for cl_f in $CLEAN_FILES; do
        rm -f "$cl_f" 2>/dev/null || true
    done
}
CLEAN_FILES=""
trap cleanup EXIT

usage() {
    cat <<EOF
Usage: $0 [options]
  --lkvm PATH          lkvm binary (default: staged APP_FALLBACK_DIR/lkvm, then PATH)
  --kernel FILE        guest kernel Image (default: image paths, host /boot)
  --initrd FILE        optional guest initramfs
  --cmdline STR        guest kernel command line (default: $KT_CMDLINE)
  --cpus N             guest vCPUs (default: $KT_CPUS)
  --mem-mb N           guest memory in MiB, min 64 (default: $KT_MEM)
  --boot-timeout S     seconds to reach the guest boot marker (default: $KT_BOOT_TIMEOUT)
  --stop-timeout S     seconds for lkvm stop to end the guest (default: $KT_STOP_TIMEOUT)
  --disk-mb N          size of the first virtio-blk image in MiB, second is twice (default: 4)
EOF
}

kvmtool_env_defaults
DISK_MB=4
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --disk-mb)
            [ $# -ge 2 ] || test_result_finish FAIL "Missing value for --disk-mb"
            kvmtool_min_uint "$2" 1 || test_result_finish FAIL "Invalid --disk-mb: $2"
            DISK_MB="$2"
            shift 2
            ;;
        *)
            kvmtool_common_opt "$@"
            kt_orc=$?
            if [ "$kt_orc" -eq 0 ]; then
                shift "$KT_SHIFT"
                continue
            fi
            if [ "$kt_orc" -eq 2 ]; then
                usage >&2
                test_result_finish FAIL "Invalid or missing value for option $1"
            fi
            usage >&2
            test_result_finish FAIL "Unknown option: $1"
            ;;
    esac
done

ensure_reasonable_clock || true
wait_for_time_sync || true
kvmtool_prereq "$KT_BIN_OPT"
RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "Cannot create evidence directory"
KMARK=$(kernel_log_mark 2>/dev/null || true)
FAILS=0
NET_UNPROVEN=0
FIRST_FAIL=""

note_fail() {
    FAILS=$((FAILS + 1))
    log_fail "$*"
    if [ -z "$FIRST_FAIL" ]; then
        FIRST_FAIL="$*"
    fi
}


# boot_guest <name> <cpus> <log> [extra lkvm args]: start and wait for the boot
# marker. Returns 0 booted, 1 exited early, 2 timeout. KT_PID is the guest.
boot_guest() {
    bg_name=$1
    bg_cpus=$2
    bg_log=$3
    shift 3
    kvmtool_start "$bg_name" "$bg_log" "$bg_cpus" "$KT_MEM" "$@"
    CLEAN_PIDS="$CLEAN_PIDS $KT_PID"
    kvmtool_wait_boot "$KT_PID" "$bg_log" "$KT_BOOT_TIMEOUT"
    bg_rc=$?
    log_info "step boot[$bg_name]: rc=$bg_rc boot_ms=$KT_BOOT_MS"
    return "$bg_rc"
}

# end_guest <name> <pid> <log>: lkvm stop must end the guest without a signal.
end_guest() {
    eg_t0=$(get_monotonic_ms)
    kvmtool_stop "$1" "$2" "$KT_STOP_TIMEOUT"
    eg_how=$?
    KT_STOP_MS=$(($(get_monotonic_ms) - eg_t0))
    log_info "step stop[$1]: how=$eg_how (0 stop, 1 TERM, 2 KILL) lkvm_rc=$KT_EXIT_RC stop_ms=$KT_STOP_MS"
    if [ "$eg_how" -ne 0 ]; then
        note_fail "guest $1 did not end with lkvm stop within ${KT_STOP_TIMEOUT}s (needed signal level $eg_how)"
        return 1
    fi
    eg_left=$(kvmtool_count "$1")
    if [ "$eg_left" -ne 0 ]; then
        note_fail "guest $1: $eg_left lkvm process(es) left after stop"
        return 1
    fi
    return 0
}

# check_boot <name> <rc> <log>: print the verdict evidence for a boot result.
check_boot() {
    case "$2" in
        0) return 0 ;;
        1) note_fail "guest $1: lkvm exited before the guest reached the kernel boot marker (exit status in console below)" ;;
        *) note_fail "guest $1: no boot marker within ${KT_BOOT_TIMEOUT}s" ;;
    esac
    kvmtool_tail "$3" 40
    return 1
}

mk_disk() {
    dd if=/dev/zero of="$1" bs=1048576 count="$2" 2>/dev/null || return 1
    CLEAN_FILES="$CLEAN_FILES $1"
    return 0
}
D1="$RESULT_DIR/disk1.img"
D2="$RESULT_DIR/disk2.img"
if ! mk_disk "$D1" "$DISK_MB" || ! mk_disk "$D2" "$((DISK_MB * 2))"; then
    test_result_finish FAIL "Cannot create disk images in $RESULT_DIR"
fi
sum1=$(cksum <"$D1")
sum2=$(cksum <"$D2")
want1=$((DISK_MB * 2048))
want2=$((DISK_MB * 4096))
log_info "disks: $D1 ${DISK_MB}MiB ($want1 sectors), $D2 $((DISK_MB * 2))MiB ($want2 sectors), cksum $sum1 / $sum2"

# Case 1: two virtio-blk disks, capacity and ordering seen by the guest.
g="tkkt-$$-blk"
glog="$RESULT_DIR/guest-blk.log"
boot_guest "$g" "$KT_CPUS" "$glog" -d "$D1" -d "$D2"
rc=$?
if check_boot "$g" "$rc" "$glog"; then
    grep -E 'virtio_blk|\[vd[a-z]\]' "$glog" | head -n 10 | cut -c1-160
    s1=$(sed -n 's/.*\[vda\] \([0-9]*\) 512-byte logical blocks.*/\1/p' "$glog" | head -n 1)
    s2=$(sed -n 's/.*\[vdb\] \([0-9]*\) 512-byte logical blocks.*/\1/p' "$glog" | head -n 1)
    if [ "$s1" = "$want1" ] && [ "$s2" = "$want2" ]; then
        log_pass "virtio-blk vda=$s1 vdb=$s2 sectors match the images"
    else
        note_fail "virtio-blk capacity: vda='${s1:-none}' (want $want1) vdb='${s2:-none}' (want $want2) in the guest console"
        kvmtool_tail "$glog" 40
    fi
fi
end_guest "$g" "$KT_PID" "$glog" || true
if [ "$(cksum <"$D1")" = "$sum1" ] && [ "$(cksum <"$D2")" = "$sum2" ]; then
    log_pass "disk images unchanged by a guest that never wrote them"
else
    note_fail "disk image content changed although the guest ran without userspace writers"
fi

# Case 2: no disk given, the guest must not invent a virtio-blk device.
g="tkkt-$$-nodisk"
glog="$RESULT_DIR/guest-nodisk.log"
boot_guest "$g" "$KT_CPUS" "$glog" -n mode=none
rc=$?
if check_boot "$g" "$rc" "$glog"; then
    if grep -Eq '\[vd[a-z]\] [0-9]+ 512-byte' "$glog"; then
        note_fail "guest without --disk reports a virtio-blk disk: $(grep -m 1 '\[vd' "$glog" | cut -c1-120)"
    else
        log_pass "guest without --disk has no virtio-blk disk"
    fi
fi
end_guest "$g" "$KT_PID" "$glog" || true

# Case 3: virtio-net with user mode networking starts and is probed.
g="tkkt-$$-net"
glog="$RESULT_DIR/guest-net.log"
boot_guest "$g" "$KT_CPUS" "$glog" -n mode=user
rc=$?
if check_boot "$g" "$rc" "$glog"; then
    if grep -Eqi 'virtio_net|eth0|virtio-net' "$glog"; then
        log_pass "guest probed virtio-net: $(grep -Em 1 -i 'virtio_net|eth0|virtio-net' "$glog" | cut -c1-120)"
    else
        NET_UNPROVEN=1
        log_warn "guest console has no virtio_net/eth0 line: virtio-net probe NOT verified; only lkvm accepting -n mode=user and the guest booting were checked"
    fi
    if grep -Eqi 'unknown network|invalid network|failed to (create|open).*(tap|net)' "$glog"; then
        note_fail "lkvm rejected the network option: $(grep -Eim 1 'unknown network|invalid network|failed to' "$glog" | cut -c1-140)"
    fi
fi
end_guest "$g" "$KT_PID" "$glog" || true

if [ -n "$KMARK" ]; then
    if kvmtool_kernel_faults "$KMARK" "$RESULT_DIR"; then
        note_fail "KVM fault in the kernel log during the run: ${KT_FAULT_FIRST:-see $RESULT_DIR/kvm-faults.log}"
    fi
fi
if [ "$FAILS" -gt 0 ]; then
    test_result_finish FAIL "$FAILS check(s) failed, first: $FIRST_FAIL"
fi
if [ "${NET_UNPROVEN:-0}" -eq 1 ]; then
    test_result_finish PASS "virtio-blk capacity and ordering and unattached-disk isolation verified; lkvm accepted -n mode=user and the guest booted, but the virtio-net probe was NOT verified (no virtio_net/eth0 console line)"
fi
test_result_finish PASS "virtio-blk capacity and ordering, unattached-disk isolation and virtio-net user mode probe were verified in guests"
