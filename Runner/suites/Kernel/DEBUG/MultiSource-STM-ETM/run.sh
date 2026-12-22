#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate concurrent STM and ETM trace collection: the STM, written through
# /dev/<stm>, and a bounded set of CPU trace sources (ETMv4 or ETE) trace at
# the same time into each TMC sink they all reach. Every source's trace ID
# must carry its own data in that sink, a CPU source with an alignment
# synchronization packet. Never every trace source at once: the CPU sources
# are a few CPUs chosen at runtime, and the test shell stays on an untraced CPU.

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

TESTNAME="MultiSource-STM-ETM"
cd "$SCRIPT_DIR" || exit 1
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="/sys/bus/coresight/devices"

ETM_COUNT=2
ETM_COUNT_SET=0
ETM_LIST=""
SINK_SEL=""
WORKLOAD=2000
STM_MESSAGES=200
# Written after the CPU sources stop, so the newest part of a wrapped sink
# always holds STM data.
STM_TAIL_MESSAGES=32
BUFFER_SIZE=0x1000000

usage() {
    cat <<EOF
Usage: $0 [options]

  --etm-count N     CPU trace sources (ETM or ETE) traced together with the
                    STM, spread from the lowest to the highest CPU (default
                    $ETM_COUNT). Always fewer than every CPU source, so one CPU
                    stays untraced for the test shell.
  --etms LIST       Comma-separated CPU trace source names, for example
                    etm0,etm4, instead of the runtime selection
  --sink NAME       Test only this sink, for example tmc_etf0. By default
                    every TMC sink that the STM and the CPU sources reach.
  --workload N      Shell loop iterations of each pinned CPU workload (default $WORKLOAD)
  --stm-messages N  32-byte messages written to the STM during the CPU
                    workloads (default $STM_MESSAGES), $STM_TAIL_MESSAGES more after the CPU
                    sources stop
  --buffer-size BYTES  ETR buffer size during the captures, decimal or 0x
                    hex, restored afterwards (default $BUFFER_SIZE)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --etm-count|--etms|--sink|--workload|--stm-messages|--buffer-size)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value, see --help"
            case "$1" in
                --etm-count) ETM_COUNT=$2; ETM_COUNT_SET=1 ;;
                --etms) ETM_LIST=$2 ;;
                --sink) SINK_SEL=$2 ;;
                --workload) WORKLOAD=$2 ;;
                --stm-messages) STM_MESSAGES=$2 ;;
                --buffer-size) BUFFER_SIZE=$2 ;;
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
for spec in "etm-count:$ETM_COUNT" "workload:$WORKLOAD" "stm-messages:$STM_MESSAGES"; do
    case "${spec#*:}" in
        ''|*[!0-9]*|0) test_result_finish FAIL "--${spec%%:*} must be a positive number, got '${spec#*:}'" ;;
    esac
done
case "$ETM_LIST" in
    *[!A-Za-z0-9_.,-]*) test_result_finish FAIL "--etms must be comma-separated CoreSight source names, got '$ETM_LIST'" ;;
esac
case "$SINK_SEL" in
    *[!A-Za-z0-9_.-]*) test_result_finish FAIL "--sink must be a CoreSight sink name, got '$SINK_SEL'" ;;
esac
case "$BUFFER_SIZE" in
    0x*|0X*)
        case "${BUFFER_SIZE#0[xX]}" in
            ''|*[!0-9a-fA-F]*) test_result_finish FAIL "--buffer-size must be a decimal or 0x hex byte count, got '$BUFFER_SIZE'" ;;
        esac
        ;;
    ''|*[!0-9]*) test_result_finish FAIL "--buffer-size must be a decimal or 0x hex byte count, got '$BUFFER_SIZE'" ;;
esac
PAGE_SIZE=$(getconf PAGESIZE 2>/dev/null || printf '4096\n')
if [ $((BUFFER_SIZE)) -le 0 ] || [ $((BUFFER_SIZE % PAGE_SIZE)) -ne 0 ]; then
    test_result_finish FAIL "--buffer-size $BUFFER_SIZE must be a positive multiple of the $PAGE_SIZE-byte page size"
