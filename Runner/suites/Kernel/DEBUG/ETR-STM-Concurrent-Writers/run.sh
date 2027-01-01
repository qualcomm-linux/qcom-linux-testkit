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
# Seed the wall clock once so console and kernel log timestamps correlate;
# durations stay on the monotonic clock because NTP can still step it.
ensure_reasonable_clock || log_warn "System clock still looks invalid; log timestamps may be wrong"
wait_for_time_sync || log_warn "System clock is not synchronized after the bounded wait; timestamps may step during the run"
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
        # Kept on failure, so cleanup retries the disable.
        if coresight_write "$CS_ROOT/$OWNED_STM/enable_source" 0; then
            OWNED_STM=""
        else
            log_fail "Could not disable the STM source $OWNED_STM, it reads $(cat "$CS_ROOT/$OWNED_STM/enable_source" 2>/dev/null)"
            rc_rc=1
        fi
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

if ! STM=$(coresight_stm_device "$CS_ROOT"); then
    reason=$(coresight_component_absent_reason arm,coresight-stm "$CS_ROOT/stm*" STM CONFIG_CORESIGHT_STM "$LOG_MARK" "$OUT_DIR")
    [ $? -ne 1 ] || test_result_finish FAIL "$reason, so no STM source can be written"
    test_result_finish SKIP "No CoreSight STM source with an STM class device (/dev/stm*) under $CS_ROOT, the kernel needs CONFIG_CORESIGHT_STM and CONFIG_STM and the device tree an enabled arm,coresight-stm node ($reason)"
fi
coresight_stm_prepare "$STM" "$STM_STATE" 2>"$OUT_DIR/stm-prepare.err"
case $? in
    0) log_info "STM $STM accepts writes through /dev/$STM" ;;
    4) test_result_finish SKIP "STM $STM cannot be written: $(cat "$OUT_DIR/stm-prepare.err")" ;;
    *) test_result_finish FAIL "STM $STM cannot be written: $(cat "$OUT_DIR/stm-prepare.err")" ;;
esac

if ! coresight_etr_devices "$CS_ROOT" >"$OUT_DIR/etr-devices.txt"; then
    reason=$(coresight_component_absent_reason arm,coresight-tmc "$CS_ROOT/tmc_et*" TMC CONFIG_CORESIGHT_LINK_AND_SINK_TMC "$LOG_MARK" "$OUT_DIR")
    [ $? -ne 1 ] || test_result_finish FAIL "$reason, an unregistered TMC can be the ETR"
    test_result_finish SKIP "No CoreSight TMC-ETR with buffer mode controls (buf_modes_available) is registered, the device tree has no enabled ETR or the kernel lacks CONFIG_CORESIGHT_LINK_AND_SINK_TMC ($reason)"
