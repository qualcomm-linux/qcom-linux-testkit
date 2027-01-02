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

TESTNAME="KVM_Libvirt_Domain_Suspend_Resume_Validation"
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
FREEZE_SEC="${FREEZE_SEC:-3}"
FROZEN_MAX_TICKS="${FROZEN_MAX_TICKS:-1}"
MIN_RUN_TICKS="${MIN_RUN_TICKS:-1}"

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
  --freeze-sec N          sampling window for vCPU CPU time (default $FREEZE_SEC)
  --frozen-max-ticks N    ticks a paused domain may add (default $FROZEN_MAX_TICKS)
  --min-run-ticks N       ticks a running guest must add (default $MIN_RUN_TICKS)
  -h, --help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --freeze-sec)
            if [ $# -lt 2 ] || ! lv_min_uint "$2" 1; then
                usage
                test_result_finish FAIL "--freeze-sec needs a numeric value >= 1"
            fi
            FREEZE_SEC="$2"
            shift 2
            ;;
        --frozen-max-ticks)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--frozen-max-ticks needs a numeric value >= 0"
            fi
            FROZEN_MAX_TICKS="$2"
            shift 2
            ;;
        --min-run-ticks)
            if [ $# -lt 2 ] || ! lv_min_uint "$2" 1; then
                usage
                test_result_finish FAIL "--min-run-ticks needs a numeric value >= 1"
            fi
            MIN_RUN_TICKS="$2"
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

DOM=$(lv_new_name susp)
if ! lvs_start_domain "$DOM" "$GUEST_VCPUS" "$RESULT_DIR" 2>"$RESULT_DIR/start.err"; then
    test_result_finish FAIL "guest did not reach a stable running state: $(cat "$RESULT_DIR/start.err")"
fi
PID=$(lvs_qemu_pid "$DOM") || test_result_finish FAIL "domain $DOM is running but its qemu pid was not found (pid file or guest= command line)"
CLK=$(lvs_clk_tck)
lvs_vcpu_ticks "$PID" >/dev/null
log_info "domain=$DOM qemu pid=$PID vcpus=$GUEST_VCPUS vcpu threads=$LVS_VCPU_N CLK_TCK=$CLK freeze window=${FREEZE_SEC}s frozen max=${FROZEN_MAX_TICKS} ticks min running=${MIN_RUN_TICKS} ticks"
if [ "$LVS_VCPU_N" -lt 1 ]; then
    lvs_vcpu_comms "$PID" | head -n 8
    find "$LVS_PROC/$PID/task" -maxdepth 1 | head -n 20
    test_result_finish FAIL "qemu $PID has no 'CPU n/KVM' threads (debug-threads off or vCPU threads missing)"
fi

# Case 1: running baseline, tells whether the guest burns CPU at all
if lvs_window_delta "$PID" "$FREEZE_SEC"; then
    RUN_TICKS=$((LVS_DU + LVS_DS))
    log_info "running baseline: utime +$LVS_DU stime +$LVS_DS ticks over ${FREEZE_SEC}s on $LVS_DN vCPU thread(s)"
    ACTIVE=0
    if [ "$RUN_TICKS" -ge "$MIN_RUN_TICKS" ]; then
        ACTIVE=1
        test_result_record PASS "running guest accumulates vCPU CPU time (+$RUN_TICKS ticks in ${FREEZE_SEC}s)"
    else
        test_result_record SKIP "guest is idle (+$RUN_TICKS ticks < $MIN_RUN_TICKS): frozen-time and resumed-accumulation checks have no baseline; use a spinning guest kernel (--kernel) to enable them"
    fi
else
    test_result_finish FAIL "vCPU threads of qemu $PID vanished during the baseline window while the domain is $(lv_state "$DOM")"
fi

# Case 2: suspend -> paused, same qemu process
if lv_step suspend lv_virsh suspend "$DOM" && lv_wait_state "$DOM" paused "$RUNNING_TIMEOUT"; then
    reason=$(lv_virsh domstate --reason "$DOM" 2>/dev/null | sed -n '1p')
    info_state=$(lv_field "$DOM" State)
    pid2=$(lvs_qemu_pid "$DOM")
    log_info "after suspend: domstate --reason='$reason' dominfo State='$info_state' qemu pid=$pid2"
    if [ "$info_state" = paused ] && [ "$pid2" = "$PID" ]; then
        test_result_record PASS "suspend -> paused ($reason), dominfo paused, qemu process kept"
    else
        test_result_record FAIL "suspend state mismatch: domstate paused, dominfo='$info_state', qemu pid $pid2 (was $PID)"
    fi
else
    test_result_record FAIL "virsh suspend failed or domain not paused within ${RUNNING_TIMEOUT}s: rc=$LV_RC state=$(lv_state "$DOM") $(head -n 1 "$RESULT_DIR/suspend.log")"
fi

# Case 3: vCPU time frozen while paused
sleep 1
if lvs_window_delta "$PID" "$FREEZE_SEC"; then
    PAUSE_TICKS=$((LVS_DU + LVS_DS))
    log_info "paused window: utime +$LVS_DU stime +$LVS_DS ticks over ${FREEZE_SEC}s, vcpu threads $LVS_DN (expected $GUEST_VCPUS)"
    if [ "$LVS_DN" -ne "$GUEST_VCPUS" ]; then
        test_result_record FAIL "vCPU thread count changed while paused: $LVS_DN (expected $GUEST_VCPUS)"
    elif [ "$ACTIVE" -ne 1 ]; then
        test_result_record SKIP "frozen-time not provable: guest was idle before the suspend"
    elif [ "$PAUSE_TICKS" -le "$FROZEN_MAX_TICKS" ]; then
        test_result_record PASS "paused vCPU time frozen: +$PAUSE_TICKS ticks (limit $FROZEN_MAX_TICKS) against +$RUN_TICKS when running"
    else
        test_result_record FAIL "paused domain still accumulates vCPU time: +$PAUSE_TICKS ticks in ${FREEZE_SEC}s (limit $FROZEN_MAX_TICKS, running baseline +$RUN_TICKS)"
    fi
else
    test_result_record FAIL "vCPU threads of qemu $PID vanished while the domain is paused (state=$(lv_state "$DOM"))"
fi

# Case 4: a paused domain is listed as paused
ls_state=$(lvs_list_state "$DOM")
if [ "$ls_state" = paused ]; then
    test_result_record PASS "virsh list shows $DOM as paused"
else
    test_result_record FAIL "virsh list state of paused $DOM is '$ls_state' (expected paused)"
fi

# Case 5: a second suspend must not change the state
lv_step suspend_again lv_virsh suspend "$DOM"
st=$(lv_state "$DOM")
if [ "$st" = paused ]; then
    test_result_record PASS "second suspend (rc=$LV_RC) left the domain paused"
else
    test_result_record FAIL "second suspend (rc=$LV_RC) changed the state to '$st'"
fi

# Case 6: resume -> running, vCPU time accumulates again
if lv_step resume lv_virsh resume "$DOM" && lv_wait_state "$DOM" running "$RUNNING_TIMEOUT"; then
    reason=$(lv_virsh domstate --reason "$DOM" 2>/dev/null | sed -n '1p')
    log_info "after resume: domstate --reason='$reason'"
    if lvs_window_delta "$PID" "$FREEZE_SEC"; then
        RES_TICKS=$((LVS_DU + LVS_DS))
        log_info "resumed window: utime +$LVS_DU stime +$LVS_DS ticks over ${FREEZE_SEC}s, vcpu threads $LVS_DN"
        if [ "$LVS_DN" -ne "$GUEST_VCPUS" ]; then
            test_result_record FAIL "vCPU thread count after resume is $LVS_DN (expected $GUEST_VCPUS)"
        elif [ "$ACTIVE" -ne 1 ]; then
            test_result_record SKIP "resumed accumulation not provable: guest was idle before the suspend"
        elif [ "$RES_TICKS" -ge "$MIN_RUN_TICKS" ]; then
            test_result_record PASS "resume -> running ($reason), vCPU time accumulates again (+$RES_TICKS ticks)"
        else
            test_result_record FAIL "resumed domain does not accumulate vCPU time: +$RES_TICKS ticks (needs $MIN_RUN_TICKS, baseline was +$RUN_TICKS)"
        fi
    else
        test_result_record FAIL "vCPU threads of qemu $PID vanished after resume (state=$(lv_state "$DOM"))"
    fi
else
    test_result_record FAIL "virsh resume failed or domain not running within ${RUNNING_TIMEOUT}s: rc=$LV_RC state=$(lv_state "$DOM") $(head -n 1 "$RESULT_DIR/resume.log")"
fi

# Case 7: resume of a running domain must not change the state
lv_step resume_running lv_virsh resume "$DOM"
st=$(lv_state "$DOM")
if [ "$st" = running ]; then
    test_result_record PASS "resume of a running domain (rc=$LV_RC) left it running"
else
    test_result_record FAIL "resume of a running domain (rc=$LV_RC) changed the state to '$st'"
fi

# Case 8: destroy of a paused domain reaches shut off and ends the qemu process
lv_step suspend_for_destroy lv_virsh suspend "$DOM"
if lv_wait_state "$DOM" paused "$RUNNING_TIMEOUT" &&
   lv_step destroy_paused lv_virsh destroy "$DOM" && lv_wait_state "$DOM" "shut off" "$RUNNING_TIMEOUT"; then
    w=0
    while [ "$w" -lt 10 ] && [ -d "$LVS_PROC/$PID" ]; do
        sleep 1
        w=$((w + 1))
    done
    if [ -d "$LVS_PROC/$PID" ] && grep -q qemu "$LVS_PROC/$PID/comm" 2>/dev/null; then
        test_result_record FAIL "qemu pid $PID still alive 10s after destroy of the paused domain"
    else
        test_result_record PASS "destroy of a paused domain -> shut off, qemu pid $PID gone"
    fi
else
    test_result_record FAIL "paused domain could not be destroyed: rc=$LV_RC state=$(lv_state "$DOM") $(head -n 1 "$RESULT_DIR/destroy_paused.log" 2>/dev/null)"
fi

lv_record_dmesg "$RESULT_DIR"
test_result_finish