fi

log_info "-------------------Starting $TESTNAME Testcase----------------------------"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat taskset wc sort tail tr; then
    test_result_finish SKIP "Image-provided utilities for the STM and ETM capture are unavailable (awk od cat taskset wc sort tail tr), taskset pins the traced workloads"
fi
if [ ! -d "$CS_ROOT" ]; then
    reason=$(coresight_bus_absent_reason)
    case $? in
        1) test_result_finish FAIL "$reason" ;;
        *) test_result_finish SKIP "$reason" ;;
    esac
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "Enabling CoreSight sources and writing the STM needs root"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
STM_STATE="$OUT_DIR/stm-state.txt"
ETR_RESTORE="$OUT_DIR/etr-restore.txt"
: >"$STM_STATE" || test_result_finish FAIL "Cannot write $STM_STATE"
: >"$ETR_RESTORE" || test_result_finish FAIL "Cannot write $ETR_RESTORE"

ORIG_MASK=""
OWNED_SOURCES=""
OWNED_SINK=""
IDLE_FILES=""

# restore_capture
# Disable the sources and the sink this test enabled for the current sink
# and restore the cpuidle states it held. Return 1 when one did not restore.
restore_capture() {
    rc_rc=0
    for rc_name in $OWNED_SOURCES; do
        if ! coresight_write "$CS_ROOT/$rc_name/enable_source" 0; then
            log_fail "Could not disable the trace source $rc_name"
            rc_rc=1
        fi
    done
    OWNED_SOURCES=""
    if [ -n "$OWNED_SINK" ] && ! coresight_write "$CS_ROOT/$OWNED_SINK/enable_sink" 0; then
        log_fail "Could not disable the sink $OWNED_SINK"
        rc_rc=1
    fi
    OWNED_SINK=""
    for rc_file in $IDLE_FILES; do
        if ! cpuidle_restore "$rc_file"; then
            log_fail "Could not restore the cpuidle states recorded in $rc_file"
            rc_rc=1
        fi
    done
    IDLE_FILES=""
    return "$rc_rc"
}

# cleanup
# Restore the capture state and the ETR buffer sizes, remove the STP policy
# this test created, unload coresight_ctcu when this test loaded it and
# restore the shell's affinity.
cleanup() {
    cleanup_rc=0
    restore_capture || cleanup_rc=1
    if ! coresight_etr_restore_buffers "$ETR_RESTORE"; then
        log_fail "Could not restore the ETR buffer settings recorded in $ETR_RESTORE"
        cleanup_rc=1
    fi
    if ! coresight_stm_release "$STM_STATE"; then
        log_warn "The STP policy or module set up for the STM could not be fully removed, see $STM_STATE"
    fi
    coresight_ctcu_release
    if [ -n "$ORIG_MASK" ]; then
        taskset -p "$ORIG_MASK" "$$" >/dev/null 2>&1 ||
            log_warn "Could not restore the CPU affinity $ORIG_MASK of the test shell"
        ORIG_MASK=""
    fi
    if [ "$cleanup_rc" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    fi
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "STM and ETM capture interrupted, inspect $OUT_DIR"' HUP INT TERM

LOG_MARK=$(kernel_log_mark || printf '0\n')

STM=$(coresight_stm_device "$CS_ROOT") ||
    test_result_finish SKIP "No CoreSight STM source with an STM class device (/dev/stm*) under $CS_ROOT, the kernel needs CONFIG_CORESIGHT_STM and CONFIG_STM and the device tree an enabled arm,coresight-stm node"
coresight_stm_prepare "$STM" "$STM_STATE" 2>"$OUT_DIR/stm-prepare.err"
case $? in
    0) log_info "STM $STM accepts writes through /dev/$STM" ;;
    4) test_result_finish SKIP "STM $STM cannot be written: $(cat "$OUT_DIR/stm-prepare.err")" ;;
    *) test_result_finish FAIL "STM $STM cannot be written: $(cat "$OUT_DIR/stm-prepare.err")" ;;
esac

