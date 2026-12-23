#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate SCM calls into TrustZone end to end: a userspace operation that the
# kernel implements through qcom_scm makes the expected SCM calls, each call
# completes with a zero kernel and firmware result, no call or waitqueue sleep
# is left unfinished, and the driver logs no error. Evidence comes from the
# qcom_scm tracepoints in a private trace instance.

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
# shellcheck disable=SC1090,SC1091

TESTNAME="QCOM_SCM_Call_Trace_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
TRACE_INSTANCE=""
DLOAD_ORIG=""

usage() {
    cat <<USAGE
Usage: $0 [--help]

Writes the current qcom_scm download_mode back unchanged, and reads an EFI
variable where efivarfs is served by the TrustZone uefisecapp, while the
qcom_scm tracepoints record the SCM calls these operations make. Needs root.
The download mode is never changed.
USAGE
}

# Returns 1 when the trace instance or download_mode could not be restored,
# so the shared finalization records the FAIL. The state is cleared once
# handled, so the EXIT trap run after test_result_finish repeats nothing.
cleanup() {
    cleanup_rc=0
    if [ -n "$TRACE_INSTANCE" ]; then
        if ! tracefs_instance_remove "$TRACE_INSTANCE"; then
            log_warn "Could not remove trace instance $TRACE_INSTANCE"
            cleanup_rc=1
        fi
        TRACE_INSTANCE=""
    fi
    if [ -n "$DLOAD_ORIG" ] && [ "$(cat "$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null)" != "$DLOAD_ORIG" ]; then
        if ! printf '%s\n' "$DLOAD_ORIG" >"$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null; then
            log_warn "Could not restore download_mode $DLOAD_ORIG"
            cleanup_rc=1
        fi
    fi
    DLOAD_ORIG=""
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup EXIT
trap 'test_result_finish FAIL "SCM call trace validation interrupted before the calls were checked"' HUP INT TERM

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed cat mkdir rmdir head sort; then
    test_result_finish SKIP "Image-provided utilities for SCM call tracing are unavailable (awk grep sed cat mkdir rmdir head sort)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

if [ "$(id -u 2>/dev/null)" != 0 ]; then
    test_result_finish SKIP "Tracing SCM calls and writing qcom_scm download_mode need root, run as root"
fi
node=$(dt_list_compatible_nodes qcom,scm 2>/dev/null | head -n 1)
if [ -z "$node" ]; then
    test_result_finish SKIP "The runtime device tree has no enabled qcom,scm firmware node, so this target makes no Qualcomm SCM calls"
fi
if ! dev=$(qcom_scm_device); then
    test_result_finish FAIL "The enabled qcom,scm node is not bound to the qcom_scm driver, so no SCM call can be made; QCOM_SCM_Driver_Validation reports the probe evidence"
fi
log_info "qcom_scm device: ${dev##*/}"

QCOM_SCM_PARAM_DIR=/sys/module/qcom_scm/parameters
if [ ! -w "$QCOM_SCM_PARAM_DIR/download_mode" ]; then
    test_result_finish SKIP "qcom_scm has no writable download_mode parameter at $QCOM_SCM_PARAM_DIR, so there is no userspace operation that makes SCM calls on this kernel"
fi
DLOAD_ORIG=$(cat "$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null)

if ! trace_root=$(tracefs_root); then
    test_result_finish SKIP "tracefs is not available (CONFIG_TRACING or the tracefs mount is missing), so SCM calls cannot be observed"
fi
for event in scm_smc_request scm_smc_done; do
    if [ ! -d "$trace_root/events/qcom_scm/$event" ]; then
        test_result_finish SKIP "The kernel has no qcom_scm:$event tracepoint under $trace_root/events, so SCM calls cannot be observed; the qcom_scm tracepoints come from drivers/firmware/qcom/qcom_scm_trace.h"
    fi
done
if ! TRACE_INSTANCE=$(tracefs_instance_create "testkit-scm-$$"); then
    TRACE_INSTANCE=""
    test_result_finish FAIL "Cannot create a private trace instance under $trace_root/instances, needed to record SCM calls without touching the global trace buffer"
fi
events="qcom_scm/scm_smc_request qcom_scm/scm_smc_done"
for event in scm_waitq_sleep scm_waitq_resume scm_waitq_get_wq_ctx; do
    [ -d "$trace_root/events/qcom_scm/$event" ] && events="$events qcom_scm/$event"
done
# shellcheck disable=SC2086 # One word per event.
if ! bad=$(tracefs_instance_enable_events "$TRACE_INSTANCE" $events); then
    test_result_finish FAIL "Cannot enable tracepoint $bad in $TRACE_INSTANCE"
fi

expected=$(qcom_scm_download_mode_calls "$node" | tr '\n' ' ')
log_info "Download mode '$DLOAD_ORIG' rewrite is expected to make SCM calls (svc:cmd): $expected"
efivar_sel=0
efivar=$(qcom_uefisecapp_efivar 2>/dev/null) || efivar_sel=$?
[ "$efivar_sel" -eq 2 ] && log_info "qcom_qseecom_uefisecapp is bound but efivarfs lists no variable, the QSEECOM path is not exercised"
[ -n "$efivar" ] && log_info "efivarfs is served by the TrustZone uefisecapp, also reading ${efivar##*/}"

mark=$(kernel_log_mark 2>/dev/null || true)
printf '1\n' >"$TRACE_INSTANCE/tracing_on"
mode=$(qcom_scm_download_mode_rewrite)
rewrite_rc=$?
efivar_rc=0
if [ -n "$efivar" ]; then
    cat "$efivar" >/dev/null 2>"$OUT_DIR/efivar-read.err" || efivar_rc=$?
fi
printf '0\n' >"$TRACE_INSTANCE/tracing_on"
cat "$TRACE_INSTANCE/trace" >"$OUT_DIR/trace.txt" 2>/dev/null || true
overruns=$(tracefs_instance_overruns "$TRACE_INSTANCE" 2>/dev/null || printf '0\n')
qcom_scm_trace_calls "$OUT_DIR/trace.txt" >"$OUT_DIR/calls.txt"
log_info "Recorded $(grep -c '^CALL ' "$OUT_DIR/calls.txt") completed SCM calls, see calls.txt"

case "$rewrite_rc" in
    0) test_result_record PASS "download_mode '$mode' was written back and reads back unchanged" ;;
    2) test_result_record FAIL "download_mode changed after writing back its own value '$DLOAD_ORIG', it now reads '$(cat "$QCOM_SCM_PARAM_DIR/download_mode" 2>/dev/null)'" ;;
    *) test_result_record FAIL "Writing download_mode '$DLOAD_ORIG' back to $QCOM_SCM_PARAM_DIR/download_mode was rejected" ;;
