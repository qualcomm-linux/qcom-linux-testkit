#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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
. "$TOOLS/lib_hypervisor_mode.sh"

TESTNAME="Hypervisor_Mode_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

EXPECTED_MODE="${EXPECTED_MODE:-}"
ITERATIONS="${ITERATIONS:-50}"
DEV_ROOT="/dev"

while [ $# -gt 0 ]; do
    case "$1" in
        --expected-mode) EXPECTED_MODE="${2:-}"; shift 2 ;;
        --iterations) ITERATIONS="${2:-}"; shift 2 ;;
        --dev-root) DEV_ROOT="${2:-}"; shift 2 ;;
        *)
            log_fail "$TESTNAME FAIL - unknown option: $1 (use --expected-mode, --iterations, --dev-root)"
            test_result_finish FAIL "unknown option: $1"
            ;;
    esac
done

case "$ITERATIONS" in
    ''|*[!0-9]*|0)
        log_fail "$TESTNAME FAIL - --iterations '$ITERATIONS' is not a positive integer"
        test_result_finish FAIL "invalid iterations"
        ;;
esac

log_info "-------------------Starting $TESTNAME Testcase----------------------------"
ensure_reasonable_clock || log_warn "System clock still looks invalid; log timestamps may be wrong"
wait_for_time_sync || log_warn "System clock is not synchronized after the bounded wait"
log_info "kernel='$(uname -r 2>/dev/null)' expected_mode='${EXPECTED_MODE:-<unset>}' iterations=$ITERATIONS dev_root=$DEV_ROOT"

hvmode_detect "$DEV_ROOT"
# shellcheck disable=SC2153 # set by hvmode_detect
log_info "detected mode=$HVMODE node=${HVNODE:-<none>}"
if [ -z "$HVNODE" ]; then
    if [ "$HVMODE" = "both" ]; then
        log_fail "$TESTNAME FAIL - both /dev/kvm and /dev/gunyah are present"
        test_result_finish FAIL "both hypervisor nodes present"
    fi
    OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"
    mkdir -p "$OUT_DIR" 2>/dev/null || true
    hvmode_kernel_log "$OUT_DIR/kernel.log" || true
    if [ -n "$EXPECTED_MODE" ]; then
        log_fail "$TESTNAME FAIL - expected mode '$EXPECTED_MODE' but neither $DEV_ROOT/kvm nor $DEV_ROOT/gunyah is a char device"
        test_result_finish FAIL "mode none expected $EXPECTED_MODE"
    fi
    hvmode_no_node_verdict "$OUT_DIR/kernel.log" "$DEV_ROOT"
    if [ "$HV_VERDICT" = "FAIL" ]; then
        log_fail "$TESTNAME FAIL - $HV_REASON"
        test_result_finish FAIL "EL2 boot without /dev/kvm"
    fi
    log_skip "$TESTNAME SKIP - $HV_REASON"
    test_result_finish SKIP "no hypervisor node: boot EL $HV_BOOT_EL"
fi
if [ -n "$EXPECTED_MODE" ] && [ "$HVMODE" != "$EXPECTED_MODE" ]; then
    log_fail "$TESTNAME FAIL - detected '$HVMODE' but expected '$EXPECTED_MODE'"
    test_result_finish FAIL "mode $HVMODE expected $EXPECTED_MODE"
fi

count_fds() { set -- "/proc/$$/fd"/*; echo "$#"; }
boot_id0=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
OUT_DIR="$SCRIPT_DIR/results/$TESTNAME"
mkdir -p "$OUT_DIR" 2>/dev/null || true
LOG_MARK=$(kernel_log_mark 2>/dev/null || printf '0\n')
log_info "baseline boot_id=${boot_id0:-<unreadable>} kernel log mark=$LOG_MARK"

first_mode="$HVMODE"
fd0=$(count_fds)
log_info "run: $ITERATIONS x (hvmode_detect $DEV_ROOT; hvmode_open_close $HVNODE; count /proc/$$/fd)"
i=1
while [ "$i" -le "$ITERATIONS" ]; do
    hvmode_detect "$DEV_ROOT"
    if [ "$HVMODE" != "$first_mode" ]; then
        log_fail "$TESTNAME FAIL - iteration $i: mode changed from '$first_mode' to '$HVMODE'"
        test_result_finish FAIL "mode flipped at iteration $i"
    fi
    if ! hvmode_open_close "$HVNODE"; then
        log_fail "$TESTNAME FAIL - iteration $i: open of $HVNODE failed"
        test_result_finish FAIL "open failed at iteration $i"
    fi
    fdn=$(count_fds)
    if [ "$fdn" -gt "$fd0" ]; then
        log_fail "$TESTNAME FAIL - iteration $i: open fds grew from $fd0 to $fdn"
        test_result_finish FAIL "fd leak at iteration $i"
    fi
    log_info "iteration $i/$ITERATIONS mode=$HVMODE open_close=ok fds=$fdn"
    i=$((i + 1))
done

boot_id1=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
log_info "final boot_id=${boot_id1:-<unreadable>}"
if [ "$boot_id1" != "$boot_id0" ]; then
    log_fail "$TESTNAME FAIL - boot_id changed from '$boot_id0' to '$boot_id1': the board rebooted during the run"
    test_result_finish FAIL "reboot during run"
fi
WIN="$OUT_DIR/kernel-during-test.log"
if kernel_log_since "$LOG_MARK" "$WIN"; then
    win_n=$(wc -l <"$WIN" 2>/dev/null | tr -d ' ')
    log_info "[HV-SCAN] parameters: source=kernel_log_since window=mark '$LOG_MARK' to now lines=${win_n:-0} file=$WIN fault headers='$KERNEL_FAULT_HEADER_ERE' counted when attributed to 'kvm|gunyah' (kernel_fault_report)"
    kernel_fault_report "$WIN" 'kvm|gunyah' "$OUT_DIR" "the hypervisor paths"
    kfr_rc=$?
    hv_counted=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$OUT_DIR/kernel-faults.log" 2>/dev/null) || hv_counted=0
    hv_other=$(grep -c -E "$KERNEL_FAULT_HEADER_ERE" "$OUT_DIR/kernel-other-faults.log" 2>/dev/null) || hv_other=0
    hv_first=$(grep -m 1 -E "$KERNEL_FAULT_HEADER_ERE" "$OUT_DIR/kernel-faults.log" 2>/dev/null | cut -c1-200 | sed 's/<LAVA_/< LAVA_/g')
    log_info "[HV-SCAN] summary: collected=$((hv_counted + hv_other)) fault header(s), not counted (other paths, printed as KERNEL-OTHER-FAULT)=$hv_other, counted (kvm|gunyah, printed as KERNEL-FAULT)=$hv_counted, first counted: ${hv_first:-none}"
    if [ "$kfr_rc" -eq 0 ]; then
        log_fail "$TESTNAME FAIL - kernel fault block attributed to kvm/gunyah during the run, first: $hv_first"
        test_result_finish FAIL "hypervisor kernel fault"
    fi
else
    log_warn "[HV-SCAN] window unavailable: kernel_log_since found no readable kernel log after mark '$LOG_MARK'; hypervisor faults not checked"
fi

log_pass "$TESTNAME PASS - $ITERATIONS iterations: mode '$first_mode' stable, $HVNODE opens, fds steady at $fd0"
test_result_finish PASS "$ITERATIONS iterations mode $first_mode"
