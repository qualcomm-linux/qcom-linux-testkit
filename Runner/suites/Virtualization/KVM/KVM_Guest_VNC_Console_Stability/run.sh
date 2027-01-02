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
. "$TOOLS/lib_libvirt.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kvm_vnc.sh"

TESTNAME="KVM_Guest_VNC_Console_Stability"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=kvnc_cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

GUEST_KERNEL="${GUEST_KERNEL:-}"
GUEST_ROOTFS="${GUEST_ROOTFS:-}"
GUEST_CMDLINE="${GUEST_CMDLINE:-}"
GUEST_MEM_MB="${GUEST_MEM_MB:-256}"
GUEST_VCPUS="${GUEST_VCPUS:-1}"
GUEST_BOOT_TIMEOUT="${GUEST_BOOT_TIMEOUT:-90}"
SHUTDOWN_TIMEOUT="${SHUTDOWN_TIMEOUT:-8}"
UPDATE_TIMEOUT="${UPDATE_TIMEOUT:-30}"
ITERATIONS="${ITERATIONS:-30}"
RESTARTS="${RESTARTS:-2}"
DURATION="${DURATION:-0}"
FD_SLACK="${FD_SLACK:-4}"
BUDGET="${BUDGET:-900}"

usage() {
    echo "Usage: $0 [options]"
    echo "Sustained VNC use of a KVM guest console: repeated sessions and guest restarts."
    echo "  --iterations N          client sessions per guest cycle (default $ITERATIONS)"
    echo "  --restarts N            guest cycles (default $RESTARTS)"
    echo "  --duration SEC          keep iterating for at least SEC (default $DURATION)"
    echo "  --fd-slack N            allowed qemu fd growth (default $FD_SLACK)"
    echo "  --budget SEC            run time budget: no new session or cycle starts after it (default $BUDGET)"
    kvnc_common_usage
    echo "  -h, --help"
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --iterations|--restarts|--duration|--fd-slack|--budget)
            [ $# -ge 2 ] || { usage; test_result_finish FAIL "missing value for option $1"; }
            case "$1" in
                --iterations) lv_min_uint "$2" 1 || { usage; test_result_finish FAIL "invalid value for $1: $2"; }; ITERATIONS="$2" ;;
                --restarts) lv_min_uint "$2" 1 || { usage; test_result_finish FAIL "invalid value for $1: $2"; }; RESTARTS="$2" ;;
                --duration) lv_is_uint "$2" || { usage; test_result_finish FAIL "invalid value for $1: $2"; }; DURATION="$2" ;;
                --fd-slack) lv_is_uint "$2" || { usage; test_result_finish FAIL "invalid value for $1: $2"; }; FD_SLACK="$2" ;;
                --budget) lv_min_uint "$2" 60 || { usage; test_result_finish FAIL "invalid value for $1: $2"; }; BUDGET="$2" ;;
            esac
            shift 2
            ;;
        *)
            kvnc_common_opt "$@"
            kvnc_opt_rc=$?
            if [ "$kvnc_opt_rc" -eq 0 ]; then
                shift "$KVNC_SHIFT"
                continue
            fi
            usage
            if [ "$kvnc_opt_rc" -eq 2 ]; then
                test_result_finish FAIL "missing or invalid value for option $1"
            fi
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

kvnc_client_init "$TOOLS"
log_info "== $TESTNAME start: kernel=$(uname -r) arch=$(uname -m)"
kvnc_gate_finish
# Seed the clock before the evidence directory is named after the time.
kvnc_clock_prepare
RESULT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") || test_result_finish FAIL "cannot create evidence directory under $PWD/results"
# shellcheck disable=SC2034 # Consumed by lib_kvm_vnc.sh.
KVNC_EVID="$RESULT_DIR"
log_info "evidence directory: $RESULT_DIR"
lv_dmesg_mark
if [ "$DURATION" -ge "$BUDGET" ]; then
    test_result_finish FAIL "invalid options: --duration $DURATION must be below --budget $BUDGET"
fi
log_info "plan: $RESTARTS guest cycles x $ITERATIONS sessions (duration ${DURATION}s), budget ${BUDGET}s (monotonic)"

