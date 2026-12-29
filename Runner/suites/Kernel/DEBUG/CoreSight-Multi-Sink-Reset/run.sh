#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate CoreSight sysfs sink selection and reset with several sinks
# selected at once: for every pair of readable TMC sinks the source reaches,
# select both, enable the source and keep it producing trace. Only the sink
# the driver picks, the first selected sink depth-first along the output
# ports, may capture; the other may only pass trace on as a hardware FIFO
# link. A reset mid-stream must stop every TMC and clear every control.
# After the cycles, a capture with both sinks selected must carry the source
# trace in the picked sink and none of it in the other.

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

TESTNAME="CoreSight-Multi-Sink-Reset"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="/sys/bus/coresight/devices"

ROUNDS=10
ORDER=sequential
SEED=""
SOURCE_SEL=""
STM_MESSAGES=200
MAX_FILE_GROWTH=256
MAX_SLAB_GROWTH_KB=16384
MAX_KERNEL_GROWTH_KB=65536
MAX_TASK_GROWTH=32

usage() {
    cat <<EOF
Usage: $0 [options]

  --rounds N            Rounds over every sink pair, at least 1 (default $ROUNDS)
  --order sequential|random
                        Pair order in each round (default $ORDER); random
                        shuffles the pairs and the order the two sinks of a
                        pair are selected
  --seed N              Seed for --order random (default: random,
                        logged so a run can be repeated)
  --source NAME         Active source: the STM (stm0) or a CPU trace source.
                        Default: the STM when it accepts writes, else the
                        first CPU trace source.
  --stm-messages N      32-byte STM messages in each pair's final capture
                        (default $STM_MESSAGES)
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
        --rounds|--order|--seed|--source|--stm-messages|--max-file-growth|--max-slab-growth-kb|--max-kernel-growth-kb|--max-task-growth)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --rounds) ROUNDS=$2 ;;
                --order) ORDER=$2 ;;
                --seed) SEED=$2 ;;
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
for spec in "rounds:$ROUNDS:1" "stm-messages:$STM_MESSAGES:1" "max-file-growth:$MAX_FILE_GROWTH:0" \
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
case "$ORDER" in
    sequential|random) ;;
    *) test_result_finish FAIL "--order must be sequential or random, got '$ORDER'" ;;
esac
case "$SEED" in
    *[!0-9]*) test_result_finish FAIL "--seed must be a number, got '$SEED'" ;;
esac
case "$SOURCE_SEL" in
    *[!A-Za-z0-9_.-]*) test_result_finish FAIL "--source must be a CoreSight device name, got '$SOURCE_SEL'" ;;
esac

coresight_log_environment
log_info "Parameters: rounds=$ROUNDS order=$ORDER seed=${SEED:-random} source=${SOURCE_SEL:-auto} stm_messages=$STM_MESSAGES max_file_growth=$MAX_FILE_GROWTH max_slab_growth_kb=$MAX_SLAB_GROWTH_KB max_kernel_growth_kb=$MAX_KERNEL_GROWTH_KB max_task_growth=$MAX_TASK_GROWTH"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat cut readlink taskset wc sort kill sleep; then
    test_result_finish SKIP "Image-provided utilities for CoreSight validation are unavailable (awk od cat cut readlink taskset wc sort kill sleep)"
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
trap 'test_result_finish FAIL "CoreSight multi-sink reset validation interrupted, inspect $OUT_DIR"' HUP INT TERM

LOG_MARK=$(kernel_log_mark || printf '0\n')
# Called directly so CORESIGHT_CTCU_LOADED reaches the cleanup.
coresight_ctcu_prepare "$CS_ROOT" >"$OUT_DIR/ctcu.txt"
log_info "$(cat "$OUT_DIR/ctcu.txt")"

pick=$(coresight_pick_source "$CS_ROOT" "$STM_STATE" "$SOURCE_SEL" "$OUT_DIR" 2>"$OUT_DIR/pick.err")
case $? in
    0) ;;
    2) test_result_finish FAIL "--source $SOURCE_SEL: $(cat "$OUT_DIR/pick.err")" ;;
    *) test_result_finish SKIP "No writable STM and no CPU trace source on a schedulable CPU to trace during the resets" ;;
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

