#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate overlapping STM writers into one TMC-ETR: WRITERS processes write
# through one open of /dev/<stm> at the same time, more than the buffer size
# in total, and the wrapped ETR read must be exactly the buffer size with the
# STM trace ID, every writer must succeed and the kernel log must stay clean.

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
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/coresight_common.sh"

TESTNAME="ETR-STM-Concurrent-Writers"
cd "$SCRIPT_DIR" || exit 1
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT=/sys/bus/coresight/devices

BUFFER_SIZES="0x100000,0x400000"
MODES="flat,tmc-sg"
ITERATIONS=1
OVERSHOOT=2
SINK_SEL=""
WRITERS=4

usage() {
    cat <<EOF
Usage: $0 [options]

  --buffer-sizes LIST  Comma-separated ETR buffer sizes, decimal or 0x hex,
                       page multiples (default $BUFFER_SIZES)
  --modes LIST         Comma-separated buffer modes, flat and/or tmc-sg
                       (default $MODES)
  --iterations N       Repeat every size and mode N times, to expose leaks
                       and state left behind by a wrap (default $ITERATIONS)
  --overshoot N        Write N times the buffer size through the STM
                       (default $OVERSHOOT, at least 2 so the buffer wraps)
  --writers N          Overlapping STM writer processes (default $WRITERS)
  --sink NAME          Test only this ETR, for example tmc_etr0
  --help               Show this help
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --buffer-sizes|--modes|--iterations|--overshoot|--writers|--sink)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
            case "$1" in
                --buffer-sizes) BUFFER_SIZES=$2 ;;
                --modes) MODES=$2 ;;
                --iterations) ITERATIONS=$2 ;;
                --overshoot) OVERSHOOT=$2 ;;
                --writers) WRITERS=$2 ;;
                --sink) SINK_SEL=$2 ;;
            esac
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
case "$ITERATIONS" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--iterations must be a positive number, got '$ITERATIONS'" ;;
esac
case "$WRITERS" in
    ''|*[!0-9]*|0|1) test_result_finish FAIL "--writers must be a number of at least 2, got '$WRITERS'" ;;
esac
case "$OVERSHOOT" in
    ''|*[!0-9]*|0|1) test_result_finish FAIL "--overshoot must be a number of at least 2 so the buffer wraps, got '$OVERSHOOT'" ;;
esac
case "$SINK_SEL" in
    *[!A-Za-z0-9_.-]*) test_result_finish FAIL "--sink must be a CoreSight sink name, got '$SINK_SEL'" ;;
esac
case "$MODES" in
    ''|*[!a-z,-]*) test_result_finish FAIL "--modes must be a comma-separated list of flat and tmc-sg, got '$MODES'" ;;
esac
MODES=$(printf '%s\n' "$MODES" | tr ',' ' ')
for m in $MODES; do
    case "$m" in
        flat|tmc-sg) ;;
        *) test_result_finish FAIL "--modes supports flat and tmc-sg, got '$m'" ;;
    esac
done
case "$BUFFER_SIZES" in
    ''|*[!0-9a-fA-FxX,]*) test_result_finish FAIL "--buffer-sizes must be comma-separated decimal or 0x hex byte counts, got '$BUFFER_SIZES'" ;;
esac
PAGE_SIZE=$(getconf PAGESIZE 2>/dev/null || printf '4096\n')
SIZES=""
for s in $(printf '%s\n' "$BUFFER_SIZES" | tr ',' ' '); do
    case "$s" in
        0x*|0X*)
            case "${s#0[xX]}" in
                ''|*[!0-9a-fA-F]*) test_result_finish FAIL "--buffer-sizes entry '$s' is not a decimal or 0x hex byte count" ;;
            esac
            ;;
        ''|*[!0-9]*) test_result_finish FAIL "--buffer-sizes entry '$s' is not a decimal or 0x hex byte count" ;;
    esac
    if [ $((s)) -le 0 ] || [ $((s % PAGE_SIZE)) -ne 0 ]; then
        test_result_finish FAIL "--buffer-sizes entry $s must be a positive multiple of the $PAGE_SIZE-byte page size"
    fi
    SIZES="$SIZES $(printf '0x%x' "$((s))")"
