#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate a CoreSight sysfs reset while a source is actively tracing: for
# every readable TMC sink reachable from the source, repeatedly select the
# sink, enable the source, keep it producing trace (STM writes through one
# open file, or a busy CPU for an ETM/ETE), then disable the source and
# deselect the sink mid-stream. Each cycle the controls must read back 0 and
# no TMC may still capture. Afterwards a fresh capture through the sink must
# carry the source's trace, so the reset left the path usable.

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
# shellcheck disable=SC1091
. "$TOOLS/coresight_common.sh"

TESTNAME="CoreSight-Sink-Reset-Active-Source"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="/sys/bus/coresight/devices"

ITERATIONS=20
SINK_SEL=""
SOURCE_SEL=""
STM_MESSAGES=200
MAX_FILE_GROWTH=256
MAX_SLAB_GROWTH_KB=16384
MAX_KERNEL_GROWTH_KB=65536
MAX_TASK_GROWTH=32

usage() {
    cat <<EOF
Usage: $0 [options]

  --iterations N        Reset cycles per sink, at least 1 (default $ITERATIONS)
  --sink NAME           Exercise only this sink, for example tmc_etf0.
                        Default: every readable TMC sink the source reaches.
  --source NAME         Active source: the STM (stm0) or a CPU trace source
                        (etm0, ete0). Default: the STM when it accepts
                        writes, else the first CPU trace source.
  --stm-messages N      32-byte STM messages in the capture after the
                        cycles (default $STM_MESSAGES)
  --max-file-growth N   Allowed growth of allocated file handles (default $MAX_FILE_GROWTH)
  --max-slab-growth-kb N
                        Allowed unreclaimable slab growth (default $MAX_SLAB_GROWTH_KB)
  --max-kernel-growth-kb N
                        Allowed kernel memory growth (default $MAX_KERNEL_GROWTH_KB)
  --max-task-growth N   Allowed task count growth (default $MAX_TASK_GROWTH)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iterations|--sink|--source|--stm-messages|--max-file-growth|--max-slab-growth-kb|--max-kernel-growth-kb|--max-task-growth)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --iterations) ITERATIONS=$2 ;;
                --sink) SINK_SEL=$2 ;;
                --source) SOURCE_SEL=$2 ;;
                --stm-messages) STM_MESSAGES=$2 ;;
                --max-file-growth) MAX_FILE_GROWTH=$2 ;;
                --max-slab-growth-kb) MAX_SLAB_GROWTH_KB=$2 ;;
                --max-kernel-growth-kb) MAX_KERNEL_GROWTH_KB=$2 ;;
                --max-task-growth) MAX_TASK_GROWTH=$2 ;;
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
for spec in "iterations:$ITERATIONS:1" "stm-messages:$STM_MESSAGES:1" "max-file-growth:$MAX_FILE_GROWTH:0" \
            "max-slab-growth-kb:$MAX_SLAB_GROWTH_KB:0" "max-kernel-growth-kb:$MAX_KERNEL_GROWTH_KB:0" \
            "max-task-growth:$MAX_TASK_GROWTH:0"; do
    name=${spec%%:*}
    val=${spec#*:}
    min=${val#*:}
    val=${val%:*}
    case "$val" in
        ''|*[!0-9]*) test_result_finish FAIL "--$name must be a number, got '$val'" ;;
    esac
    [ "$val" -ge "$min" ] || test_result_finish FAIL "--$name must be at least $min, got $val"
done
for spec in "sink:$SINK_SEL" "source:$SOURCE_SEL"; do
    case "${spec#*:}" in
        *[!A-Za-z0-9_.-]*) test_result_finish FAIL "--${spec%%:*} must be a CoreSight device name, got '${spec#*:}'" ;;
    esac
done

coresight_log_environment
log_info "Parameters: iterations=$ITERATIONS sink=${SINK_SEL:-all} source=${SOURCE_SEL:-auto} stm_messages=$STM_MESSAGES max_file_growth=$MAX_FILE_GROWTH max_slab_growth_kb=$MAX_SLAB_GROWTH_KB max_kernel_growth_kb=$MAX_KERNEL_GROWTH_KB max_task_growth=$MAX_TASK_GROWTH"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat readlink taskset wc sort kill sleep; then
    test_result_finish SKIP "Image-provided utilities for CoreSight validation are unavailable (awk od cat readlink taskset wc sort kill sleep)"
