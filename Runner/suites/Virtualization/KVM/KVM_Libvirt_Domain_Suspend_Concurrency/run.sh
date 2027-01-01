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

TESTNAME="KVM_Libvirt_Domain_Suspend_Concurrency"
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
DOMAINS="${DOMAINS:-3}"
ROUNDS="${ROUNDS:-5}"
FROZEN_MAX_TICKS="${FROZEN_MAX_TICKS:-1}"
BG_LOAD="${BG_LOAD:-1}"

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
  --domains N             guests started together (one pauser, the rest churn) (default $DOMAINS)
  --rounds N              suspend/resume cycles per churn worker (default $ROUNDS)
  --frozen-max-ticks N    ticks the paused guest may add (default $FROZEN_MAX_TICKS)
  --bg-load N             host busy-loop workers during the run (default $BG_LOAD)
  -h, --help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --domains)
            if [ $# -lt 2 ] || ! lv_min_uint "$2" 2; then
                usage
                test_result_finish FAIL "--domains needs a numeric value >= 2"
            fi
            DOMAINS="$2"
            shift 2
            ;;
        --rounds)
            if [ $# -lt 2 ] || ! lv_min_uint "$2" 1; then
                usage
                test_result_finish FAIL "--rounds needs a numeric value >= 1"
            fi
            ROUNDS="$2"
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
        --bg-load)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--bg-load needs a numeric value >= 0"
            fi
            BG_LOAD="$2"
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
MEM_AV_MB=$(awk '/^MemAvailable:/ {print int($2 / 1024)}' /proc/meminfo)
MAXD=$((MEM_AV_MB / (GUEST_MEM_MB * 2)))
if [ "$MAXD" -lt 2 ]; then
    test_result_finish SKIP "MemAvailable ${MEM_AV_MB} MiB leaves room for $MAXD guest(s) of ${GUEST_MEM_MB} MiB, two are needed"
fi
if [ "$DOMAINS" -gt "$MAXD" ]; then
    log_info "domain count capped from $DOMAINS to $MAXD by MemAvailable ${MEM_AV_MB} MiB"
    DOMAINS=$MAXD
fi
log_info "domains=$DOMAINS rounds=$ROUNDS guest mem=${GUEST_MEM_MB} MiB vcpus=$GUEST_VCPUS host CPUs=$HOST_CPUS bg load workers=$BG_LOAD"

# Domain 1 is the pauser: it is held paused for the whole concurrent phase.
# Domains 2..N churn suspend/resume concurrently, each in its own process.
i=1
NAMES=""
while [ "$i" -le "$DOMAINS" ]; do
    d=$(lv_new_name "c$i")
    if ! lvs_start_domain "$d" "$GUEST_VCPUS" "$RESULT_DIR" 2>"$RESULT_DIR/start_$i.err"; then
        test_result_record FAIL "domain $i ($d) did not reach a stable running state: $(cat "$RESULT_DIR/start_$i.err")"
        test_result_finish FAIL
    fi
    NAMES="$NAMES $d"
    i=$((i + 1))
done
PAUSER=$(echo "$NAMES" | awk '{print $1}')
CHURN=$(echo "$NAMES" | awk '{ $1 = ""; sub(/^ /, ""); print }')
log_info "pauser=$PAUSER churn domains=$CHURN"
PPID_Q=$(lvs_qemu_pid "$PAUSER")
lvs_vcpu_ticks "$PPID_Q" >/dev/null
log_info "pauser qemu pid=$PPID_Q vcpu threads=$LVS_VCPU_N"

if [ "$BG_LOAD" -gt 0 ]; then
    lv_start_load "$BG_LOAD"
fi

lvs_window_delta "$PPID_Q" 2 || test_result_finish FAIL "pauser vCPU threads vanished before the test"
ACTIVE=0
if [ $((LVS_DU + LVS_DS)) -ge 1 ]; then
    ACTIVE=1
else
    test_result_record SKIP "pauser guest is idle: its frozen-time isolation check has no baseline (use a spinning guest kernel)"
fi