done
[ -n "$SIZES" ] || test_result_finish FAIL "--buffer-sizes lists no size"

log_info "-------------------Starting $TESTNAME Testcase----------------------------"
log_info "Selection: sizes=$SIZES modes=$MODES iterations=$ITERATIONS overshoot=${OVERSHOOT}x writers=$WRITERS sink=${SINK_SEL:-all}"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od dd wc tr cat; then
    test_result_finish SKIP "Image-provided utilities for the STM wrap capture are unavailable (awk od dd wc tr cat)"
fi
if [ ! -d "$CS_ROOT" ]; then
    reason=$(coresight_bus_absent_reason)
    case $? in
        1) test_result_finish FAIL "$reason" ;;
        *) test_result_finish SKIP "$reason" ;;
    esac
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "Enabling CoreSight components and writing the STM needs root"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
STM_STATE="$OUT_DIR/stm-state.txt"
ETR_RESTORE="$OUT_DIR/etr-restore.txt"
DYNDBG_SAVED="$OUT_DIR/dyndbg-tmc-etr.txt"
DYNDBG_ON=0
OWNED_SINK=""
OWNED_STM=""
: >"$STM_STATE" || test_result_finish FAIL "Cannot write $STM_STATE"
: >"$ETR_RESTORE" || test_result_finish FAIL "Cannot write $ETR_RESTORE"

# restore_capture
# Disable the STM source and the sink this test enabled.
restore_capture() {
    rc_rc=0
    if [ -n "$OWNED_STM" ]; then
        if ! coresight_write "$CS_ROOT/$OWNED_STM/enable_source" 0; then
            log_fail "Could not disable the STM source $OWNED_STM"
            rc_rc=1
        fi
        OWNED_STM=""
    fi
    if [ -n "$OWNED_SINK" ]; then
        if ! coresight_write "$CS_ROOT/$OWNED_SINK/enable_sink" 0; then
            log_fail "Could not disable the sink $OWNED_SINK"
            rc_rc=1
        fi
        OWNED_SINK=""
    fi
    return "$rc_rc"
}

# cleanup
# Restore the trace components, the ETR buffer settings, dynamic debug, the
# STP policy and the CTCU module state this test changed.
cleanup() {
    cleanup_rc=0
    restore_capture || cleanup_rc=1
    if ! coresight_etr_restore_buffers "$ETR_RESTORE"; then
        log_fail "Could not restore the ETR buffer settings recorded in $ETR_RESTORE"
        cleanup_rc=1
    fi
    if [ "$DYNDBG_ON" -eq 1 ]; then
        DYNDBG_ON=0
        if ! kernel_dynamic_debug_restore coresight-tmc-etr.c "$DYNDBG_SAVED"; then
            log_fail "Could not restore the coresight-tmc-etr.c dynamic debug sites saved in $DYNDBG_SAVED"
            cleanup_rc=1
        fi
    fi
    if ! coresight_stm_release "$STM_STATE"; then
        log_warn "The STP policy or module set up for the STM could not be fully removed, see $STM_STATE"
    fi
    coresight_ctcu_release
    if [ "$cleanup_rc" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    fi
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "STM buffer wrap capture interrupted, inspect $OUT_DIR"' HUP INT TERM

LOG_MARK=$(kernel_log_mark || printf '0\n')

STM=$(coresight_stm_device "$CS_ROOT") ||
    test_result_finish SKIP "No CoreSight STM source with an STM class device (/dev/stm*) under $CS_ROOT, the kernel needs CONFIG_CORESIGHT_STM and CONFIG_STM and the device tree an enabled arm,coresight-stm node"
coresight_stm_prepare "$STM" "$STM_STATE" 2>"$OUT_DIR/stm-prepare.err"
case $? in
    0) log_info "STM $STM accepts writes through /dev/$STM" ;;
    4) test_result_finish SKIP "STM $STM cannot be written: $(cat "$OUT_DIR/stm-prepare.err")" ;;
    *) test_result_finish FAIL "STM $STM cannot be written: $(cat "$OUT_DIR/stm-prepare.err")" ;;