coresight_cpu_sources "$CS_ROOT" >"$OUT_DIR/cpu-sources.txt"
ncpu_src=$(wc -l <"$OUT_DIR/cpu-sources.txt" | tr -d ' ')
[ "$ncpu_src" -ge 2 ] ||
    test_result_finish SKIP "Only $ncpu_src CPU trace source on a schedulable CPU, at least two are needed so that one CPU stays untraced for the test shell"
log_info "CPU trace sources (name cpu): $(tr '\n' ';' <"$OUT_DIR/cpu-sources.txt")"
if [ -n "$ETM_LIST" ]; then
    ETM_LIST=$(printf '%s\n' "$ETM_LIST" | tr ',' ' ')
    # shellcheck disable=SC2086 # Space-separated device names.
    set -- $ETM_LIST
    for name in "$@"; do
        awk -v n="$name" '$1 == n { f = 1 } END { exit !f }' "$OUT_DIR/cpu-sources.txt" ||
            test_result_finish FAIL "--etms names $name, which is not a CPU trace source on a schedulable CPU (available: $(awk '{ printf "%s ", $1 }' "$OUT_DIR/cpu-sources.txt"))"
    done
    ETM_COUNT=$#
    ETM_COUNT_SET=1
elif [ "$ETM_COUNT_SET" -eq 0 ] && [ "$ETM_COUNT" -ge "$ncpu_src" ]; then
    ETM_COUNT=$((ncpu_src - 1))
fi
# Tracing every CPU source at once has reset SoCs, so keep at least one out.
[ "$ETM_COUNT" -lt "$ncpu_src" ] ||
    test_result_finish FAIL "$ETM_COUNT CPU trace sources requested, but only $ncpu_src exist: select fewer than every CPU source with --etm-count or --etms"
# Not in a command substitution: CORESIGHT_CTCU_LOADED must reach cleanup.
coresight_ctcu_prepare "$CS_ROOT" >"$OUT_DIR/ctcu.txt"
log_info "$(cat "$OUT_DIR/ctcu.txt")"

sinks=""
for dev in "$CS_ROOT"/*; do
    if [ ! -r "$dev/enable_sink" ] || [ ! -c "/dev/${dev##*/}" ]; then
        continue
    fi
    if [ -z "$SINK_SEL" ]; then
        # tmc_etf1 was never tested by this suite, keep it out by default.
        [ "${dev##*/}" = tmc_etf1 ] && continue
    elif [ "${dev##*/}" != "$SINK_SEL" ]; then
        continue
    fi
    sinks="$sinks ${dev##*/}"
done
if [ -z "$sinks" ]; then
    [ -z "$SINK_SEL" ] ||
        test_result_finish FAIL "--sink $SINK_SEL is not a CoreSight sink with a readable character device"
    test_result_finish SKIP "No CoreSight TMC sink with a sysfs-readable character device under $CS_ROOT"
fi