esac
if [ "${overruns:-0}" -gt 0 ]; then
    test_result_record FAIL "The trace instance dropped $overruns events, so the SCM call record is incomplete"
fi

# Each expected call must complete with a zero kernel result and a zero
# firmware result.
for fnid in $expected; do
    awk -v f="$fnid" '$1 == "CALL" && $5 == f' "$OUT_DIR/calls.txt" >"$OUT_DIR/calls-$fnid.txt"
    n=$(grep -c . "$OUT_DIR/calls-$fnid.txt")
    bad=$(awk '$6 != 0 || $7 != "0" { print "ret " $6 " status " $7; exit }' "$OUT_DIR/calls-$fnid.txt")
    if [ "$n" -eq 0 ]; then
        test_result_record FAIL "No SCM call $fnid completed while download_mode was written, so qcom_scm_set_download_mode() reached no TrustZone service; see trace.txt"
    elif [ -n "$bad" ]; then
        test_result_record FAIL "SCM call $fnid made for the download_mode write failed ($bad), see calls.txt"
    else
        test_result_record PASS "SCM call $fnid completed $n time(s) with kernel and firmware result 0"
    fi
done

if [ -n "$efivar" ]; then
    # qcuefi sends uefisecapp requests as QSEECOM calls owned by TZ_APPS (48).
    n=$(awk '$1 == "CALL" && $4 == 48' "$OUT_DIR/calls.txt" | grep -c .)
    bad=$(awk '$1 == "CALL" && $4 == 48 && $6 != 0 { print $5 " ret " $6; exit }' "$OUT_DIR/calls.txt")
    if [ "$efivar_rc" -ne 0 ]; then
        test_result_record FAIL "Reading EFI variable ${efivar##*/} through uefisecapp failed: $(head -n 1 "$OUT_DIR/efivar-read.err")"
    elif [ "$n" -eq 0 ]; then
        test_result_record FAIL "Reading EFI variable ${efivar##*/} made no QSEECOM SCM call (owner TZ_APPS), so the read was not served by the TrustZone uefisecapp"
    elif [ -n "$bad" ]; then
        test_result_record FAIL "A QSEECOM SCM call for the EFI variable read failed ($bad), see calls.txt"
    else
        test_result_record PASS "Reading EFI variable ${efivar##*/} made $n QSEECOM SCM call(s) that completed with kernel result 0"
    fi
fi

if grep -q '^PENDING ' "$OUT_DIR/calls.txt"; then
    test_result_record FAIL "SCM call(s) were issued but never completed: $(awk '/^PENDING / && n < 3 { printf "%s%s", sep, $0; sep = "; "; n++ }' "$OUT_DIR/calls.txt"), see calls.txt"
fi
if grep -q '^UNRESUMED ' "$OUT_DIR/calls.txt"; then
    test_result_record FAIL "SCM call(s) slept on the waitqueue and were never resumed: $(awk '/^UNRESUMED / && n < 3 { printf "%s%s", sep, $0; sep = "; "; n++ }' "$OUT_DIR/calls.txt")"
fi
waitq=$(awk '$1 == "WAITQ" { print $2 " sleep(s), " $3 " resume(s), " $4 " resume request(s), " $5 " get-context request(s)" }' "$OUT_DIR/calls.txt")
log_info "SCM waitqueue: $waitq"

if [ -n "$mark" ] && kernel_log_since "$mark" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    qcom_scm_log_errors "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/scm-errors.log" || true
    kernel_fault_report "$OUT_DIR/kernel-during-test.log" 'qcom_scm|qseecom|qcuefi' "$OUT_DIR" "the SCM call path"
    faults=$?
    if [ -s "$OUT_DIR/scm-errors.log" ]; then
        test_result_record FAIL "qcom_scm logged an error during the SCM calls: $(head -n 1 "$OUT_DIR/scm-errors.log")"
    elif [ "$faults" -eq 0 ]; then
        test_result_record FAIL "The kernel faulted in the SCM call path: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
    elif [ "$faults" -eq 2 ]; then
        : # kernel_fault_report warned that the log could not be checked, no PASS
    else
        test_result_record PASS "The kernel logged no SCM error, and no fault in the SCM call path, during the calls"
    fi
else
    log_warn "Kernel log is unavailable, SCM errors during the calls were not checked"
fi

test_result_finish