fi
if [ ! -d "$CS_ROOT" ]; then
    reason=$(coresight_bus_absent_reason)
    case $? in
        1) test_result_finish FAIL "$reason" ;;
        *) test_result_finish SKIP "$reason" ;;
    esac
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "Enabling CoreSight sources needs root"
# Leave tracing someone else started untouched. This runs before the
# cleanup is installed, because the cleanup resets every control.
busy=""
for flag in "$CS_ROOT"/*/enable_source "$CS_ROOT"/*/enable_sink; do
    [ -e "$flag" ] || continue
    [ "$(cat "$flag" 2>/dev/null)" = 0 ] || busy="$busy ${flag#"$CS_ROOT"/}"
done
[ -z "$busy" ] ||
    test_result_finish SKIP "CoreSight tracing is already active ($busy), existing tracing is left untouched"

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
STM_STATE="$OUT_DIR/stm-state.txt"
: >"$STM_STATE" || test_result_finish FAIL "Cannot write $STM_STATE"
IDLE_RESTORE="$OUT_DIR/cpuidle-restore.txt"
WINDOWS="$OUT_DIR/capture-windows.tsv"

# cleanup
# Stop background activity, leave no source enabled or sink selected,
# remove the STP policy this test created, restore the cpuidle states held
# for a CPU trace source and unload the CTCU driver when this test loaded it.
cleanup() {
    cleanup_rc=0
    coresight_activity_stop
    if cleared=$(coresight_reset_sysfs "$CS_ROOT"); then
        log_info "Cleanup: every CoreSight source and sink control reads 0 (cleared: $(printf '%s' "$cleared" | tr '\n' ' '))"
    else
        log_fail "A CoreSight source or sink control still reads nonzero after cleanup (cleared: $(printf '%s' "$cleared" | tr '\n' ' '))"
        coresight_log_tmc "$CS_ROOT" tmc-cleanup
        cleanup_rc=1
    fi
    if ! coresight_stm_release "$STM_STATE"; then
        log_warn "The STP policy or module set up for the STM could not be fully removed"
    fi
    coresight_idle_release_all "$IDLE_RESTORE" || cleanup_rc=1
    if [ "${CORESIGHT_CTCU_LOADED:-0}" = 1 ]; then
        coresight_ctcu_release
        [ -e /sys/module/coresight_ctcu ] || log_info "Unloaded coresight_ctcu, which this test loaded"
    fi
    if [ "$cleanup_rc" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    fi
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "CoreSight sink reset validation interrupted, inspect $OUT_DIR"' HUP INT TERM

LOG_MARK=$(kernel_log_mark || printf '0\n')
# Called directly so CORESIGHT_CTCU_LOADED reaches the cleanup.
coresight_ctcu_prepare "$CS_ROOT" >"$OUT_DIR/ctcu.txt"
log_info "$(cat "$OUT_DIR/ctcu.txt")"

# Source selection: the STM, written through its STM class device, or a CPU
# trace source kept busy by a pinned load.
pick=$(coresight_pick_source "$CS_ROOT" "$STM_STATE" "$SOURCE_SEL" "$OUT_DIR" 2>"$OUT_DIR/pick.err")
case $? in
    0) ;;
    2) test_result_finish FAIL "--source $SOURCE_SEL: $(cat "$OUT_DIR/pick.err")" ;;
    *) test_result_finish SKIP "No writable STM and no CPU trace source on a schedulable CPU to trace during the reset" ;;
esac
[ ! -s "$OUT_DIR/stm-error.txt" ] ||
    test_result_record FAIL "The STM cannot be written, a CPU trace source is used instead: $(cat "$OUT_DIR/stm-error.txt")"