tested=0
for sink in $sinks; do
    want=$(CDPATH='' cd "$CS_ROOT/$sink" && pwd -P) || continue
    if ! coresight_find_sink "$CS_ROOT/$STM" /dev "" "$want" >/dev/null 2>&1; then
        log_info "$STM does not reach $sink, not tested"
        continue
    fi
    reach=""
    while read -r name cpu; do
        if [ -n "$ETM_LIST" ]; then
            case " $ETM_LIST " in
                *" $name "*) ;;
                *) continue ;;
            esac
        fi
        coresight_find_sink "$CS_ROOT/$name" /dev "" "$want" >/dev/null 2>&1 && reach="$reach $name"
    done <"$OUT_DIR/cpu-sources.txt"
    # shellcheck disable=SC2086 # Space-separated device names.
    set -- $reach
    if [ -n "$ETM_LIST" ] && [ "$#" -lt "$ETM_COUNT" ]; then
        log_info "Not every source of --etms reaches $sink (reaching:${reach:- none}), not tested"
        continue
    fi
    if [ "$#" -eq 0 ]; then
        log_info "No CPU trace source reaches $sink, not tested"
        continue
    fi
    if [ "$#" -gt "$ETM_COUNT" ]; then
        # Evenly spaced from the lowest to the highest CPU, so the sources
        # sit in different clusters and reach the sink through more funnels.
        # shellcheck disable=SC2086 # Space-separated device names.
        reach=$(printf '%s\n' $reach | awk -v want="$ETM_COUNT" '
            { n[NR] = $1 }
            END {
                for (i = 0; i < want; i++) {
                    k = (want > 1) ? int(i * (NR - 1) / (want - 1) + 0.5) + 1 : 1
                    if (!(k in seen)) { seen[k] = 1; printf "%s ", n[k] }
                }
            }')
        # shellcheck disable=SC2086 # Space-separated device names.
        set -- $reach
    fi
    ETMS="$*"
    tested=$((tested + 1))
    CAP="$OUT_DIR/$sink"
    mkdir -p "$CAP" || test_result_finish FAIL "Cannot create $CAP"

    busy=""
    for flag in "$CS_ROOT/$sink/enable_sink" "$CS_ROOT/$STM/enable_source"; do
        [ "$(cat "$flag" 2>/dev/null)" = 0 ] || busy="$busy ${flag#"$CS_ROOT"/}"
    done
    for name in $ETMS; do
        [ "$(cat "$CS_ROOT/$name/enable_source" 2>/dev/null)" = 0 ] || busy="$busy $name/enable_source"
    done
    if [ -n "$busy" ]; then
        test_result_record SKIP "$sink: trace components are already active ($busy), existing tracing is left untouched; disable them or write 1 to /sys/bus/coresight/reset_source_sink before rerunning"
        continue
    fi

    # The test shell and the STM writes run on an untraced CPU, so the traced
    # CPUs run only their pinned workloads.
    traced=""
    for name in $ETMS; do
        traced="$traced $(awk -v n="$name" '$1 == n { print $2 }' "$OUT_DIR/cpu-sources.txt")"
    done
    spare=""
    for cpu in $(get_online_cpus); do
        case " $traced " in
            *" $cpu "*) ;;
            *) spare="$spare $cpu" ;;
        esac
    done
    [ -n "$ORIG_MASK" ] || ORIG_MASK=$(taskset -p "$$" 2>/dev/null | awk '{ print $NF }')
    # shellcheck disable=SC2086 # Space-separated CPU numbers.
    set -- $spare
    ctl_cpu=""
    [ "$#" -eq 0 ] || ctl_cpu=$(eval "printf '%s' \"\${$((($# + 1) / 2))}\"")
    if [ -z "$ctl_cpu" ] || [ -z "$ORIG_MASK" ] || ! taskset -p -c "$ctl_cpu" "$$" >/dev/null 2>&1; then
        test_result_record FAIL "$sink: could not pin the test shell to an untraced online CPU (traced CPUs:$traced, untraced online CPUs:${spare:- none}), taskset -p failed"
        continue
    fi
    log_info "[$sink] tracing $ETMS and $STM, test shell and STM writes pinned to untraced CPU $ctl_cpu (traced CPUs:$traced)"

    # A larger ETR buffer keeps every source's trace from the concurrent
    # window; an ETF buffer is fixed and wraps.
    if [ -e "$CS_ROOT/$sink/buf_modes_available" ] &&
       ! coresight_etr_set_buffer "$CS_ROOT/$sink" "$BUFFER_SIZE" "$ETR_RESTORE"; then
        test_result_record FAIL "$sink: buffer_size=$BUFFER_SIZE was rejected, choose a size the ETR accepts with --buffer-size"
        continue
    fi
    : >"$CAP/sources.txt"
    OWNED_SINK=$sink
    if ! coresight_write "$CS_ROOT/$sink/enable_sink" 1; then
        test_result_record FAIL "$sink: enable_sink did not read back 1"
        restore_capture || true
        continue
    fi
    ok=1
    for name in $ETMS; do
        cpu=$(awk -v n="$name" '$1 == n { print $2 }' "$OUT_DIR/cpu-sources.txt")
        # A power-down idle entry while tracing can stall the etm4x CPU PM
        # notifier, so keep the traced CPU in shallow idle states.
        IDLE_FILES="$IDLE_FILES $CAP/cpuidle-$name.txt"
        cpuidle_hold_shallow "$cpu" "$CAP/cpuidle-$name.txt"
        case $? in
            0|2) ;;
            *)
                test_result_record FAIL "$sink: could not hold CPU $cpu out of power-down idle for $name, see $CAP/cpuidle-$name.txt"
                ok=0
                break
                ;;
        esac
        OWNED_SOURCES="$name $OWNED_SOURCES"
        if ! coresight_write "$CS_ROOT/$name/enable_source" 1; then
            test_result_record FAIL "$sink: $name enable_source did not read back 1 with $sink as the enabled sink"
            ok=0
            break
        fi
        id=$(coresight_source_traceid "$CS_ROOT/$name") || id=-
        printf '%s %s %s\n' "$name" "$id" "$cpu" >>"$CAP/sources.txt"
    done
    if [ "$ok" -eq 1 ]; then
        OWNED_SOURCES="$STM $OWNED_SOURCES"
        if coresight_write "$CS_ROOT/$STM/enable_source" 1; then
            id=$(coresight_source_traceid "$CS_ROOT/$STM") || id=-
            printf '%s %s -\n' "$STM" "$id" >>"$CAP/sources.txt"
        else
            test_result_record FAIL "$sink: $STM enable_source did not read back 1 with $sink as the enabled sink"
            ok=0
        fi
    fi
    if [ "$ok" -ne 1 ]; then
        restore_capture || true
        continue
    fi
    log_info "[$sink] enabled (name trace-id cpu): $(tr '\n' ';' <"$CAP/sources.txt")"

    # Every STM write goes through one open file: a close of /dev/<stm>
    # drops the sysfs enable of the STM source (checked below).
    stm_written=0
    stm_err=""
    pids=""
    {
        while read -r name id cpu; do
            [ "$cpu" = - ] && continue
            # shellcheck disable=SC2016 # Expanded by the pinned shell.
            taskset -c "$cpu" sh -c 'n=0; while [ "$n" -lt "$1" ]; do n=$((n + 1)); done' sh "$WORKLOAD" 7>&- &
            pids="$pids $!"
        done <"$CAP/sources.txt"
        n=0
        while [ "$n" -lt $((STM_MESSAGES + STM_TAIL_MESSAGES)) ]; do
            if [ "$n" -eq "$STM_MESSAGES" ]; then
                # shellcheck disable=SC2086 # PID list.
                wait_pids_bounded 120 "$CAP/workers.txt" $pids ||
                    stm_err="a CPU workload did not finish within 120 s"
                # Stop the CPU sources before the last STM messages, so the
                # STM data is the newest trace even in a wrapped sink.
                for name in $ETMS; do
                    coresight_write "$CS_ROOT/$name/enable_source" 0 ||
                        stm_err="${stm_err:+$stm_err, }$name enable_source did not read back 0"
                done
            fi
            n=$((n + 1))
            if ! printf 'testkit-stm-message-%011d\n' "$n" 2>"$CAP/stm-write.err" >&7; then
                stm_err="${stm_err:+$stm_err, }write $n to /dev/$STM failed: $(tr '\n' ' ' <"$CAP/stm-write.err")"
                break
            fi
            stm_written=$((stm_written + 32))
        done
        if [ "$n" -le "$STM_MESSAGES" ]; then
            # shellcheck disable=SC2086 # PID list.
            wait_pids_bounded 120 "$CAP/workers.txt" $pids ||
                stm_err="${stm_err:+$stm_err, }a CPU workload did not finish within 120 s"
        fi
    } 7>"/dev/$STM" || stm_err="${stm_err:-cannot open /dev/$STM for writing}"
    printf '%s\n' "$stm_written" >"$CAP/stm-written.txt"
    stm_after=$(cat "$CS_ROOT/$STM/enable_source" 2>/dev/null || printf 'unreadable')
    if [ "$stm_after" != 1 ]; then
        printf 'enable_source=%s after closing /dev/%s\n' "$stm_after" "$STM" >"$CAP/stm-close.txt"
        log_warn "[$sink] closing /dev/$STM disabled the STM source enabled through sysfs (enable_source now $stm_after). Kernel issue: stm_char_write() assigns the STP output without the link callback, but stm_char_release() still calls unlink, coresight_disable_sysfs(), which drops the sysfs enable. Re-enable the STM after closing its device."
    fi
    coresight_write "$CS_ROOT/$STM/enable_source" 0 ||
        stm_err="${stm_err:+$stm_err, }$STM enable_source did not read back 0"
    if [ -z "$stm_err" ] && awk '$2 != 0 { bad = 1 } END { exit !bad }' "$CAP/workers.txt"; then
        stm_err="a CPU workload failed (pid status: $(tr '\n' ';' <"$CAP/workers.txt"))"
    fi
    if [ -n "$stm_err" ]; then
        test_result_record FAIL "$sink: concurrent STM and ETM tracing failed: $stm_err, see $CAP"
        restore_capture || true
        continue
    fi
    if ! run_with_managed_timeout 30 "$CAP" coresight-read cat "/dev/$sink" >"$CAP/trace.bin"; then
        test_result_record FAIL "$sink: reading /dev/$sink failed or exceeded 30 s, see $CAP"
        restore_capture || true
        continue
    fi
    if ! restore_capture; then
        test_result_record FAIL "$sink: the trace sources, the sink or the cpuidle states could not be restored"
        continue
    fi

    got=$(wc -c <"$CAP/trace.bin" | tr -d ' ')
    capacity=$(coresight_sink_capacity "$CS_ROOT/$sink") || capacity=0
    wrapped=0
    if [ "$capacity" -gt 0 ] && [ "$got" -ge "$capacity" ]; then
        wrapped=1
    fi
    log_info "[$sink] read $got bytes (buffer $capacity bytes, 0 is unknown, wrapped=$wrapped), raw trace retained at $CAP/trace.bin"
    decode="$CAP/trace.bin"
    # partial=1: older trace is not in the decoded data.
    partial=$wrapped
    if [ "$got" -gt 4194304 ]; then
        # The newest 4 MiB hold every source's latest trace and decode in
        # bounded time; formatter frames stay aligned at 16 bytes.
        tail -c 4194304 "$CAP/trace.bin" >"$CAP/trace-tail.bin" ||
            test_result_finish FAIL "Cannot keep the newest part of the capture in $CAP"
        decode="$CAP/trace-tail.bin"
        partial=1
    fi
    coresight_frame_id_summary "$decode" >"$CAP/trace-ids.txt"
    log_info "[$sink] trace IDs in the capture (id bytes async): $(tr '\n' ';' <"$CAP/trace-ids.txt")"
    dup=$(awk '$2 != "-" { print $2 }' "$CAP/sources.txt" | sort | uniq -d | tr '\n' ' ')
    if [ -n "$dup" ]; then
        test_result_record FAIL "$sink: concurrent sources share trace IDs $dup, their trace cannot be told apart: $(tr '\n' ';' <"$CAP/sources.txt")"
    fi
    silent=""
    overwritten=""
    # The tail messages follow the stopped CPU sources, so even a wrapped
    # sink keeps them.
    stm_tail=$((STM_TAIL_MESSAGES * 32))
    while read -r name id cpu; do
        if [ "$id" = - ]; then
            test_result_record FAIL "$sink: $name reported no trace ID (mgmt/trctraceid or traceid) while enabled with the other sources"
            continue
        fi
        line=$(awk -v id="$id" '$1 == id' "$CAP/trace-ids.txt")
        bytes=$(printf '%s\n' "$line" | awk '{ print $2 + 0 }')
        async=$(printf '%s\n' "$line" | awk '{ print $3 + 0 }')
        if [ "$cpu" != - ]; then
            if [ "$bytes" -gt 0 ] && [ "$async" -eq 1 ]; then
                test_result_record PASS "$sink: $name (CPU $cpu, trace ID $id) traced together with $STM: $bytes bytes with an alignment synchronization packet"
            elif [ "$bytes" -eq 0 ] && [ "$partial" -eq 1 ]; then
                # Newer trace of the other sources can overwrite all of it.
                overwritten="$overwritten $name"
            else
                test_result_record FAIL "$sink: $name (CPU $cpu, trace ID $id) has $bytes bytes with async=$async while tracing together with $STM, see $CAP"
                silent="$silent $name"
            fi
        elif [ "$partial" -eq 0 ] && [ "$bytes" -ge "$stm_written" ]; then
            test_result_record PASS "$sink: $name (trace ID $id) carried $bytes bytes for the $stm_written bytes written to /dev/$name during the CPU traces"
        elif [ "$partial" -eq 1 ] && [ "$bytes" -ge "$stm_tail" ]; then
            test_result_record PASS "$sink: $name (trace ID $id) carried $bytes bytes, at least the $stm_tail bytes written to /dev/$name after the CPU sources stopped; the sink wrapped or only its newest 4 MiB were decoded, so only part of the $stm_written bytes written can remain"
        elif [ "$partial" -eq 1 ]; then
            test_result_record FAIL "$sink: $name (trace ID $id) has $bytes bytes in the newest part of the wrapped capture, fewer than the $stm_tail bytes written to /dev/$name after the CPU sources stopped, so the newest STM data was lost, see $CAP"
        else
            test_result_record FAIL "$sink: $name (trace ID $id) has $bytes bytes for the $stm_written bytes written to /dev/$name (sink wrapped=$wrapped, newest part only=$partial), the STM data was lost while tracing together with the CPU sources"
        fi
    done <"$CAP/sources.txt"

    # A CPU source without data is captured alone into the same sink, so the
    # log tells a source that does not trace from data lost only concurrently.
    # In a wrapped sink, that alone decides whether the source reaches it.
    for name in $overwritten; do
        solo="$CAP/solo-$name"
        mkdir -p "$solo" || test_result_finish FAIL "Cannot create $solo"
        if coresight_capture "$CS_ROOT" /dev "$solo" "$name" "$CS_ROOT/$sink" >"$solo/capture.log" 2>&1 &&
           coresight_source_stream_check "$solo" >"$solo/check.log" 2>&1; then
            test_result_record SKIP "$sink: newer trace of the other sources overwrote all $name data in the wrapped $capacity-byte buffer (or the decoded newest 4 MiB of $got bytes), so its concurrent trace is not verifiable here; captured alone it traces ($(tail -n 1 "$solo/check.log")). Use a larger sink or --buffer-size to verify it."
        else
            test_result_record FAIL "$sink: $name has no data in the newest part of the concurrent capture and does not trace into $sink when captured alone either: $(tail -n 1 "$solo/check.log" 2>/dev/null || tail -n 1 "$solo/capture.log"), see $solo"
        fi
    done
    for name in $silent; do
        solo="$CAP/solo-$name"
        mkdir -p "$solo" || continue
        if coresight_capture "$CS_ROOT" /dev "$solo" "$name" "$CS_ROOT/$sink" >"$solo/capture.log" 2>&1 &&
           coresight_source_stream_check "$solo" >"$solo/check.log" 2>&1; then
            log_info "[$sink] $name traced when captured alone ($(tail -n 1 "$solo/check.log")), its data was lost only while tracing together with $STM"
        else
            log_info "[$sink] $name did not trace into $sink when captured alone either: $(tail -n 1 "$solo/check.log" 2>/dev/null || tail -n 1 "$solo/capture.log"), see $solo"
        fi
    done
done

[ "$tested" -gt 0 ] ||
    test_result_finish SKIP "No TMC sink is reached by both $STM and a CPU trace source${SINK_SEL:+ (--sink $SINK_SEL)}${ETM_LIST:+ (--etms $ETM_LIST)}, sinks:$sinks"

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"; then
        test_result_record FAIL "Kernel logged CoreSight errors during the captures, see $OUT_DIR/kernel-faults.log: $(head -n 1 "$OUT_DIR/kernel-faults.log")"
        log_file_with_label "kernel-fault" "$OUT_DIR/kernel-faults.log" 40
    fi
else
    log_warn "Kernel log is unavailable, trace driver messages during the captures were not checked"
fi

test_result_finish