lv_step pauser_suspend lv_virsh suspend "$PAUSER"
lv_wait_state "$PAUSER" paused "$RUNNING_TIMEOUT" || test_result_finish FAIL "pauser $PAUSER did not pause: rc=$LV_RC $(head -n 1 "$RESULT_DIR/pauser_suspend.log") state=$(lv_state "$PAUSER")"
sleep 1
lvs_vcpu_ticks "$PPID_Q" >"$RESULT_DIR/pauser_before.txt"
read -r pu0 ps0 _ <"$RESULT_DIR/pauser_before.txt"

# worker <index> <domain>: ROUNDS suspend/resume cycles, verified each time
worker() {
    wi=$1
    wd=$2
    wr=1
    while [ "$wr" -le "$ROUNDS" ]; do
        if ! lv_try "$RESULT_DIR/worker_${wi}_suspend.log" suspend "$wd"; then
            echo "FAIL worker $wi round $wr: virsh suspend $wd $LV_ERR, state=$(lv_state "$wd")" >"$RESULT_DIR/worker_$wi.res"
            return 1
        fi
        if ! lv_wait_state "$wd" paused "$RUNNING_TIMEOUT"; then
            echo "FAIL worker $wi round $wr: suspend of $wd accepted but not paused within ${RUNNING_TIMEOUT}s, state=$(lv_state "$wd")" >"$RESULT_DIR/worker_$wi.res"
            return 1
        fi
        if ! lv_try "$RESULT_DIR/worker_${wi}_resume.log" resume "$wd"; then
            echo "FAIL worker $wi round $wr: virsh resume $wd $LV_ERR, state=$(lv_state "$wd")" >"$RESULT_DIR/worker_$wi.res"
            return 1
        fi
        if ! lv_wait_state "$wd" running "$RUNNING_TIMEOUT"; then
            echo "FAIL worker $wi round $wr: resume of $wd accepted but not running within ${RUNNING_TIMEOUT}s, state=$(lv_state "$wd")" >"$RESULT_DIR/worker_$wi.res"
            return 1
        fi
        wr=$((wr + 1))
    done
    echo "PASS worker $wi: $ROUNDS cycles of $wd" >"$RESULT_DIR/worker_$wi.res"
    return 0
}

# A second client suspends the same domain at the same time as the first
dup_worker() {
    wd=$1
    lv_cmd_line "dup_suspend_$2" suspend "$wd"
    lv_virsh suspend "$wd" >"$RESULT_DIR/dup_$2.log" 2>&1
    echo "rc=$?" >>"$RESULT_DIR/dup_$2.log"
}

T0=$(get_monotonic_seconds)
WPIDS=""
w=0
for d in $CHURN; do
    w=$((w + 1))
    lv_cmd_line "worker_${w}_suspend x$ROUNDS" suspend "$d"
    lv_cmd_line "worker_${w}_resume x$ROUNDS" resume "$d"
    worker "$w" "$d" &
    WPIDS="$WPIDS $!"
done
SHARED=$(echo "$CHURN" | awk '{print $1}')
# wait for all workers, then hit one domain with two simultaneous suspends
for p in $WPIDS; do
    wait "$p" 2>/dev/null
done
T1=$(get_monotonic_seconds)
log_info "concurrent phase took $((T1 - T0))s"
for f in "$RESULT_DIR"/worker_*.res; do
    [ -r "$f" ] && sed 's/^/    | /' "$f"
done
bad=$(cat "$RESULT_DIR"/worker_*.res 2>/dev/null | grep -c '^FAIL')
good=$(cat "$RESULT_DIR"/worker_*.res 2>/dev/null | grep -c '^PASS')
if [ "$bad" -eq 0 ] && [ "$good" -eq "$w" ]; then
    test_result_record PASS "$w concurrent churn workers each completed $ROUNDS suspend/resume cycles on their own domain"
else
    test_result_record FAIL "churn workers: $good passed, $bad failed of $w: $(cat "$RESULT_DIR"/worker_*.res 2>/dev/null | grep '^FAIL' | head -n 3 | tr '\n' ';')"
fi