T0=$(get_monotonic_seconds)
BUDGET_HIT=0
cycle=0
while :; do
    cycle=$((cycle + 1))
    log_info "== guest cycle $cycle of $RESTARTS"
    kvnc_start_or_finish "cycle$cycle"
    EARLY="$RESULT_DIR/c${cycle}_early.out"
    kvnc_rfb "$EARLY" fetch --port "$KVNC_PORT" --timeout 15
    LIT0=""
    if kvnc_fb_check "$EARLY"; then
        LIT0=$(kvnc_val "$EARLY" lit_pixels)
    else
        test_result_record FAIL "cycle $cycle: first session (guest paused) failed: $KVNC_FB_MSG $(kvnc_val "$EARLY" error)"
    fi
    kvnc_boot_or_finish
    if lv_is_uint "$LIT0"; then
        want=$((LIT0 + ${#KVNC_MARKER_LINE} * 8))
        kvnc_rfb "$RESULT_DIR/c${cycle}_shown.out" fetch --port "$KVNC_PORT" --timeout 15 --until-lit "$want" --wait "$UPDATE_TIMEOUT"
        if [ "$KVNC_RC" -eq 0 ]; then
            test_result_record PASS "cycle $cycle: the framebuffer shows the guest console output ($(kvnc_val "$RESULT_DIR/c${cycle}_shown.out" lit_pixels) >= $want non-background pixels, was $LIT0)"
        else
            test_result_record FAIL "cycle $cycle: the framebuffer did not show the guest console output within ${UPDATE_TIMEOUT}s: $(kvnc_val "$RESULT_DIR/c${cycle}_shown.out" error)"
        fi
    else
        test_result_record FAIL "cycle $cycle: guest output check not possible: the paused-guest session gave no non-background pixel count (lit_pixels='$LIT0')"
    fi
    FD0=$(kvnc_fd_count)
    RSS0=$(kvnc_rss_kb)
    MEM0=$(meminfo_kb MemAvailable)
    DIMS=""
    fails=0
    it=0
    log_info "cycle $cycle session command: python3 $KVNC_CLIENT fetch --port $KVNC_PORT --timeout 15"
    while :; do
        it=$((it + 1))
        f="$RESULT_DIR/c${cycle}_it$it.out"
        python3 "$KVNC_CLIENT" fetch --port "$KVNC_PORT" --timeout 15 >"$f" 2>&1
        KVNC_RC=$?
        dim="$(kvnc_val "$f" width)x$(kvnc_val "$f" height)"
        if [ -z "$DIMS" ]; then DIMS="$dim"; fi
        if ! kvnc_fb_check "$f" || [ "$dim" != "$DIMS" ]; then
            fails=$((fails + 1))
            sed -n '1,20p' "$f" | sed "s/^/    [c${cycle} it$it] /"
            test_result_record FAIL "cycle $cycle iteration $it failed: $KVNC_FB_MSG dims=$dim expected=$DIMS $(kvnc_val "$f" error)"
            break
        fi
        if ! kvnc_alive; then
            kvnc_serial_tail 10
            test_result_record FAIL "cycle $cycle iteration $it: qemu died"
            fails=$((fails + 1))
            break
        fi
        elapsed=$(($(get_monotonic_seconds) - T0))
        if [ "$elapsed" -ge "$BUDGET" ]; then
            BUDGET_HIT=1
            if [ "$it" -lt "$ITERATIONS" ]; then
                fails=$((fails + 1))
                test_result_record FAIL "cycle $cycle: run time budget ${BUDGET}s used up after $it of $ITERATIONS sessions (${elapsed}s elapsed): sessions are far slower than a loopback VNC fetch should be"
            else
                log_info "cycle $cycle: run time budget ${BUDGET}s reached after $it sessions, stopping the duration extension"
            fi
            break
        fi
        if [ "$it" -ge "$ITERATIONS" ]; then
            if [ "$DURATION" -le 0 ] || [ "$elapsed" -ge "$DURATION" ]; then
                break
            fi
        fi
    done
    FD1=$(kvnc_fd_count)
    RSS1=$(kvnc_rss_kb)
    MEM1=$(meminfo_kb MemAvailable)
    log_info "cycle $cycle: sessions=$it fails=$fails qemu fds $FD0 -> $FD1 (slack $FD_SLACK), VmRSS ${RSS0:-?} -> ${RSS1:-?} kB, MemAvailable $MEM0 -> $MEM1 kB (informational)"
    if [ "$fails" -eq 0 ]; then
        test_result_record PASS "cycle $cycle: $it connect/handshake/update/disconnect sessions all returned a $DIMS framebuffer"
    fi
    if lv_is_uint "$FD0" && lv_is_uint "$FD1" && [ "$((FD1 - FD0))" -le "$FD_SLACK" ]; then
        test_result_record PASS "cycle $cycle: qemu file descriptors did not grow beyond the slack ($FD0 -> $FD1, slack $FD_SLACK)"
    else
        kvnc_fd_targets | sort | uniq -c | sort -rn | head -n 20 | sed 's/^/    [qemu fd] /'
        test_result_record FAIL "cycle $cycle: qemu file descriptors grew $FD0 -> $FD1 over $it client sessions (slack $FD_SLACK): client sockets leaked"
    fi
    if kvnc_stop; then
        test_result_record PASS "cycle $cycle: guest stopped cleanly via $KVNC_STOP_HOW"
    else
        test_result_record FAIL "cycle $cycle: guest did not stop cleanly: how=$KVNC_STOP_HOW rc=$KVNC_STOP_RC"
    fi
    if [ "$cycle" -ge "$RESTARTS" ]; then
        break
    fi
    if [ "$BUDGET_HIT" -eq 1 ] || [ $(($(get_monotonic_seconds) - T0)) -ge "$BUDGET" ]; then
        test_result_record FAIL "run time budget ${BUDGET}s used up after guest cycle $cycle of $RESTARTS"
        break
    fi
done
left=""
for p in $KVNC_PIDS; do
    if kvnc_alive "$p"; then
        left="$left $p"
    fi
done
if [ -z "$left" ]; then
    test_result_record PASS "none of the $cycle qemu processes this run started (pids:$KVNC_PIDS) is still alive"
else
    test_result_record FAIL "qemu processes of this run still alive after the guests were stopped: pids$left"
fi
kvnc_dmesg_record "$RESULT_DIR"
test_result_finish