fi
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
            log_info "$etr_name SMMU stream IDs (sid mask): $(printf '%s\n' "$etr_sids" | tr '\n' ';' | sed 's/;$//')"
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
                if ! coresight_etr_set_mode "$etr" "$mode" "$ETR_RESTORE"; then
                    test_result_record FAIL "$case_id: $etr_name rejected buf_mode_preferred=$mode although buf_modes_available lists it"
                    continue
                fi
                if ! coresight_etr_set_buffer "$etr" "$size" "$ETR_RESTORE"; then
                    test_result_record FAIL "$case_id: $etr_name rejected buffer_size=$size"
                    continue
                fi
                if [ "$(cat "$stm_dir/enable_source" 2>/dev/null)" != 0 ]; then
                    test_result_record FAIL "$case_id: the STM source $STM that this test enabled still reads enable_source=$(cat "$stm_dir/enable_source" 2>/dev/null) and keeps the path in a sysfs session"
                    continue
                fi
                if foreign=$(coresight_etr_foreign_sources "$CS_ROOT" "$etr" "$STM"); then
                    skipped_reason="$etr_name is in use by another session (enabled source(s) reaching it: $foreign)"
                    test_result_record SKIP "$case_id: $skipped_reason, existing tracing is left untouched; stop it or write 1 to /sys/bus/coresight/reset_source_sink before rerunning"
                    continue
                fi
                # A buffer left unread by another session is reused without
                # an allocation line, so free it before this capture.
                coresight_etr_drop_idle_buffer "$etr" "$cap"
                case $? in
                    0) ;;
                    2)
                        skipped_reason="$etr_name is in use by another session ($CORESIGHT_ETR_DROP_REASON)"
                        test_result_record SKIP "$case_id: $skipped_reason; stop it or write 1 to /sys/bus/coresight/reset_source_sink before rerunning"
                        continue
                        ;;
                    *)
                        test_result_record FAIL "$case_id: $etr_name holds a buffer that could not be read and freed: $CORESIGHT_ETR_DROP_REASON, see $cap"
                        continue
                        ;;
                esac
                cap_mark=$(kernel_log_mark || printf '0\n')
                OWNED_SINK=$etr_name
                if ! coresight_write "$etr/enable_sink" 1; then
                    test_result_record FAIL "$case_id: enable_sink did not read back 1"
                    restore_capture || true
                    continue
                fi
                OWNED_STM=$STM
                if ! coresight_try_write "$stm_dir/enable_source" 1 "$cap/enable-source.err"; then
                    if grep -q 'Device or resource busy' "$cap/enable-source.err" 2>/dev/null; then
                        skipped_reason="$etr_name or $STM is held by a perf session (enabling $STM returned EBUSY although no sysfs session or reader holds the sink)"
                        test_result_record SKIP "$case_id: $skipped_reason, another component owns the sink"
                    else
                        test_result_record FAIL "$case_id: enabling $STM with $etr_name as the enabled sink failed: $(tail -n 1 "$cap/enable-source.err" 2>/dev/null)"
                    fi
                    restore_capture || true
                    continue
                fi
                if [ "$(cat "$stm_dir/enable_source" 2>/dev/null)" != 1 ]; then
                    test_result_record FAIL "$case_id: $STM enable_source did not read back 1 with $etr_name as the enabled sink"
                    restore_capture || true
                    continue
                fi
                blocks=$((size * OVERSHOOT / 4096))
                per_writer=$((blocks / WRITERS + 1))
                written=$(((per_writer * WRITERS + 1) * 4096))
                # Overlapping writers share one open of /dev/<stm>, so they
                # write on one master/channel; the parent holds it open until
                # every writer has exited.
                wpids=""
                werr=""
                {
                    # stm_char_write() assigns the master/channel of an open
                    # file on its first write with an unlocked nr_chans test,
                    # so writers that all make that first write on one shared
                    # file race inside stm_output_assign() (WARN_ON_ONCE on
                    # output->nr_chans). Products open the device once per
                    # client. Assign the output with one write by a dd (the
                    # same task name and STP policy node as the writers)
                    # before they start, so the overlap is on stm_write().
                    if ! dd if=/dev/zero bs=4096 count=1 >&7 2>"$cap/dd-prime.err"; then
                        werr="the priming write to /dev/$STM failed: $(head -n 1 "$cap/dd-prime.err" 2>/dev/null)"
                    fi
                    w=0
                    while [ -z "$werr" ] && [ "$w" -lt "$WRITERS" ]; do
                        w=$((w + 1))
                        dd if=/dev/zero bs=4096 count="$per_writer" >&7 2>"$cap/dd-$w.err" &
                        wpids="$wpids $!"
                    done
                    # Collect every PID and wait for each one (wait_pids_bounded
                    # runs wait on each PID and stops stragglers after 180 s).
                    # shellcheck disable=SC2086 # PID list.
                    if [ -n "$wpids" ]; then
                        wait_pids_bounded 180 "$cap/writers.txt" $wpids || werr="a writer did not finish within 180 s"
                    else
                        : >"$cap/writers.txt"
                    fi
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
                if ! coresight_write "$stm_dir/enable_source" 0; then
                    test_result_record FAIL "$case_id: $STM enable_source reads $(cat "$stm_dir/enable_source" 2>/dev/null) after writing 0, so the path to $etr_name stays in a sysfs session"
                    restore_capture || true
                    continue
                fi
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
                # tmc_alloc_etr_buf() falls back to another mode silently and
                # names the mode it used only in its dynamic debug message.
                mode_note=""
                kernel_log_since "$cap_mark" "$cap/kernel.log" || : >"$cap/kernel.log"
                coresight_etr_mode_check "$cap/kernel.log" "$etr_name" "$mode" "$DYNDBG_ON"
                mode_rc=$?
                mode_seen=$CORESIGHT_ETR_MODE_SEEN
                [ -z "$CORESIGHT_ETR_MODE_LINE" ] || log_info "[$case_id] $CORESIGHT_ETR_MODE_LINE"
                case $mode_rc in
                    1) mode_note="the driver allocated the buffer in $CORESIGHT_ETR_MODE_USED mode, not the requested $mode mode" ;;
                    3) log_file_with_label "[$case_id] kernel log window tail" "$cap/kernel.log" 20 ;;
                esac
                detail=$(coresight_stm_wrap_check "$cap/trace.bin" "$((size))" "$stm_id")
                wrc=$?
                printf '%s wrote=%s %s; %s\n' "$case_id" "$written" "$detail" "$mode_seen" >>"$OUT_DIR/summary.txt"
                log_info "[$case_id] buffer=$size mode=$mode wrote=$written bytes: $detail; $mode_seen"
                if [ "$wrc" -ne 0 ]; then
                    test_result_record FAIL "$case_id: after $written bytes through /dev/$STM into a $size $mode buffer, $detail${mode_note:+ ($mode_note)}, see $cap"
                elif [ "$mode_rc" -eq 3 ]; then
                    test_result_record FAIL "$case_id: dynamic debug is on but $CORESIGHT_ETR_MODE_SEEN from mark $cap_mark (window $KERNEL_LOG_SINCE_STATUS), so the $mode mode cannot be verified: the capture started without a held buffer, so the driver must have allocated one; either the window lost lines or the driver reused a buffer, see $cap/kernel.log"
                elif [ -n "$mode_note" ]; then
                    test_result_record FAIL "$case_id: $mode_note, so the $size $mode wrap was not exercised (buf_mode_preferred is only tried first; the wrapped read was: $detail), see $cap/kernel.log"
                else
                    test_result_record PASS "$case_id: $written bytes written through /dev/$STM into a $size $mode buffer: $detail; $mode_seen"
                fi
                if ! kernel_log_since "$cap_mark" "$cap/kernel-window.log"; then
                    log_warn "[$case_id] the kernel log window from mark $cap_mark could not be read, the SMMU fault check is skipped for this case"
                elif coresight_etr_smmu_faults "$cap/kernel-window.log" "$OUT_DIR/etr-stream-ids.txt" "$etr_name" "$cap/smmu-fault.log"; then
                    test_result_record FAIL "$case_id: the SMMU reported context faults for $etr_name: $(head -n 1 "$cap/smmu-fault.log")"
                    log_file_with_label "smmu-fault" "$cap/smmu-fault.log" 40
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