SINKS=""
for dev in "$CS_ROOT"/*; do
    if [ ! -r "$dev/enable_sink" ] || [ ! -c "/dev/${dev##*/}" ]; then
        continue
    fi
    if ! coresight_tmc_state "$dev" >/dev/null; then
        log_info "${dev##*/} has no readable TMC control and mode registers, not exercised"
        continue
    fi
    want=$(CDPATH='' cd "$dev" && pwd -P) || continue
    if coresight_find_sink "$CS_ROOT/$SRC" /dev "" "$want" >/dev/null 2>&1; then
        SINKS="$SINKS ${dev##*/}"
    else
        log_info "${dev##*/} is not reachable from $SRC"
    fi
done
SINKS=${SINKS# }
# shellcheck disable=SC2086 # Space-separated device names.
set -- $SINKS
[ "$#" -ge 2 ] ||
    test_result_finish SKIP "Fewer than two readable TMC sinks are reachable from $SRC (${SINKS:-none}), selecting several sinks needs two"
log_info "Sinks reachable from $SRC: $SINKS"
for sink in $SINKS; do
    coresight_log_device "$CS_ROOT" "$sink"
done
coresight_log_tmc "$CS_ROOT" tmc-start
TMCS=""
for dev in "$CS_ROOT"/*; do
    [ -r "$dev/mgmt/ctl" ] && [ -r "$dev/mgmt/mode" ] && TMCS="$TMCS ${dev##*/}"
done
: >"$OUT_DIR/pairs.txt"
for a in $SINKS; do
    seen=0
    for b in $SINKS; do
        if [ "$a" = "$b" ]; then
            seen=1
            continue
        fi
        [ "$seen" -eq 1 ] && printf '%s %s\n' "$a" "$b" >>"$OUT_DIR/pairs.txt"
    done
done
PAIRS=$(wc -l <"$OUT_DIR/pairs.txt" | tr -d ' ')
if [ "$ORDER" = random ] && [ -z "$SEED" ]; then
    SEED=$(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -d ' ')
    SEED=${SEED:-$$}
fi
[ "$ORDER" = sequential ] || log_info "Random pair order, seed $SEED (repeat with --seed $SEED)"
log_info "Sink pairs ($PAIRS), with the sink the driver picks for each:"
while read -r a b; do
    log_info "[pair] $a+$b: picked $(coresight_active_sink_for "$CS_ROOT/$SRC" "$a $b" || printf 'none')"
done <"$OUT_DIR/pairs.txt"

# check_selected <cycle-dir> <picked> <other>
# Record the TMC state with both sinks selected: <picked> must capture as a
# sink, <other> must be idle or a hardware FIFO link. Print a reason and
# return 1 otherwise.
check_selected() {
    cs_p=$(coresight_tmc_state "$CS_ROOT/$2") || cs_p=unreadable
    cs_o=$(coresight_tmc_state "$CS_ROOT/$3") || cs_o=unreadable
    printf 'picked %s %s\nother %s %s\n' "$2" "$cs_p" "$3" "$cs_o" >"$1/tmc.txt"
    case "$cs_p" in
        "1 0"|"1 1") ;;
        *)
            printf '%s, the sink the driver picks, is not capturing (TMC capture and mode: %s)\n' "$2" "$cs_p"
            return 1
            ;;
    esac
    case "$cs_o" in
        "0 "*|"1 2") ;;
        *)
            printf '%s also captures as a sink (TMC capture and mode: %s) while %s is the one picked\n' "$3" "$cs_o" "$2"
            return 1
            ;;
    esac
    return 0
}

