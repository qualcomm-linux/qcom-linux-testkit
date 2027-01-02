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

TESTNAME="KVM_Libvirt_Domain_Suspend_Resume_Stability"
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
ITERATIONS="${ITERATIONS:-10}"
DURATION="${DURATION:-0}"
PAUSE_SEC="${PAUSE_SEC:-1}"
FROZEN_MAX_TICKS="${FROZEN_MAX_TICKS:-1}"
FD_SLACK="${FD_SLACK:-8}"
THREAD_SLACK="${THREAD_SLACK:-8}"
RSS_LEAK_KB="${RSS_LEAK_KB:-0}"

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
  --iterations N          suspend/resume cycles (default $ITERATIONS)
  --duration N            run for this many seconds instead (0 = use iterations) (default $DURATION)
  --pause-sec N           paused hold with a vCPU time check (0 = none) (default $PAUSE_SEC)
  --frozen-max-ticks N    ticks a paused domain may add (default $FROZEN_MAX_TICKS)
  --fd-slack N            qemu fd growth allowed after the first cycle (default $FD_SLACK)
  --thread-slack N        qemu thread growth allowed after the first cycle (default $THREAD_SLACK)
  --rss-leak-kb N         goal for qemu VmRSS growth in kB (0 = report only) (default $RSS_LEAK_KB)
  -h, --help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --iterations)
            if [ $# -lt 2 ] || ! lv_min_uint "$2" 1; then
                usage
                test_result_finish FAIL "--iterations needs a numeric value >= 1"
            fi
            ITERATIONS="$2"
            shift 2
            ;;
        --duration)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--duration needs a numeric value >= 0"
            fi
            DURATION="$2"
            shift 2
            ;;
        --pause-sec)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--pause-sec needs a numeric value >= 0"
            fi
            PAUSE_SEC="$2"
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
        --fd-slack)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--fd-slack needs a numeric value >= 0"
            fi
            FD_SLACK="$2"
            shift 2
            ;;
        --thread-slack)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--thread-slack needs a numeric value >= 0"
            fi
            THREAD_SLACK="$2"
            shift 2
            ;;
        --rss-leak-kb)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--rss-leak-kb needs a numeric value >= 0"
            fi
            RSS_LEAK_KB="$2"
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

if ! lv_is_uint "$ITERATIONS" || ! lv_is_uint "$DURATION" || { [ "$DURATION" -eq 0 ] && [ "$ITERATIONS" -lt 1 ]; }; then
    test_result_finish FAIL "ITERATIONS must be >= 1 when DURATION is 0 (iterations=$ITERATIONS duration=$DURATION)"
fi
DOM=$(lv_new_name sstab)
if ! lvs_start_domain "$DOM" "$GUEST_VCPUS" "$RESULT_DIR" 2>"$RESULT_DIR/start.err"; then
    test_result_finish FAIL "guest did not reach a stable running state: $(cat "$RESULT_DIR/start.err")"
fi
PID=$(lvs_qemu_pid "$DOM") || test_result_finish FAIL "qemu pid of running $DOM not found"
fds() { find "$LVS_PROC/$PID/fd" -type l 2>/dev/null | wc -l | tr -d '[:space:]'; }
thr() { awk '/^Threads:/ {print $2}' "$LVS_PROC/$PID/status" 2>/dev/null; }
rss() { awk '/^VmRSS:/ {print $2}' "$LVS_PROC/$PID/status" 2>/dev/null; }
memav() { awk '/^MemAvailable:/ {print $2}' /proc/meminfo; }
lvs_vcpu_ticks "$PID" >/dev/null
if [ "$PAUSE_SEC" -gt 0 ]; then
    if lvs_window_delta "$PID" "$PAUSE_SEC" && [ $((LVS_DU + LVS_DS)) -ge 1 ]; then
        log_info "guest burns CPU (+$((LVS_DU + LVS_DS)) ticks in ${PAUSE_SEC}s): paused-time check enabled"
    else
        test_result_record SKIP "guest is idle: the paused vCPU time check has no baseline and is disabled (use a spinning guest kernel via --kernel)"
        PAUSE_SEC=0
    fi