esac

coresight_etr_devices "$CS_ROOT" >"$OUT_DIR/etr-devices.txt" ||
    test_result_finish SKIP "No CoreSight TMC-ETR with buffer mode controls (buf_modes_available) is registered, the device tree has no enabled ETR or the kernel lacks CONFIG_CORESIGHT_LINK_AND_SINK_TMC"
# Not in a command substitution: CORESIGHT_CTCU_LOADED must reach cleanup.
coresight_ctcu_prepare "$CS_ROOT" >"$OUT_DIR/ctcu.txt"
log_info "$(cat "$OUT_DIR/ctcu.txt")"

kernel_dynamic_debug_enable coresight-tmc-etr.c "$DYNDBG_SAVED"
case $? in
    0)
        DYNDBG_ON=1
        log_info "Enabled the coresight-tmc-etr.c dynamic debug messages to verify the allocated buffer mode"
        ;;
    *) log_info "Dynamic debug for coresight-tmc-etr.c is unavailable, the allocated buffer mode is not verified" ;;
esac

stm_dir="$CS_ROOT/$STM"
stm_id=$(coresight_source_traceid "$stm_dir") || stm_id=""
log_info "STM $STM trace ID: ${stm_id:-unknown}"
[ -n "$stm_id" ] || test_result_finish FAIL "$STM reports no trace ID through mgmt/trctraceid or traceid, its frames cannot be identified in the sink"

