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

TESTNAME="KVM_Libvirt_Domain_Lifecycle_Stability"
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
ITERATIONS="${ITERATIONS:-5}"
DURATION="${DURATION:-0}"
FD_SLACK="${FD_SLACK:-16}"
THREAD_SLACK="${THREAD_SLACK:-16}"
MEM_LEAK_KB="${MEM_LEAK_KB:-0}"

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
  --iterations N           lifecycle cycles (default $ITERATIONS)
  --duration N             seconds; when above 0 replaces --iterations (default $DURATION)
  --fd-slack N             allowed daemon fd growth after warm-up (default $FD_SLACK)
  --thread-slack N         allowed daemon thread growth (default $THREAD_SLACK)
  --mem-leak-kb N          MemAvailable drop limit in kB, 0 = report only (default $MEM_LEAK_KB)
  -h, --help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --iterations)
            if [ $# -lt 2 ] || ! lv_min_uint "$2" 1; then
                usage
                test_result_finish FAIL "--iterations needs a number >= 1"
            fi
            ITERATIONS="$2"
            shift 2
            ;;
        --duration)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--duration needs a numeric value"
            fi
            DURATION="$2"
            shift 2
            ;;
        --fd-slack)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--fd-slack needs a numeric value"
            fi
            FD_SLACK="$2"
            shift 2
            ;;
        --thread-slack)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--thread-slack needs a numeric value"
            fi
            THREAD_SLACK="$2"
            shift 2
            ;;
        --mem-leak-kb)
            if [ $# -lt 2 ] || ! lv_is_uint "$2"; then
                usage
                test_result_finish FAIL "--mem-leak-kb needs a numeric value"
            fi
            MEM_LEAK_KB="$2"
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

if ! lv_is_uint "$ITERATIONS" || ! lv_is_uint "$DURATION" || { [ "$DURATION" -eq 0 ] && [ "$ITERATIONS" -lt 1 ]; }; then
    usage
    test_result_finish FAIL "ITERATIONS must be >= 1 when DURATION is 0 (iterations=$ITERATIONS duration=$DURATION)"
fi

RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "cannot create evidence directory under $PWD/results"
# shellcheck disable=SC2034 # Consumed by lib_libvirt.sh.
LV_EVID="$RESULT_DIR"
log_info "== $TESTNAME start: kernel=$(uname -r) arch=$(uname -m) evidence=$RESULT_DIR"
lv_gate
lv_dmesg_mark

DOM=$(lv_new_name stab)
lv_track "$DOM"
DPID=$(pgrep -x libvirtd 2>/dev/null | sed -n '1p')
if [ -z "$DPID" ]; then
    DPID=$(pgrep -x virtqemud 2>/dev/null | sed -n '1p')
fi
log_info "libvirt daemon pid='${DPID:-none}' iterations=$ITERATIONS duration=${DURATION}s fd_slack=$FD_SLACK thread_slack=$THREAD_SLACK mem_leak_kb=$MEM_LEAK_KB (0 = report only)"

fds() { find "/proc/$DPID/fd" -type l 2>/dev/null | wc -l | tr -d '[:space:]'; }
thr() { awk '/^Threads:/ {print $2}' "/proc/$DPID/status" 2>/dev/null; }
memav() { awk '/^MemAvailable:/ {print $2}' /proc/meminfo; }

# one_cycle: full lifecycle of the same domain name; sets CYCLE_ERR on failure.
one_cycle() {
    CYCLE_ERR=""
    uu=$(lv_uuid)
    lv_write_xml "$RESULT_DIR/$DOM.xml" "$DOM" "$uu"
    if ! lv_virsh define "$RESULT_DIR/$DOM.xml" >"$RESULT_DIR/cycle.log" 2>&1; then
        CYCLE_ERR="define failed: $(head -n 1 "$RESULT_DIR/cycle.log")"
        return 1
    fi
    if [ "$(lv_virsh domuuid "$DOM" 2>/dev/null | tr -d '[:space:]')" != "$uu" ]; then
        CYCLE_ERR="domuuid differs from XML uuid $uu"
        return 1
    fi
    if ! lv_virsh start "$DOM" >"$RESULT_DIR/cycle.log" 2>&1 || ! lv_wait_state "$DOM" running "$RUNNING_TIMEOUT"; then
        CYCLE_ERR="start/running failed: state=$(lv_state "$DOM") $(head -n 1 "$RESULT_DIR/cycle.log")"
        return 1
    fi
    sleep "$HOLD_SEC"
    if [ "$(lv_state "$DOM")" != running ]; then
        CYCLE_ERR="guest left running within ${HOLD_SEC}s: state=$(lv_state "$DOM")"
        return 1
    fi
    if ! lv_virsh autostart "$DOM" >/dev/null 2>&1 || [ "$(lv_field "$DOM" Autostart)" != enable ]; then
        CYCLE_ERR="autostart enable not reflected in dominfo"
        return 1
    fi
    if ! lv_virsh autostart --disable "$DOM" >/dev/null 2>&1 || [ "$(lv_field "$DOM" Autostart)" != disable ]; then
        CYCLE_ERR="autostart disable not reflected in dominfo"
        return 1
    fi
    if ! lv_virsh destroy "$DOM" >/dev/null 2>&1 || ! lv_wait_state "$DOM" "shut off" "$RUNNING_TIMEOUT"; then
        CYCLE_ERR="destroy did not reach shut off: state=$(lv_state "$DOM")"
        return 1
    fi
    if ! lv_virsh undefine "$DOM" >/dev/null 2>&1 || lv_exists "$DOM"; then
        CYCLE_ERR="undefine left the domain defined"
        return 1
    fi
    return 0
}

printf 'iter\tms\tfds\tthreads\tmemavail_kb\tresult\n' >"$RESULT_DIR/stability.tsv"
echo "iter  ms      fds  threads  memavail_kb  result"
START_MS=$(lv_now_ms)
iter=0
BASE_FD=""
BASE_THR=""
BASE_MEM=""
BASE_PID="$DPID"
FAIL_ITER=""
while :; do
    iter=$((iter + 1))
    now=$(lv_now_ms)
    if [ "$DURATION" -gt 0 ]; then
        if [ "$iter" -gt 1 ] && [ $((now - START_MS)) -ge $((DURATION * 1000)) ]; then
            break
        fi
    elif [ "$iter" -gt "$ITERATIONS" ]; then
        break
    fi
    t0=$(lv_now_ms)
    if one_cycle; then
        res=ok
    else
        res="FAIL"
    fi
    t1=$(lv_now_ms)
    if [ -n "$DPID" ]; then
        f=$(fds)
        t=$(thr)
    else
        f=na
        t=na
    fi
    m=$(memav)
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$iter" "$((t1 - t0))" "$f" "$t" "$m" "$res" >>"$RESULT_DIR/stability.tsv"
    printf '%-5s %-7s %-4s %-8s %-12s %s\n' "$iter" "$((t1 - t0))" "$f" "$t" "$m" "$res"
    if [ "$res" = FAIL ]; then
        FAIL_ITER="$iter"
        test_result_record FAIL "iteration $iter lifecycle failed: $CYCLE_ERR"
        break
    fi
    if [ "$iter" -eq 1 ]; then
        # The first cycle is the warm-up that opens drivers and caches.
        BASE_FD="$f"
        BASE_THR="$t"
        BASE_MEM="$m"
        log_info "baseline after warm-up cycle: fds=$f threads=$t memavail_kb=$m"
    fi
done
LAST_FD="$f"
LAST_THR="$t"
LAST_MEM="$m"
CYCLES_DONE=$((iter - 1))
if [ "$CYCLES_DONE" -lt 1 ] && [ -z "$FAIL_ITER" ]; then
    FAIL_ITER=0
    test_result_record FAIL "no lifecycle cycle ran (iterations=$ITERATIONS duration=${DURATION}s)"
fi
log_info "completed cycles=$CYCLES_DONE first_failing_iteration=${FAIL_ITER:-none}"

if [ -z "$FAIL_ITER" ]; then
    test_result_record PASS "$CYCLES_DONE lifecycle cycles (define, start, running, autostart on/off, destroy, undefine) all verified"
fi

if [ -n "$DPID" ] && [ -z "$FAIL_ITER" ]; then
    NOW_PID=$(pgrep -x libvirtd 2>/dev/null | sed -n '1p')
    if [ -z "$NOW_PID" ]; then
        NOW_PID=$(pgrep -x virtqemud 2>/dev/null | sed -n '1p')
    fi
    if [ "$NOW_PID" = "$BASE_PID" ]; then
        test_result_record PASS "libvirt daemon pid $BASE_PID unchanged (no crash or restart)"
    else
        test_result_record FAIL "libvirt daemon pid changed from $BASE_PID to '${NOW_PID:-gone}' during the run"
    fi
    if [ "$LAST_FD" -le $((BASE_FD + FD_SLACK)) ]; then
        test_result_record PASS "daemon open fds $BASE_FD -> $LAST_FD within slack $FD_SLACK"
    else
        test_result_record FAIL "daemon open fds grew $BASE_FD -> $LAST_FD over $CYCLES_DONE cycles (slack $FD_SLACK)"
    fi
    if [ "$LAST_THR" -le $((BASE_THR + THREAD_SLACK)) ]; then
        test_result_record PASS "daemon threads $BASE_THR -> $LAST_THR within slack $THREAD_SLACK"
    else
        test_result_record FAIL "daemon threads grew $BASE_THR -> $LAST_THR over $CYCLES_DONE cycles (slack $THREAD_SLACK)"
    fi
elif [ -z "$DPID" ]; then
    test_result_record SKIP "libvirt daemon process not found locally, fd and thread health not measured"
fi

if [ -z "$FAIL_ITER" ]; then
    drop=$((BASE_MEM - LAST_MEM))
    log_info "MemAvailable change after warm-up: ${drop} kB drop (system-wide, reported only unless --mem-leak-kb is set)"
    if [ "$MEM_LEAK_KB" -gt 0 ] && [ "$drop" -gt "$MEM_LEAK_KB" ]; then
        test_result_record FAIL "MemAvailable dropped ${drop} kB over $CYCLES_DONE cycles, limit ${MEM_LEAK_KB} kB"
    fi
fi

stray=$(pgrep -f "guest=$DOM" 2>/dev/null | wc -l | tr -d '[:space:]')
if [ "$stray" -eq 0 ] && ! lv_exists "$DOM"; then
    test_result_record PASS "no leftover domain or qemu process for $DOM"
else
    test_result_record FAIL "leftover after the run: qemu processes=$stray defined=$(lv_exists "$DOM" && echo yes || echo no)"
fi

lv_dmesg_check "$RESULT_DIR/dmesg"
dm_rc=$?
if [ "$dm_rc" -eq 0 ]; then
    test_result_record PASS "no KVM/vGIC/EL2 faults in kernel log lines added during the run"
elif [ "$dm_rc" -eq 1 ]; then
    test_result_record FAIL "KVM/vGIC/EL2 fault lines in dmesg, see $RESULT_DIR/dmesg/dmesg_faults.log"
else
    test_result_record SKIP "kernel log unreadable, KVM fault scan not performed"
fi
test_result_finish