SRC=${pick%% *}
SRC_CPU=${pick#* }
log_file_with_label cpu-sources "$OUT_DIR/cpu-sources.txt" 16
log_file_with_label stm-setup "$STM_STATE" 16
coresight_log_device "$CS_ROOT" "$SRC"
if [ "$SRC_CPU" = - ]; then
    log_info "Active source: STM $SRC, streamed through /dev/$SRC with one open file"
else
    log_info "Active source: CPU trace source $SRC on CPU $SRC_CPU, kept busy by a pinned load"
    # On CPU PM entry coresight_pm_save() disables the trace path up to the
    # sink from the idle task of any CPU, so hold every online CPU at WFI
    # for the run, as the other CPU trace suites do.
    coresight_idle_hold_all "$IDLE_RESTORE"
    [ "$?" -ne 1 ] ||
        test_result_finish FAIL "Could not hold every online CPU out of power-down idle for the $SRC tracing, see $IDLE_RESTORE"
fi

# Sinks: readable TMC sinks (character device and TMC registers) that the
# source reaches, every one unless --sink selects one.
SINKS=""
for dev in "$CS_ROOT"/*; do
    if [ ! -r "$dev/enable_sink" ] || [ ! -c "/dev/${dev##*/}" ]; then
        continue
    fi
    name=${dev##*/}
    [ -z "$SINK_SEL" ] || [ "$name" = "$SINK_SEL" ] || continue
    if ! coresight_tmc_state "$dev" >/dev/null; then
        log_info "$name has no readable TMC control and mode registers, not exercised"
        continue
    fi
    want=$(CDPATH='' cd "$dev" && pwd -P) || continue
    if coresight_find_sink "$CS_ROOT/$SRC" /dev "" "$want" >/dev/null 2>&1; then
        SINKS="$SINKS $name"
    else
        log_info "$name is not reachable from $SRC"
    fi
done
SINKS=${SINKS# }
if [ -z "$SINKS" ]; then
    [ -z "$SINK_SEL" ] ||
        test_result_finish FAIL "--sink $SINK_SEL is not a readable TMC sink reachable from $SRC"
    test_result_finish SKIP "No readable TMC sink is reachable from $SRC"
fi
log_info "Sinks: $SINKS"
for sink in $SINKS; do
    coresight_log_device "$CS_ROOT" "$sink"
done
coresight_log_tmc "$CS_ROOT" tmc-start
TMCS=""
for dev in "$CS_ROOT"/*; do
    [ -r "$dev/mgmt/ctl" ] && [ -r "$dev/mgmt/mode" ] && TMCS="$TMCS ${dev##*/}"
done

BASE=$(system_resource_snapshot)
printf 'sink\tcycle\tresult\treason\n' >"$OUT_DIR/cycles.tsv"
for sink in $SINKS; do
    sdir="$OUT_DIR/$sink"
    mkdir -p "$sdir" || test_result_finish FAIL "Cannot create $sdir"
    i=0
    failed=""
    while [ "$i" -lt "$ITERATIONS" ]; do
        i=$((i + 1))
        cdir="$sdir/cycle-$i"
        mkdir -p "$cdir" || test_result_finish FAIL "Cannot create $cdir"
        reason=""
        state="-"
        w0=$(coresight_uptime)
        # Every sysfs write is logged in the first cycle of each sink; later
        # cycles are summarized on one line each.
        CORESIGHT_WRITE_LOG=0
        [ "$i" -gt 1 ] || CORESIGHT_WRITE_LOG=1
        if ! coresight_write "$CS_ROOT/$sink/enable_sink" 1; then
            reason="$sink/enable_sink did not read back 1"
        elif ! coresight_write "$CS_ROOT/$SRC/enable_source" 1; then
            reason="$SRC/enable_source did not read back 1 with $sink selected"
        elif ! coresight_activity_start "$SRC" "$SRC_CPU" "$cdir"; then
            reason=$(cat "$cdir/reason.txt")
        else
            # Keep producing for a moment so the reset lands mid-stream.
            sleep 1
            state=$(coresight_tmc_state "$CS_ROOT/$sink") || state="unreadable"
            printf 'before-reset %s\n' "$state" >"$cdir/tmc.txt"
            case "$state" in
                "1 0"|"1 1") ;;
                "1 2") reason="$sink is in hardware FIFO mode, acting as a link, instead of capturing as the selected sink" ;;
                *) reason="$sink is not capturing while $SRC traces into it (TMC capture and mode: $state)" ;;
            esac
        fi
        # The reset under test: disable the source and deselect the sink
        # while the source is still producing trace.
        if ! changed=$(coresight_reset_sysfs "$CS_ROOT"); then
            reason="${reason:+$reason; }controls still read nonzero after disabling the source and deselecting the sink (set before: $changed)"
        fi
        for tmc in $TMCS; do
            tstate=$(coresight_tmc_state "$CS_ROOT/$tmc") || tstate="unreadable"
            printf 'after-reset %s %s\n' "$tmc" "$tstate" >>"$cdir/tmc.txt"
            case "$tstate" in
                "0 "*) ;;
                *) reason="${reason:+$reason; }$tmc still captures after the reset (TMC capture and mode: $tstate)" ;;
            esac
        done
        coresight_activity_stop
        coresight_capture_window "$WINDOWS" "$sink-reset-$i" "$sink reset" "$w0" - -
        CORESIGHT_WRITE_LOG=0
        stream="-"
        if [ "$SRC_CPU" = - ] && [ -s "$cdir/stream.txt" ]; then
            stream=$(cat "$cdir/stream.txt")
        fi
        [ "$(cat "$CS_ROOT/$SRC/enable_source" 2>/dev/null)" = 0 ] ||
            reason="${reason:+$reason; }$SRC/enable_source reads nonzero after the activity stopped"
        log_info "[cycle] $sink $i: TMC capture/mode before reset '$state', reset cleared '$(printf '%s' "$changed" | tr '\n' ' ')', after reset$(sed -n 's/^after-reset / /p' "$cdir/tmc.txt" | tr '\n' ';'), STM writer '$stream', ${reason:-ok}"
        if [ -n "$reason" ]; then
            coresight_log_tmc "$CS_ROOT" "tmc-at-failure"
            log_file_with_label "cycle-$i" "$cdir/reason.txt" 8
            printf '%s\t%s\tFAIL\t%s\n' "$sink" "$i" "$reason" >>"$OUT_DIR/cycles.tsv"
            failed="$i: $reason"
            break
        fi
        printf '%s\t%s\tPASS\t-\n' "$sink" "$i" >>"$OUT_DIR/cycles.tsv"
        rm -rf "$cdir"
    done
    if [ -n "$failed" ]; then
        test_result_record FAIL "$sink: first failing reset cycle $failed, see $sdir"
        continue
    fi
    test_result_record PASS "$sink: $ITERATIONS resets during active $SRC tracing, each time the source and sink controls read back 0 and no TMC kept capturing"

    # The path must still work after the resets: a fresh capture carries
    # the source's trace.
    cap="$sdir/capture"
    mkdir -p "$cap" || test_result_finish FAIL "Cannot create $cap"
    CORESIGHT_WRITE_LOG=1
    if [ "$SRC_CPU" = - ]; then
        if ! coresight_write "$CS_ROOT/$sink/enable_sink" 1 ||
           ! coresight_write "$CS_ROOT/$SRC/enable_source" 1; then
            test_result_record FAIL "$sink: the capture after the resets could not enable $sink and $SRC"
            coresight_reset_sysfs "$CS_ROOT" >/dev/null || true
            continue
        fi
        stm_id=$(coresight_source_traceid "$CS_ROOT/$SRC") || stm_id=""
        coresight_stm_write "/dev/$SRC" "$STM_MESSAGES" "$cap/stm-written.txt" "$CS_ROOT/$SRC" || true
        coresight_reset_sysfs "$CS_ROOT" >/dev/null ||
            test_result_record FAIL "$sink: controls still read nonzero after the capture"
        if ! run_with_managed_timeout 30 "$cap" sink-read cat "/dev/$sink" >"$cap/trace.bin"; then
            test_result_record FAIL "$sink: reading /dev/$sink after the resets failed or exceeded 30 s"
            continue
        fi
        written=$(head -n 1 "$cap/stm-written.txt" 2>/dev/null || printf '0')
        case "$written" in
            ''|*[!0-9]*) written=0 ;;
        esac
        coresight_frame_id_summary "$cap/trace.bin" >"$cap/ids.txt"
        log_file_with_label stm-written "$cap/stm-written.txt" 4
        log_info "$sink capture: $(wc -c <"$cap/trace.bin" | tr -d ' ') bytes; per trace ID (id bytes async):"
        coresight_log_ids "$sink-ids" "$cap/ids.txt"
        coresight_log_hex "$sink-trace" "$cap/trace.bin" 128
        if [ -z "$stm_id" ]; then
            test_result_record FAIL "$sink: $SRC reported no trace ID while enabled, its trace cannot be identified"
        elif [ "$written" -eq 0 ]; then
            test_result_record FAIL "$sink: no message could be written to /dev/$SRC after the resets: $(sed -n '1p' "$cap/stm-written.txt" 2>/dev/null)"
        else
            got=$(coresight_id_bytes "$cap/ids.txt" "$stm_id")
            if [ "$got" -ge "$written" ]; then
                test_result_record PASS "$sink: after the resets $SRC (trace ID $stm_id) carried $got bytes for the $written bytes written to /dev/$SRC"
            else
                test_result_record FAIL "$sink: after the resets $SRC (trace ID $stm_id) carried $got bytes for the $written bytes written, the path did not recover, see $cap"
            fi
        fi
    else
        w0=$(coresight_uptime)
        coresight_capture "$CS_ROOT" /dev "$cap" "$SRC" "$CS_ROOT/$sink" >"$cap/capture.log" 2>&1
        rc=$?
        log_file_with_label "$sink-capture" "$cap/capture.log" 40
        [ ! -f "$cap/trace.bin" ] || coresight_log_hex "$sink-trace" "$cap/trace.bin" 128
        intact=0
        if [ "$rc" -ne 0 ]; then
            test_result_record FAIL "$sink: the $SRC capture after the resets failed (status $rc), see $cap/capture.log"
        elif desc=$(coresight_source_stream_check "$cap"); then
            intact=1
            test_result_record PASS "$sink: after the resets $desc"
        else
            test_result_record FAIL "$sink: after the resets $desc, see $cap"
        fi
        bytes=-
        [ ! -f "$cap/trace.bin" ] || bytes=$(wc -c <"$cap/trace.bin" | tr -d ' ')
        coresight_capture_window "$WINDOWS" "$sink-capture" "$sink capture" "$w0" "$bytes" "$intact"
    fi
    # shellcheck disable=SC2034 # Read by coresight_write.
    CORESIGHT_WRITE_LOG=0
    coresight_sink_drain "$CS_ROOT/$sink" /dev "$cap"
