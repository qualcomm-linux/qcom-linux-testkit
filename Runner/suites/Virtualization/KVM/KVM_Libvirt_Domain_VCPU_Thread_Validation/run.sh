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
. "$TOOLS/lib_libvirt.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_libvirt_state.sh"

TESTNAME="KVM_Libvirt_Domain_VCPU_Thread_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=lv_cleanup_all
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

GUEST_KERNEL="${GUEST_KERNEL:-}"
GUEST_ROOTFS="${GUEST_ROOTFS:-}"
GUEST_CMDLINE="${GUEST_CMDLINE:-}"
GUEST_MEM_MB="${GUEST_MEM_MB:-128}"
GUEST_VCPUS="${GUEST_VCPUS:-1}"
RUNNING_TIMEOUT="${RUNNING_TIMEOUT:-30}"
HOLD_SEC="${HOLD_SEC:-2}"
VCPU_LIST="${VCPU_LIST:-1 2}"

usage() {
    cat <<EOF
Usage: $0 [options]
  --uri URI               libvirt connection (default $LV_URI)
  --kernel FILE           guest kernel image (default: image search paths)
  --rootfs FILE           guest rootfs: cpio/initrd or raw disk image
  --cmdline STRING        guest kernel command line
  --mem-mb N              guest memory in MiB (default $GUEST_MEM_MB)
  --vcpus N               guest vCPUs (default $GUEST_VCPUS)
  --running-timeout SEC   wait for state transitions (default $RUNNING_TIMEOUT)
  --hold-sec SEC          time a started guest must stay running (default $HOLD_SEC)
  --vcpu-list STR         vCPU counts to test (default "$VCPU_LIST")
  -h, --help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --vcpu-list)
            if [ $# -lt 2 ]; then
                usage
                test_result_finish FAIL "--vcpu-list needs a value"
            fi
            VCPU_LIST="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            lv_common_opt "$@"
            lv_opt_rc=$?
            if [ "$lv_opt_rc" -eq 0 ]; then
                shift "$LV_SHIFT"
                continue
            fi
            if [ "$lv_opt_rc" -eq 2 ]; then
                usage
                test_result_finish FAIL "missing or invalid value for option $1"
            fi
            usage
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "cannot create evidence directory under $PWD/results"
# shellcheck disable=SC2034 # Consumed by lib_libvirt.sh.
LV_EVID="$RESULT_DIR"
# Seed the wall clock before the first step: LAVA boards boot at 1970 or at
# the image build date. Durations stay on the monotonic clock.
ensure_reasonable_clock || log_warn "system clock still looks invalid after ensure_reasonable_clock"
wait_for_time_sync || log_warn "time sync not confirmed, log timestamps use the seeded clock"
log_info "== $TESTNAME start: kernel=$(uname -r) arch=$(uname -m) evidence=$RESULT_DIR"
lv_gate
lv_dmesg_mark

HOST_CPUS=$(nproc 2>/dev/null)
lv_is_uint "$HOST_CPUS" || HOST_CPUS=1
log_info "vcpu counts to test: $VCPU_LIST (host CPUs $HOST_CPUS)"
TESTED=0
for n in $VCPU_LIST; do
    if ! lv_min_uint "$n" 1; then
        test_result_record FAIL "invalid vCPU count '$n' in --vcpu-list"
        continue
    fi
    if [ "$n" -gt "$HOST_CPUS" ]; then
        test_result_record SKIP "vcpus=$n exceeds the $HOST_CPUS host CPUs"
        continue
    fi
    DOM=$(lv_new_name "vc$n")
    if ! lvs_start_domain "$DOM" "$n" "$RESULT_DIR" 2>"$RESULT_DIR/start_$n.err"; then
        test_result_record FAIL "vcpus=$n: guest did not reach a stable running state: $(cat "$RESULT_DIR/start_$n.err")"
        lvs_kill_domain "$DOM"
        continue
    fi
    TESTED=$((TESTED + 1))
    PID=$(lvs_qemu_pid "$DOM")
    if [ -z "$PID" ]; then
        test_result_record FAIL "vcpus=$n: qemu pid of running $DOM not found"
        lvs_kill_domain "$DOM"
        continue
    fi
    lvs_vcpu_comms "$PID" | sort -k2 >"$RESULT_DIR/threads_$n.txt"
    cnt=$(wc -l <"$RESULT_DIR/threads_$n.txt" | tr -d '[:space:]')
    idx=$(sed 's/^[0-9]* CPU \([0-9]*\)\/KVM$/\1/' "$RESULT_DIR/threads_$n.txt" | sort -n | tr '\n' ' ')
    want=$(seq 0 $((n - 1)) | tr '\n' ' ')
    log_info "vcpus=$n qemu pid=$PID: $cnt vCPU thread(s), indexes '$idx' (expected '$want'), total tasks $(find "$LVS_PROC/$PID/task" -mindepth 1 -maxdepth 1 | wc -l | tr -d '[:space:]')"
    sed 's/^/    | /' "$RESULT_DIR/threads_$n.txt"

    # one host thread per vCPU, named CPU 0..n-1
    if [ "$cnt" -eq "$n" ] && [ "$idx" = "$want" ]; then
        test_result_record PASS "vcpus=$n: $cnt 'CPU k/KVM' threads with indexes $idx"
    else
        test_result_record FAIL "vcpus=$n: found $cnt vCPU threads with indexes '$idx', expected $n with '$want'"
    fi

    # independent cross-checks: libvirt views of the vCPU count
    di=$(lv_field "$DOM" "CPU(s)")
    vc=$(lv_virsh vcpucount "$DOM" --live --current 2>/dev/null | tr -d '[:space:]')
    vi=$(lv_virsh vcpuinfo "$DOM" 2>/dev/null | grep -c '^VCPU:')
    log_info "vcpus=$n libvirt: dominfo CPU(s)='$di' vcpucount --live --current='$vc' vcpuinfo VCPU lines=$vi"
    if [ "$di" = "$n" ] && [ "$vc" = "$n" ] && [ "$vi" -eq "$n" ]; then
        test_result_record PASS "vcpus=$n: dominfo, vcpucount and vcpuinfo agree with the host thread count"
    else
        test_result_record FAIL "vcpus=$n: libvirt disagrees: dominfo '$di' vcpucount '$vc' vcpuinfo '$vi'"
    fi

    # ps -T view of the same threads when ps supports it
    if ps -T -p "$PID" -o comm= >"$RESULT_DIR/ps_$n.txt" 2>/dev/null && [ -s "$RESULT_DIR/ps_$n.txt" ]; then
        pc=$(grep -c '^CPU [0-9]*/KVM' "$RESULT_DIR/ps_$n.txt")
        if [ "$pc" -eq "$n" ]; then
            test_result_record PASS "vcpus=$n: ps -T shows $pc vCPU threads"
        else
            test_result_record FAIL "vcpus=$n: ps -T shows $pc vCPU threads (/proc shows $cnt)"
        fi
    else
        log_info "vcpus=$n: ps -T not supported here, /proc/$PID/task is the only thread view"
    fi

    # thread set survives suspend/resume
    sr_fail=""
    if ! lv_step "suspend_$n" lv_virsh suspend "$DOM"; then
        sr_fail="virsh suspend rc=$LV_RC: $(head -n 1 "$RESULT_DIR/suspend_$n.log")"
    elif ! lv_wait_state "$DOM" paused "$RUNNING_TIMEOUT"; then
        sr_fail="not paused within ${RUNNING_TIMEOUT}s after suspend: state '$(lv_state "$DOM")'"
    fi
    if ! lv_step "resume_$n" lv_virsh resume "$DOM" && [ -z "$sr_fail" ]; then
        sr_fail="virsh resume rc=$LV_RC: $(head -n 1 "$RESULT_DIR/resume_$n.log")"
    fi
    if ! lv_wait_state "$DOM" running "$RUNNING_TIMEOUT" && [ -z "$sr_fail" ]; then
        sr_fail="not running within ${RUNNING_TIMEOUT}s after resume: state '$(lv_state "$DOM")'"
    fi
    cnt2=$(lvs_vcpu_comms "$PID" | sed 's/^[0-9]* //' | sort | tr '\n' ',')
    cnt1=$(sed 's/^[0-9]* //' "$RESULT_DIR/threads_$n.txt" | sort | tr '\n' ',')
    lvs_vcpu_comms "$PID" | sort -k2 | sed 's/ .*//' >"$RESULT_DIR/tids_after_$n.txt"
    sed 's/ .*//' "$RESULT_DIR/threads_$n.txt" >"$RESULT_DIR/tids_before_$n.txt"
    if [ -n "$sr_fail" ]; then
        test_result_record FAIL "vcpus=$n: vCPU thread check over suspend/resume not done: $sr_fail"
    elif [ "$cnt1" = "$cnt2" ] && cmp -s "$RESULT_DIR/tids_before_$n.txt" "$RESULT_DIR/tids_after_$n.txt"; then
        test_result_record PASS "vcpus=$n: same vCPU threads (tids and names) after suspend/resume"
    else
        test_result_record FAIL "vcpus=$n: vCPU threads changed over suspend/resume: before '$cnt1' after '$cnt2'"
    fi

    # destroy removes the threads with the process
    lvs_kill_domain "$DOM"
    if [ -d "$LVS_PROC/$PID" ] && grep -q qemu "$LVS_PROC/$PID/comm" 2>/dev/null; then
        test_result_record FAIL "vcpus=$n: qemu $PID and its vCPU threads still alive after destroy"
    else
        test_result_record PASS "vcpus=$n: qemu $PID and its vCPU threads are gone after destroy"
    fi
done
if [ "$TESTED" -eq 0 ]; then
    test_result_finish_skip_unless_failed "no vCPU count in '$VCPU_LIST' could be run on $HOST_CPUS host CPUs"
fi
lv_record_dmesg "$RESULT_DIR"
test_result_finish