BASE=$(system_resource_snapshot)
printf 'round\tpair\tpicked\tresult\treason\n' >"$OUT_DIR/cycles.tsv"
r=0
failed=""
cycles=0
while [ "$r" -lt "$ROUNDS" ] && [ -z "$failed" ]; do
    r=$((r + 1))
    if [ "$ORDER" = random ]; then
        awk -v seed=$((SEED + r)) 'BEGIN { srand(seed) } { print rand(), (rand() < 0.5) ? $1 " " $2 : $2 " " $1 }' \
            "$OUT_DIR/pairs.txt" | sort -n | cut -d' ' -f2- >"$OUT_DIR/round.txt"
    else
        cp "$OUT_DIR/pairs.txt" "$OUT_DIR/round.txt"
    fi
    while read -r a b; do
        cycles=$((cycles + 1))
        cdir="$OUT_DIR/round-$r-$a-$b"
        mkdir -p "$cdir" || test_result_finish FAIL "Cannot create $cdir"
        reason=""
        w0=$(coresight_uptime)
        # Every sysfs write is logged in the first round; later rounds are
        # summarized on one line per pair.
        CORESIGHT_WRITE_LOG=0
        [ "$r" -gt 1 ] || CORESIGHT_WRITE_LOG=1
        changed=""
        picked=$(coresight_active_sink_for "$CS_ROOT/$SRC" "$a $b") || picked=""
        if [ -z "$picked" ]; then
            reason="no selected sink is reachable from $SRC through its output ports"
        elif ! coresight_write "$CS_ROOT/$a/enable_sink" 1 || ! coresight_write "$CS_ROOT/$b/enable_sink" 1; then
            reason="$a and $b could not both be selected"
        elif ! coresight_write "$CS_ROOT/$SRC/enable_source" 1; then
            reason="$SRC/enable_source did not read back 1 with $a and $b selected"
        elif ! coresight_activity_start "$SRC" "$SRC_CPU" "$cdir"; then
            reason=$(cat "$cdir/reason.txt")
        else
            sleep 1
            other=$a
            [ "$picked" = "$a" ] && other=$b
            reason=$(check_selected "$cdir" "$picked" "$other") || true
        fi
        if ! changed=$(coresight_reset_sysfs "$CS_ROOT"); then
            reason="${reason:+$reason; }controls still read nonzero after the reset (set before: $changed)"
        fi
        for tmc in $TMCS; do
            tstate=$(coresight_tmc_state "$CS_ROOT/$tmc") || tstate=unreadable
            case "$tstate" in
                "0 "*) ;;
                *) reason="${reason:+$reason; }$tmc still captures after the reset (TMC capture and mode: $tstate)" ;;
            esac
        done
        coresight_activity_stop
        coresight_capture_window "$WINDOWS" "round-$r-$a-$b" "reset" "$w0" - -
        CORESIGHT_WRITE_LOG=0
        stream="-"
        [ ! -s "$cdir/stream.txt" ] || stream=$(cat "$cdir/stream.txt")
        log_info "[cycle] round $r $a+$b picked ${picked:-none}: $(tr '\n' ';' <"$cdir/tmc.txt" 2>/dev/null) reset cleared '$(printf '%s' "$changed" | tr '\n' ' ')', STM writer '$stream', ${reason:-ok}"
        if [ -n "$reason" ]; then
            coresight_log_tmc "$CS_ROOT" tmc-at-failure
            log_file_with_label "cycle" "$cdir/reason.txt" 8
            printf '%s\t%s %s\t%s\tFAIL\t%s\n' "$r" "$a" "$b" "${picked:--}" "$reason" >>"$OUT_DIR/cycles.tsv"
            failed="round $r, $a then $b selected: $reason"
            break
        fi
        printf '%s\t%s %s\t%s\tPASS\t-\n' "$r" "$a" "$b" "$picked" >>"$OUT_DIR/cycles.tsv"
        rm -rf "$cdir"
    done <"$OUT_DIR/round.txt"
done
if [ -n "$failed" ]; then
    test_result_record FAIL "First failing cycle, $failed, see $OUT_DIR"
else
    test_result_record PASS "$cycles resets over $PAIRS sink pairs in $ROUNDS $ORDER rounds during active $SRC tracing: only the picked sink captured, and every control and TMC was cleared by each reset"
fi