done

END_SNAP=$(system_resource_snapshot)
if growth=$(system_resource_growth "$BASE" "$END_SNAP" "$MAX_FILE_GROWTH" "$MAX_TASK_GROWTH" "$MAX_SLAB_GROWTH_KB" "$MAX_KERNEL_GROWTH_KB"); then
    test_result_record PASS "Resources stable across the resets: $(system_resource_summary "$BASE" "$END_SNAP")"
else
    test_result_record FAIL "Resources grew across the resets: $growth"
fi
coresight_idle_release_all "$IDLE_RESTORE" ||
    test_result_record FAIL "Could not restore the cpuidle states recorded in $IDLE_RESTORE"
if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if [ "$SRC_CPU" != - ] &&
        { coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log" ||
            [ -s "$OUT_DIR/kernel-known-issues.log" ]; }; then
        # TMC ready timeouts alone are the known high-throughput behaviour of
        # CPU trace (kernel#1726): a WARN when the capture they hit kept its
        # trace data.
        coresight_tmc_ready_report "$OUT_DIR/kernel-faults.log" "$WINDOWS" "$OUT_DIR" resets "$OUT_DIR/kernel-known-issues.log"
    elif coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        note=""
        grep -q 'timeout while waiting for TMC to be Ready' "$OUT_DIR/kernel-faults.log" &&
            note=", the TMC ready timeout is tracked in qualcomm-linux/kernel#1726"
        coresight_log_faults "$OUT_DIR/kernel-faults.log"
        test_result_record FAIL "Kernel logged CoreSight errors during the resets, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")$note"
    fi
else
    log_warn "The kernel log could not be read, CoreSight kernel errors were not checked"
fi
test_result_finish