tested=0
ran=0
skipped_reason=""
: >"$OUT_DIR/etr-stream-ids.txt"
while IFS= read -r etr; do
    [ -n "$etr" ] || continue
    etr_name=${etr##*/}
    if [ -n "$SINK_SEL" ] && [ "$etr_name" != "$SINK_SEL" ]; then
        continue
    fi
    want=$(CDPATH='' cd "$etr" && pwd -P) || continue
    if ! coresight_find_sink "$stm_dir" /dev "" "$want" >/dev/null 2>&1; then
        log_info "$STM does not reach $etr_name, not tested"
        continue
    fi
    tested=$((tested + 1))
    modes_avail=$(cat "$etr/buf_modes_available" 2>/dev/null || true)
    orig_mode=$(cat "$etr/buf_mode_preferred" 2>/dev/null || true)
    orig_size=$(cat "$etr/buffer_size" 2>/dev/null || true)
    log_info "[ETR] $etr_name modes=$modes_avail preferred=$orig_mode size=$orig_size"
    busy=""
    for flag in "$etr/enable_sink" "$stm_dir/enable_source"; do
        [ "$(cat "$flag" 2>/dev/null)" = 0 ] || busy="$busy ${flag#"$CS_ROOT"/}"
    done
    if [ -n "$busy" ]; then
        skipped_reason="$etr_name: trace components are already active ($busy)"
        test_result_record SKIP "$skipped_reason, existing tracing is left untouched; disable them or write 1 to /sys/bus/coresight/reset_source_sink before rerunning"
        continue
    fi
    # Stream IDs for attributing SMMU faults, when the ETR is behind one.
    etr_parent=$(readlink -f "$etr" 2>/dev/null) || etr_parent=""
    etr_parent=${etr_parent%/*}
    etr_node=$(readlink -f "$etr_parent/of_node" 2>/dev/null || true)
    if [ -n "$etr_node" ] && [ -d "$etr_node" ] && dt_node_has_property "$etr_node" iommus; then
        if etr_sids=$(iommu_dt_stream_ids "$etr_node"); then
            printf '%s\n' "$etr_sids" | sed "s/^/$etr_name /" >>"$OUT_DIR/etr-stream-ids.txt"
        else
            log_warn "$etr_name: the iommus stream IDs could not be decoded, SMMU faults are not attributed to it"
        fi
    else
        log_info "$etr_name has no iommus in the device tree, SMMU faults are not checked for it"
    fi

    for mode in $MODES; do
        case " $modes_avail " in
            *" $mode "*) ;;
            *)
                log_info "$etr_name does not offer the $mode buffer mode (available: $modes_avail)"
                continue
                ;;
        esac
        for size in $SIZES; do
            it=0
            while [ "$it" -lt "$ITERATIONS" ]; do
                it=$((it + 1))
                case_id="$etr_name-$mode-$size-$it"
                cap="$OUT_DIR/$case_id"
                mkdir -p "$cap" || test_result_finish FAIL "Cannot create $cap"
                if ! coresight_write "$etr/buf_mode_preferred" "$mode"; then
                    test_result_record FAIL "$case_id: $etr_name rejected buf_mode_preferred=$mode although buf_modes_available lists it"
                    continue
                fi
                if ! coresight_etr_set_buffer "$etr" "$size" "$ETR_RESTORE"; then
                    test_result_record FAIL "$case_id: $etr_name rejected buffer_size=$size"
                    continue
                fi
                cap_mark=$(kernel_log_mark || printf '0\n')
                OWNED_SINK=$etr_name
                if ! coresight_write "$etr/enable_sink" 1; then
                    test_result_record FAIL "$case_id: enable_sink did not read back 1"
                    restore_capture || true
                    continue
                fi
                OWNED_STM=$STM
                if ! coresight_write "$stm_dir/enable_source" 1; then
                    test_result_record FAIL "$case_id: $STM enable_source did not read back 1 with $etr_name as the enabled sink"
                    restore_capture || true
                    continue
                fi
                blocks=$((size * OVERSHOOT / 4096))
                written=$((blocks * 4096))
                # One open of /dev/<stm> carries the whole write: closing it
                # drops the sysfs enable of the source.
                per_writer=$((blocks / WRITERS + 1))
                written=$((per_writer * WRITERS * 4096))
                # Overlapping writers share one open of /dev/<stm>: closing a
                # file drops the sysfs enable of the source, so the parent
                # keeps it open until every writer has exited.
                wpids=""
                werr=""
                {
                    w=0
                    while [ "$w" -lt "$WRITERS" ]; do
                        w=$((w + 1))
                        dd if=/dev/zero bs=4096 count="$per_writer" >&7 2>"$cap/dd-$w.err" &
                        wpids="$wpids $!"
                    done
                    # Collect every PID and wait for each one (wait_pids_bounded
                    # runs wait on each PID and stops stragglers after 180 s).
                    # shellcheck disable=SC2086 # PID list.
                    wait_pids_bounded 180 "$cap/writers.txt" $wpids || werr="a writer did not finish within 180 s"
                    # wait_pids_bounded has reaped them already, so wait only
                    # confirms that no writer is left (127 is expected). The
                    # group status must not be that of this wait: only a
                    # failed open of /dev/$STM may fail it.
                    for wp in $wpids; do
                        wait "$wp" 2>/dev/null || :
                    done
                } 7>"/dev/$STM" || werr="${werr:-cannot open /dev/$STM for writing}"
                if [ -z "$werr" ] && awk '$2 != 0 { bad = 1 } END { exit !bad }' "$cap/writers.txt"; then
                    werr="a writer failed (pid status: $(tr '\n' ';' <"$cap/writers.txt"))"
                fi
                if [ -n "$werr" ]; then
                    test_result_record FAIL "$case_id: $WRITERS overlapping writers to /dev/$STM failed: $werr, see $cap"
                    restore_capture || true
                    continue
                fi
                log_info "[$case_id] $WRITERS writers finished: $(tr '\n' ';' <"$cap/writers.txt")"
                coresight_write "$stm_dir/enable_source" 0 || log_warn "$case_id: $STM enable_source did not read back 0"
                OWNED_STM=""
                # Reading the stopped sink flushes the TMC buffer.
                if ! run_with_managed_timeout 60 "$cap" coresight-read cat "/dev/$etr_name" >"$cap/trace.bin"; then
                    test_result_record FAIL "$case_id: reading /dev/$etr_name failed or exceeded 60 s, see $cap"
                    restore_capture || true
                    continue
                fi
                if ! restore_capture; then
                    test_result_record FAIL "$case_id: the sink could not be disabled"
                    continue
                fi
                ran=$((ran + 1))
                mode_note=""
                if [ "$DYNDBG_ON" -eq 1 ] && kernel_log_since "$cap_mark" "$cap/kernel.log" &&
                   used_mode=$(coresight_etr_allocated_mode "$cap/kernel.log" "$etr_name") &&
                   [ "$used_mode" != "$mode" ]; then
                    mode_note="allocated in $used_mode mode, not $mode"
                fi
                detail=$(coresight_stm_wrap_check "$cap/trace.bin" "$((size))" "$stm_id")
                wrc=$?
                printf '%s wrote=%s %s\n' "$case_id" "$written" "$detail" >>"$OUT_DIR/summary.txt"
                log_info "[$case_id] buffer=$size mode=$mode wrote=$written bytes: $detail"
                if [ "$wrc" -eq 0 ]; then
                    if [ -n "$mode_note" ]; then
                        test_result_record SKIP "$case_id: the $mode mode was not exercised, the driver $mode_note; the wrapped read itself was correct: $detail"
                    else
                        test_result_record PASS "$case_id: $written bytes written through /dev/$STM into a $size $mode buffer: $detail"
                    fi
                else
                    test_result_record FAIL "$case_id: after $written bytes through /dev/$STM into a $size $mode buffer, $detail${mode_note:+ ($mode_note)}, see $cap"
                fi
                if kernel_log_since "$cap_mark" "$cap/kernel-window.log"; then
                    while read -r f_etr f_sid f_mask; do
                        [ "$f_etr" = "$etr_name" ] || continue
                        if smmu_context_fault_lines "$cap/kernel-window.log" "$f_sid" "$f_mask" >"$cap/smmu-fault.log"; then
                            test_result_record FAIL "$case_id: the SMMU reported context faults for $etr_name stream $f_sid: $(head -n 1 "$cap/smmu-fault.log")"
                            log_file_with_label "smmu-fault" "$cap/smmu-fault.log" 40
                        fi
                    done <"$OUT_DIR/etr-stream-ids.txt"
                fi
            done
        done
    done
done <"$OUT_DIR/etr-devices.txt"

if [ "$tested" -eq 0 ]; then
    if [ -n "$SINK_SEL" ]; then
        test_result_finish FAIL "--sink $SINK_SEL is not a TMC-ETR reached by $STM (ETRs: $(sed 's#.*/##' "$OUT_DIR/etr-devices.txt" | tr '\n' ' '))"
    fi
    test_result_finish SKIP "No TMC-ETR is reachable from $STM through the CoreSight topology"
fi

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        test_result_record FAIL "The kernel logged a CoreSight fault or device error during the STM writes: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
        log_file_with_label "kernel-fault" "$OUT_DIR/kernel-faults.log" 40
    fi
else
    log_warn "Kernel log is unavailable, faults during the STM writes were not checked"
fi

if [ "$ran" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No STM wrap capture ran: ${skipped_reason:-no reachable ETR offers the requested buffer modes ($MODES)}"
fi
test_result_finish