# isolation: the pauser stayed paused and frozen while the others churned
lvs_vcpu_ticks "$PPID_Q" >"$RESULT_DIR/pauser_after.txt"
read -r pu1 ps1 pn1 <"$RESULT_DIR/pauser_after.txt"
pd=$(( $(lvs_delta "$pu1" "$pu0") + $(lvs_delta "$ps1" "$ps0") ))
log_info "pauser state=$(lv_state "$PAUSER") vcpu ticks +$pd over the churn phase (limit $FROZEN_MAX_TICKS), vcpu threads $pn1"
if [ "$(lv_state "$PAUSER")" != paused ]; then
    test_result_record FAIL "pauser $PAUSER left the paused state during the churn of its siblings: '$(lv_state "$PAUSER")'"
elif [ "$ACTIVE" -ne 1 ]; then
    test_result_record SKIP "pauser frozen time not provable with an idle guest (still paused)"
elif [ "$pd" -gt "$FROZEN_MAX_TICKS" ]; then
    test_result_record FAIL "pauser vCPUs accumulated +$pd ticks while paused during sibling churn (limit $FROZEN_MAX_TICKS)"
else
    test_result_record PASS "pauser stayed paused and frozen (+$pd ticks) while $w siblings cycled"
fi

# every churn domain ends running
notrun=""
for d in $CHURN; do
    [ "$(lv_state "$d")" = running ] || notrun="$notrun $d=$(lv_state "$d")"
done
if [ -z "$notrun" ]; then
    test_result_record PASS "all churn domains end in running"
else
    test_result_record FAIL "churn domains not running at the end:$notrun"
fi

# two clients suspend the same domain at once, then resume it twice at once
dup_worker "$SHARED" 1 &
D1=$!
dup_worker "$SHARED" 2 &
D2=$!
wait "$D1" 2>/dev/null
wait "$D2" 2>/dev/null
lv_wait_state "$SHARED" paused "$RUNNING_TIMEOUT" || true
log_info "simultaneous suspend: $(tr '\n' ' ' <"$RESULT_DIR/dup_1.log") / $(tr '\n' ' ' <"$RESULT_DIR/dup_2.log")"
if [ "$(lv_state "$SHARED")" = paused ]; then
    test_result_record PASS "two simultaneous suspends of $SHARED end in paused"
else
    test_result_record FAIL "two simultaneous suspends of $SHARED left state '$(lv_state "$SHARED")'"
fi
lv_cmd_line "dup_resume_1 and dup_resume_2, at once" resume "$SHARED"
lv_try "$RESULT_DIR/dup_resume_1.log" resume "$SHARED" &
R1=$!
lv_try "$RESULT_DIR/dup_resume_2.log" resume "$SHARED" &
R2=$!
wait "$R1" 2>/dev/null
rr1=$?
wait "$R2" 2>/dev/null
rr2=$?
log_info "simultaneous resume: rc=$rr1 $(head -n 1 "$RESULT_DIR/dup_resume_1.log") / rc=$rr2 $(head -n 1 "$RESULT_DIR/dup_resume_2.log")"
if lv_wait_state "$SHARED" running "$RUNNING_TIMEOUT"; then
    test_result_record PASS "two simultaneous resumes of $SHARED end in running (rc $rr1/$rr2)"
else
    test_result_record FAIL "two simultaneous resumes of $SHARED left state '$(lv_state "$SHARED")' (rc $rr1/$rr2)"
fi

# the pauser resumes and accumulates again
lv_step pauser_resume lv_virsh resume "$PAUSER"
if lv_wait_state "$PAUSER" running "$RUNNING_TIMEOUT"; then
    if [ "$ACTIVE" -eq 1 ]; then
        if lvs_window_delta "$PPID_Q" 3 && [ $((LVS_DU + LVS_DS)) -ge 1 ]; then
            test_result_record PASS "pauser resumed after the churn and accumulates vCPU time (+$((LVS_DU + LVS_DS)) ticks)"
        else
            test_result_record FAIL "pauser resumed but its vCPU time does not advance (+$((LVS_DU + LVS_DS)) ticks in 3s)"
        fi
    else
        test_result_record PASS "pauser resumed to running"
    fi
else
    test_result_record FAIL "pauser did not resume: rc=$LV_RC $(head -n 1 "$RESULT_DIR/pauser_resume.log") state=$(lv_state "$PAUSER")"
fi

lv_stop_load
lv_record_dmesg "$RESULT_DIR"
test_result_finish