fi
log_info "domain=$DOM qemu pid=$PID vcpus=$GUEST_VCPUS vcpu threads=$LVS_VCPU_N iterations=$ITERATIONS duration=${DURATION}s pause hold=${PAUSE_SEC}s frozen max=$FROZEN_MAX_TICKS ticks fd_slack=$FD_SLACK thread_slack=$THREAD_SLACK rss_leak_kb=$RSS_LEAK_KB (0 = report only)"

: >"$RESULT_DIR/lat.txt"
SUSP_LAT="$RESULT_DIR/susp_ms.txt"
RES_LAT="$RESULT_DIR/res_ms.txt"
: >"$SUSP_LAT"
: >"$RES_LAT"
FD0=""
TH0=""
RSS0=""
MEM0=""
START_S=$(get_monotonic_seconds)
FROZEN_CHECKED=0
ITER=0
FAILED=""
if [ "$DURATION" -gt 0 ]; then
    it_bound="for ${DURATION}s"
else
    it_bound="x$ITERATIONS"
fi
lv_cmd_line "iteration suspend $it_bound" suspend "$DOM"
lv_cmd_line "iteration resume $it_bound" resume "$DOM"
log_info "iter | suspend_ms | resume_ms | paused_ticks | fds | threads | rss_kB | MemAvailable_kB"
while :; do
    ITER=$((ITER + 1))
    if [ "$DURATION" -gt 0 ]; then
        [ $(($(get_monotonic_seconds) - START_S)) -lt "$DURATION" ] || break
    else
        [ "$ITER" -le "$ITERATIONS" ] || break
    fi
    t0=$(lv_now_ms)
    if ! lv_try "$RESULT_DIR/it_susp.log" suspend "$DOM"; then
        FAILED="iteration $ITER: virsh suspend $LV_ERR, state=$(lv_state "$DOM")"
        break
    fi
    if ! lv_wait_state "$DOM" paused "$RUNNING_TIMEOUT"; then
        FAILED="iteration $ITER: suspend accepted but not paused within ${RUNNING_TIMEOUT}s: state=$(lv_state "$DOM")"
        break
    fi
    t1=$(lv_now_ms)
    if [ "$(lvs_list_state "$DOM")" != paused ]; then
        FAILED="iteration $ITER: virsh list does not show $DOM as paused: '$(lvs_list_state "$DOM")'"
        break
    fi
    ptk="-"
    if [ "$PAUSE_SEC" -gt 0 ]; then
        sleep 1
        if lvs_window_delta "$PID" "$PAUSE_SEC"; then
            ptk=$((LVS_DU + LVS_DS))
            if [ "$LVS_DN" -ne "$GUEST_VCPUS" ]; then
                FAILED="iteration $ITER: $LVS_DN vCPU threads while paused (expected $GUEST_VCPUS)"
                break
            fi
            if [ "$ptk" -gt "$FROZEN_MAX_TICKS" ]; then
                FAILED="iteration $ITER: paused domain accumulated +$ptk vCPU ticks in ${PAUSE_SEC}s (limit $FROZEN_MAX_TICKS)"
                break
            fi
            FROZEN_CHECKED=$((FROZEN_CHECKED + 1))
        else
            FAILED="iteration $ITER: vCPU threads of qemu $PID vanished while paused"
            break
        fi
    fi
    t2=$(lv_now_ms)
    if ! lv_try "$RESULT_DIR/it_res.log" resume "$DOM"; then
        FAILED="iteration $ITER: virsh resume $LV_ERR, state=$(lv_state "$DOM")"
        break
    fi
    if ! lv_wait_state "$DOM" running "$RUNNING_TIMEOUT"; then
        FAILED="iteration $ITER: resume accepted but not running within ${RUNNING_TIMEOUT}s: state=$(lv_state "$DOM")"
        break
    fi
    t3=$(lv_now_ms)
    echo "$((t1 - t0))" >>"$SUSP_LAT"
    echo "$((t3 - t2))" >>"$RES_LAT"
    pid_now=$(lvs_qemu_pid "$DOM")
    if [ "$pid_now" != "$PID" ]; then
        FAILED="iteration $ITER: qemu pid changed from $PID to '$pid_now' (guest restarted?)"
        break
    fi
    cnt=$(lvs_vcpu_comms "$PID" | wc -l | tr -d '[:space:]')
    if [ "$cnt" -ne "$GUEST_VCPUS" ] || [ "$(lv_state "$DOM")" != running ]; then
        FAILED="iteration $ITER: after resume state=$(lv_state "$DOM") vcpu threads=$cnt (expected running, $GUEST_VCPUS)"
        break
    fi
    f=$(fds)
    t=$(thr)
    r=$(rss)
    m=$(memav)
    if [ -z "$FD0" ]; then
        FD0=$f
        TH0=$t
        RSS0=$r
        MEM0=$m
    fi
    log_info "$ITER | $((t1 - t0)) | $((t3 - t2)) | $ptk | $f | $t | $r | $m"
    if lv_is_uint "$f" && lv_is_uint "$FD0" && [ "$f" -gt $((FD0 + FD_SLACK)) ]; then
        FAILED="iteration $ITER: qemu fds grew from $FD0 to $f (slack $FD_SLACK)"
        break
    fi
    if lv_is_uint "$t" && lv_is_uint "$TH0" && [ "$t" -gt $((TH0 + THREAD_SLACK)) ]; then
        FAILED="iteration $ITER: qemu threads grew from $TH0 to $t (slack $THREAD_SLACK)"
        break
    fi