# After the cycles: with both sinks of a pair selected, the source trace
# must land in the picked sink only.
if [ -z "$failed" ]; then
    while read -r a b; do
        cap="$OUT_DIR/capture-$a-$b"
        mkdir -p "$cap" || test_result_finish FAIL "Cannot create $cap"
        picked=$(coresight_active_sink_for "$CS_ROOT/$SRC" "$a $b") || picked=""
        other=$a
        [ "$picked" = "$a" ] && other=$b
        if [ -z "$picked" ]; then
            test_result_record FAIL "$a+$b: no selected sink is reachable from $SRC"
            continue
        fi
        # Read both sinks once with nothing enabled, so the capture below
        # holds only its own data.
        coresight_sink_drain "$CS_ROOT/$a" /dev "$cap"
        coresight_sink_drain "$CS_ROOT/$b" /dev "$cap"
        CORESIGHT_WRITE_LOG=1
        w0=$(coresight_uptime)
        if ! coresight_write "$CS_ROOT/$a/enable_sink" 1 || ! coresight_write "$CS_ROOT/$b/enable_sink" 1 ||
           ! coresight_write "$CS_ROOT/$SRC/enable_source" 1; then
            test_result_record FAIL "$a+$b: the final capture could not select both sinks and enable $SRC"
            coresight_reset_sysfs "$CS_ROOT" >/dev/null || true
            continue
        fi
        src_id=$(coresight_source_traceid "$CS_ROOT/$SRC") || src_id=""
        if [ "$SRC_CPU" = - ]; then
            coresight_stm_write "/dev/$SRC" "$STM_MESSAGES" "$cap/stm-written.txt" "$CS_ROOT/$SRC" || true
        else
            cpu_load_start "$SRC_CPU" || true
            sleep 1
            cpu_load_stop
        fi
        coresight_reset_sysfs "$CS_ROOT" >/dev/null ||
            test_result_record FAIL "$a+$b: controls still read nonzero after the final capture"
        ok=1
        for s in "$picked" "$other"; do
            if ! run_with_managed_timeout 30 "$cap" "read-$s" cat "/dev/$s" >"$cap/$s.bin"; then
                # The other sink has nothing to read when it never captured,
                # an ETR without a buffer or an ETF that served as a link.
                : >"$cap/$s.bin"
                if [ "$s" = "$picked" ]; then
                    test_result_record FAIL "$a+$b: reading /dev/$s failed or exceeded 30 s"
                    ok=0
                fi
            fi
            coresight_frame_id_summary "$cap/$s.bin" >"$cap/$s-ids.txt"
            log_info "$a+$b: /dev/$s returned $(wc -c <"$cap/$s.bin" | tr -d ' ') bytes; per trace ID (id bytes async):"
            coresight_log_ids "$s-ids" "$cap/$s-ids.txt"
            coresight_log_hex "$s-trace" "$cap/$s.bin" 64
        done
        # shellcheck disable=SC2034 # Read by coresight_write.
        CORESIGHT_WRITE_LOG=0
        [ ! -s "$cap/stm-written.txt" ] || log_file_with_label stm-written "$cap/stm-written.txt" 4
        if [ "$ok" -ne 1 ] || [ -z "$src_id" ]; then
            coresight_capture_window "$WINDOWS" "capture-$a-$b" "$picked capture" "$w0" - -
            [ "$ok" -eq 1 ] || continue
            test_result_record FAIL "$a+$b: $SRC reported no trace ID while enabled, its trace cannot be identified"
            continue
        fi
        got=$(coresight_id_bytes "$cap/$picked-ids.txt" "$src_id")
        leak=$(coresight_id_bytes "$cap/$other-ids.txt" "$src_id")
        log_info "$a+$b: $SRC trace ID $src_id has $got bytes in $picked and $leak in $other"
        intact=0
        [ "$got" -gt 0 ] && [ "$leak" -eq 0 ] && intact=1
        coresight_capture_window "$WINDOWS" "capture-$a-$b" "$picked capture" "$w0" "$got" "$intact"
        if [ "$got" -gt 0 ] && [ "$leak" -eq 0 ]; then
            test_result_record PASS "$a+$b selected: $SRC trace (ID $src_id) arrived in $picked, the sink the driver picks ($got bytes), and none of it in $other"
        elif [ "$got" -eq 0 ]; then
            test_result_record FAIL "$a+$b selected: $SRC trace (ID $src_id) is missing from $picked, the sink the driver picks, see $cap"
        else
            test_result_record FAIL "$a+$b selected: $SRC trace (ID $src_id) also reached $other ($leak bytes), only $picked should capture, see $cap"
        fi
    done <"$OUT_DIR/pairs.txt"
fi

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
        # CPU trace (kernel#1726): a WARN when the captures they hit kept
        # their trace data.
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