done
DONE=$((ITER - 1))
if [ -n "$FAILED" ]; then
    DONE=$((ITER - 1))
    test_result_record FAIL "$FAILED"
else
    test_result_record PASS "$DONE suspend/resume cycles: every state, list view, qemu pid and vCPU thread count correct"
fi
if [ "$FROZEN_CHECKED" -gt 0 ]; then
    test_result_record PASS "paused vCPU time stayed within $FROZEN_MAX_TICKS ticks in $FROZEN_CHECKED paused window(s) "
fi
if [ "$DONE" -ge 1 ]; then
    read -r sn smed smin smax <<EOT
$(lv_stats "$SUSP_LAT")
EOT
    read -r rn rmed rmin rmax <<EOT
$(lv_stats "$RES_LAT")
EOT
    log_info "suspend latency ms: n=$sn median=$smed min=$smin max=$smax"
    log_info "resume latency ms: n=$rn median=$rmed min=$rmin max=$rmax"
    rss1=$(rss)
    mem1=$(memav)
    if lv_is_uint "$rss1" && lv_is_uint "$RSS0"; then
        log_info "qemu VmRSS kB: first=$RSS0 last=$rss1 growth=$((rss1 - RSS0)); MemAvailable kB: first=$MEM0 last=$mem1"
        if [ "$RSS_LEAK_KB" -gt 0 ]; then
            if [ $((rss1 - RSS0)) -gt "$RSS_LEAK_KB" ]; then
                test_result_record FAIL "qemu VmRSS grew by $((rss1 - RSS0)) kB over $DONE cycles (goal $RSS_LEAK_KB kB)"
            else
                test_result_record PASS "qemu VmRSS growth $((rss1 - RSS0)) kB within goal $RSS_LEAK_KB kB"
            fi
        fi
    fi
fi
if [ "$(lv_state "$DOM")" = running ]; then
    test_result_record PASS "domain still running and responsive to virsh after the run"
else
    test_result_record FAIL "domain is not running at the end: state=$(lv_state "$DOM")"
fi
lv_record_dmesg "$RESULT_DIR"
test_result_finish
