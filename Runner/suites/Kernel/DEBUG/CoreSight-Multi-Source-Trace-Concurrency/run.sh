#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate concurrent CoreSight tracing: several CPU trace sources (ETE or
# ETMv4) and the STM, written through /dev/stm0, trace at the same time into
# one sink, an ETR behind the SMMU when one is reachable. Every source's
# trace ID must carry its data, CPU sources an alignment synchronization
# packet and the STM at least the bytes written. Where the topology routes
# sources to different sinks, two sinks also capture in parallel and each
# source's data must arrive only in its own sink.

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

TESTNAME="CoreSight-Multi-Source-Trace-Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="/sys/bus/coresight/devices"

CPU_SOURCES=2
USE_STM=1
SINK_SEL=""
WORKLOAD=2000
STM_MESSAGES=200
BUFFER_SIZE=0x1000000
TWO_SINKS=1

usage() {
    cat <<EOF
Usage: $0 [options]

  --cpu-sources N|all   CPU trace sources to enable together, at least 2,
                        spread from the lowest to the highest CPU (default
                        $CPU_SOURCES; all is every schedulable CPU's source)
  --stm 0|1             1 also traces the STM with concurrent writes to its
                        STM device (default $USE_STM)
  --sink NAME           Shared sink, for example tmc_etr0. By default an ETR
                        reachable from every source, else another sink.
  --workload N          Shell loop iterations of each pinned CPU workload (default $WORKLOAD)
  --stm-messages N      32-byte messages written to the STM (default $STM_MESSAGES)
  --buffer-size BYTES   ETR buffer size during the captures, restored
                        afterwards (default $BUFFER_SIZE)
  --two-sinks 0|1       1 also captures into two sinks in parallel when the
                        topology routes sources to different sinks (default $TWO_SINKS)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --cpu-sources|--stm|--sink|--workload|--stm-messages|--buffer-size|--two-sinks)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --cpu-sources) CPU_SOURCES=$2 ;;
                --stm) USE_STM=$2 ;;
                --sink) SINK_SEL=$2 ;;
                --workload) WORKLOAD=$2 ;;
                --stm-messages) STM_MESSAGES=$2 ;;
                --buffer-size) BUFFER_SIZE=$2 ;;
                --two-sinks) TWO_SINKS=$2 ;;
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
case "$CPU_SOURCES" in
    all) ;;
    ''|*[!0-9]*) test_result_finish FAIL "--cpu-sources must be all or a number of at least 2, got '$CPU_SOURCES'" ;;
    *) [ "$CPU_SOURCES" -ge 2 ] || test_result_finish FAIL "--cpu-sources must be at least 2, got $CPU_SOURCES" ;;
esac
for spec in "stm:$USE_STM" "two-sinks:$TWO_SINKS"; do
    case "${spec#*:}" in
        0|1) ;;
        *) test_result_finish FAIL "--${spec%%:*} must be 0 or 1, got '${spec#*:}'" ;;
    esac
done
for spec in "workload:$WORKLOAD" "stm-messages:$STM_MESSAGES"; do
    case "${spec#*:}" in
        ''|*[!0-9]*|0) test_result_finish FAIL "--${spec%%:*} must be a positive number, got '${spec#*:}'" ;;
    esac
done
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

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat readlink taskset wc sort cut; then
    test_result_finish SKIP "Image-provided utilities for CoreSight validation are unavailable (awk od cat readlink taskset wc sort cut)"
fi
if [ ! -d "$CS_ROOT" ]; then
    reason=$(coresight_bus_absent_reason)
    case $? in
        1) test_result_finish FAIL "$reason" ;;
        *) test_result_finish SKIP "$reason" ;;
    esac
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "Enabling CoreSight sources needs root"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
ETR_RESTORE="$OUT_DIR/etr-restore.txt"
STM_STATE="$OUT_DIR/stm-state.txt"
: >"$ETR_RESTORE" || test_result_finish FAIL "Cannot write $ETR_RESTORE"
: >"$STM_STATE"
IDLE_RESTORE="$OUT_DIR/cpuidle-restore.txt"
WINDOWS="$OUT_DIR/capture-windows.tsv"
: >"$WINDOWS" || test_result_finish FAIL "Cannot write $WINDOWS"

# cleanup
# Restore ETR buffer sizes and the cpuidle states, remove the STP policy this
# test created and unload the CTCU driver when this test loaded it.
cleanup() {
    cleanup_rc=0
    coresight_idle_release_all "$IDLE_RESTORE" || cleanup_rc=1
    if ! coresight_etr_restore_buffers "$ETR_RESTORE"; then
        log_fail "Could not restore the ETR buffer settings recorded in $ETR_RESTORE"
        cleanup_rc=1
    fi
    if ! coresight_stm_release "$STM_STATE"; then
        log_warn "The STP policy or module set up for the STM could not be fully removed"
    fi
    if [ "${CORESIGHT_CTCU_LOADED:-0}" = 1 ]; then
        coresight_ctcu_release
        [ -e /sys/module/coresight_ctcu ] || log_info "Unloaded coresight_ctcu, which this test loaded"
    fi
    if [ -n "$ORIG_MASK" ]; then
        taskset -p "$ORIG_MASK" "$$" >/dev/null 2>&1 ||
            log_warn "Could not restore the CPU affinity $ORIG_MASK of the test shell"
    fi
    if [ "$cleanup_rc" -ne 0 ]; then
        printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
    fi
    return "$cleanup_rc"
}
ORIG_MASK=""
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "CoreSight concurrency validation interrupted, inspect $OUT_DIR"' HUP INT TERM

LOG_MARK=$(kernel_log_mark || printf '0\n')
coresight_cpu_sources "$CS_ROOT" >"$OUT_DIR/cpu-sources.txt"
ncpu=$(wc -l <"$OUT_DIR/cpu-sources.txt" | tr -d ' ')
[ "$ncpu" -ge 2 ] ||
    test_result_finish SKIP "Fewer than two CPU trace sources on schedulable CPUs ($ncpu), concurrent CPU tracing needs at least two"
STM=""
if [ "$USE_STM" -eq 1 ]; then
    if STM=$(coresight_stm_device "$CS_ROOT"); then
        coresight_stm_prepare "$STM" "$STM_STATE" 2>"$OUT_DIR/stm-prepare.err"
        case $? in
            0) log_info "STM $STM accepts writes through /dev/$STM" ;;
            4)
                log_info "STM $STM is not traced: $(cat "$OUT_DIR/stm-prepare.err")"
                STM=""
                ;;
            *)
                test_result_record FAIL "STM $STM cannot be written: $(cat "$OUT_DIR/stm-prepare.err")"
                STM=""
                ;;
        esac
    else
        log_info "No CoreSight STM with an STM class device, only CPU sources are traced"
        STM=""
    fi
fi
# Called directly so CORESIGHT_CTCU_LOADED reaches the cleanup.
coresight_ctcu_prepare "$CS_ROOT" >"$OUT_DIR/ctcu.txt"
log_info "$(cat "$OUT_DIR/ctcu.txt")"

# Sink choice: every candidate source must reach it.
sinks=""
for dev in "$CS_ROOT"/*; do
    [ -r "$dev/enable_sink" ] && [ -c "/dev/${dev##*/}" ] && sinks="$sinks ${dev##*/}"
done
[ -n "$sinks" ] || test_result_finish SKIP "No CoreSight sink with a sysfs-readable character device"
if [ -n "$SINK_SEL" ]; then
    case " $sinks " in
        *" $SINK_SEL "*) ;;
        *) test_result_finish FAIL "--sink $SINK_SEL is not a readable CoreSight sink (available:$sinks)" ;;
    esac
    order=$SINK_SEL
else
    order=""
    for s in $sinks; do
        [ -e "$CS_ROOT/$s/buf_modes_available" ] && order="$order $s"
    done
    for s in $sinks; do
        [ -e "$CS_ROOT/$s/buf_modes_available" ] || order="$order $s"
    done
fi
SINK=""
SOURCES=""
for s in $order; do
    want=$(CDPATH='' cd "$CS_ROOT/$s" && pwd -P) || continue
    reach=""
    while read -r name _; do
        coresight_find_sink "$CS_ROOT/$name" /dev "" "$want" >/dev/null 2>&1 && reach="$reach $name"
    done <"$OUT_DIR/cpu-sources.txt"
    # shellcheck disable=SC2086 # Space-separated device names.
    set -- $reach
    [ "$#" -ge 2 ] || continue
    if [ "$CPU_SOURCES" != all ] && [ "$#" -gt "$CPU_SOURCES" ]; then
        # Evenly spaced from the lowest to the highest CPU, so the sources
        # sit in different clusters and reach the sink through more funnels.
        # shellcheck disable=SC2086 # Space-separated device names.
        reach=$(printf '%s\n' $reach | awk -v want="$CPU_SOURCES" '
            { n[NR] = $1 }
            END {
                for (i = 0; i < want; i++) {
                    k = int(i * (NR - 1) / (want - 1) + 0.5) + 1
                    if (!(k in seen)) { seen[k] = 1; printf "%s ", n[k] }
                }
            }')
    fi
    SINK=$s
    SOURCES=$reach
    break
done
[ -n "$SINK" ] ||
    test_result_finish SKIP "No readable sink is reachable from two CPU trace sources (sinks:$sinks)"
if [ -n "$STM" ] && ! coresight_find_sink "$CS_ROOT/$STM" /dev "" "$(CDPATH='' cd "$CS_ROOT/$SINK" && pwd -P)" >/dev/null 2>&1; then
    log_info "STM $STM does not reach $SINK, only CPU sources are traced"
    STM=""
fi
if [ -e "$CS_ROOT/$SINK/buf_modes_available" ]; then
    coresight_etr_set_buffer "$CS_ROOT/$SINK" "$BUFFER_SIZE" "$ETR_RESTORE" ||
        test_result_finish FAIL "$SINK rejected buffer_size=$BUFFER_SIZE"
fi

# check_capture <capture-dir> <sink-name> [other-sink-name]
# Record the per-source verdicts of one coresight_multi_capture: every
# source's trace ID carries data in <sink-name>, a CPU source with an
# alignment sync packet and the STM with at least the bytes written, and
# with [other-sink-name] none of it in the other sink. Return 1 on a failure.
check_capture() {
    cc_dir=$1
    cc_sink=$2
    cc_other=${3:-}
    cc_rc=0
    coresight_frame_id_summary "$cc_dir/$cc_sink.bin" >"$cc_dir/$cc_sink-ids.txt"
    [ -z "$cc_other" ] || coresight_frame_id_summary "$cc_dir/$cc_other.bin" >"$cc_dir/$cc_other-ids.txt"
    log_info "[sources] columns: source trace_id cpu"
    log_file_with_label sources "$cc_dir/sources.txt" 40
    log_info "[ids-$cc_sink] $(wc -c <"$cc_dir/$cc_sink.bin" | tr -d ' ') bytes captured, columns: trace_id bytes async"
    log_file_with_label "ids-$cc_sink" "$cc_dir/$cc_sink-ids.txt" 40
    if [ -n "$cc_other" ]; then
        log_info "[ids-$cc_other] $(wc -c <"$cc_dir/$cc_other.bin" | tr -d ' ') bytes captured, columns: trace_id bytes async"
        log_file_with_label "ids-$cc_other" "$cc_dir/$cc_other-ids.txt" 40
    fi
    cc_dup=$(awk '$2 != "-" { print $2 }' "$cc_dir/sources.txt" | sort | uniq -d | tr '\n' ' ')
    if [ -n "$cc_dup" ]; then
        test_result_record FAIL "Concurrent sources share trace IDs $cc_dup, their trace cannot be told apart: $(tr '\n' ';' <"$cc_dir/sources.txt")"
        cc_rc=1
    fi
    while read -r cc_name cc_id cc_cpu; do
        if [ "$cc_id" = - ]; then
            test_result_record FAIL "$cc_name reported no trace ID while enabled with the other sources"
            cc_rc=1
            continue
        fi
        cc_line=$(awk -v id="$cc_id" '$1 == id' "$cc_dir/$cc_sink-ids.txt")
        cc_bytes=$(printf '%s\n' "$cc_line" | awk '{ print $2 + 0 }')
        cc_async=$(printf '%s\n' "$cc_line" | awk '{ print $3 + 0 }')
        if [ "$cc_cpu" != - ]; then
            if [ "$cc_bytes" -gt 0 ] && [ "$cc_async" -eq 1 ]; then
                test_result_record PASS "$cc_name (CPU $cc_cpu, trace ID $cc_id) traced into $cc_sink concurrently: $cc_bytes bytes with an alignment synchronization packet"
            else
                test_result_record FAIL "$cc_name (CPU $cc_cpu, trace ID $cc_id) has $cc_bytes bytes in $cc_sink with async=$cc_async while tracing concurrently, see $cc_dir"
                CC_SILENT="$CC_SILENT $cc_name:$cc_sink"
                cc_rc=1
            fi
        else
            cc_written=$(head -n 1 "$cc_dir/stm-written.txt" 2>/dev/null || printf '0')
            cc_note=$(sed -n '2p' "$cc_dir/stm-written.txt" 2>/dev/null)
            [ -z "$cc_note" ] || log_warn "$cc_name $cc_note"
            case "$cc_written" in
                ''|*[!0-9]*) cc_written=0 ;;
            esac
            if [ "$WRAPPED" -eq 1 ] && [ "$cc_written" -gt 0 ] && [ "$cc_bytes" -gt 0 ]; then
                test_result_record PASS "$cc_name (trace ID $cc_id) carried $cc_bytes bytes into $cc_sink during the CPU traces; only the newest $DECODE_LIMIT bytes of a wrapped or oversized capture were decoded, so only part of the $cc_written bytes written to /dev/$cc_name can remain"
            elif [ "$cc_written" -gt 0 ] && [ "$cc_bytes" -ge "$cc_written" ]; then
                test_result_record PASS "$cc_name (trace ID $cc_id) carried $cc_bytes bytes into $cc_sink for $cc_written bytes written to /dev/$cc_name during the CPU traces"
            else
                test_result_record FAIL "$cc_name (trace ID $cc_id) has $cc_bytes bytes in $cc_sink for $cc_written bytes written to /dev/$cc_name, the STM data was lost under concurrent tracing"
                cc_rc=1
            fi
        fi
        if [ -n "$cc_other" ]; then
            cc_leak=$(coresight_id_bytes "$cc_dir/$cc_other-ids.txt" "$cc_id")
            if [ "$cc_leak" -gt 0 ]; then
                test_result_record FAIL "$cc_name trace ID $cc_id also has $cc_leak bytes in $cc_other, the parallel sessions are not isolated"
                cc_rc=1
            fi
        fi
    done <"$cc_dir/sources.txt"
    return "$cc_rc"
}

# The test shell and the STM writer run on a CPU that is not traced, so the
# traced CPUs run only their pinned workloads and no source floods the sink
# with the test's own activity.
TRACED_CPUS=""
for name in $SOURCES; do
    TRACED_CPUS="$TRACED_CPUS $(awk -v n="$name" '$1 == n { print $2 }' "$OUT_DIR/cpu-sources.txt")"
done
CTL_CPU=""
spare=""
for cpu in $(get_online_cpus); do
    case " $TRACED_CPUS " in
        *" $cpu "*) ;;
        *) spare="$spare $cpu" ;;
    esac
done
if [ -n "$spare" ]; then
    # shellcheck disable=SC2086 # Space-separated CPU numbers.
    set -- $spare
    CTL_CPU=$(eval "printf '%s' \"\${$((($# + 1) / 2))}\"")
    ORIG_MASK=$(taskset -p "$$" 2>/dev/null | awk '{ print $NF }')
    if [ -n "$ORIG_MASK" ] && taskset -p -c "$CTL_CPU" "$$" >/dev/null 2>&1; then
        log_info "Test shell and STM writer pinned to untraced CPU $CTL_CPU (traced CPUs:$TRACED_CPUS)"
    else
        log_warn "Could not pin the test shell to CPU $CTL_CPU, the traced CPUs also run the test's own work"
        ORIG_MASK=""
        CTL_CPU=""
    fi
else
    log_info "Every online CPU is traced, the test shell shares a traced CPU"
fi

# solo_check <source-name> <sink-name> <dir>
# After a source had no usable data in a concurrent capture, capture it
# alone into the same sink, so the log tells a source that does not trace
# from data lost only when sources trace together.
solo_check() {
    mkdir -p "$3" || return 1
    if coresight_capture "$CS_ROOT" /dev "$3" "$1" "$CS_ROOT/$2" >"$3/capture.log" 2>&1 &&
       coresight_source_stream_check "$3" >"$3/check.log" 2>&1; then
        log_info "$1 traced into $2 when captured alone ($(tail -n 1 "$3/check.log")), its data was lost only while sources traced together"
    else
        log_info "$1 did not trace into $2 when captured alone either: $(tail -n 1 "$3/check.log" 2>/dev/null || tail -n 1 "$3/capture.log"), see $3"
    fi
}

ALL="$SOURCES${STM:+ $STM}"
# Every online CPU stays out of power-down idle for all captures, so the TMC
# ready timeouts the maintainers attribute to trace throughput
# (qualcomm-linux/kernel#1726) are not mixed with CPU PM saves of the path.
coresight_idle_hold_all "$IDLE_RESTORE"
[ "$?" -ne 1 ] || test_result_finish FAIL "Could not hold every online CPU out of power-down idle for the captures, see $IDLE_RESTORE"
CAPACITY=$(coresight_sink_capacity "$CS_ROOT/$SINK") || CAPACITY=0
# A wrapped buffer overwrites the oldest STM bytes, so a capture that filled
# the sink is repeated with a quarter of the workload, down to 500 loops.
# A capture larger than DECODE_LIMIT is repeated the same way, since the
# shell decoder needs minutes per MiB on small cores.
DECODE_LIMIT=8388608
loops=$WORKLOAD
attempt=0
WRAPPED=0
while :; do
    attempt=$((attempt + 1))
    log_info "Concurrent capture $attempt: $ALL into $SINK (buffer $CAPACITY bytes), $loops workload iterations per CPU, $STM_MESSAGES STM messages"
    CAP1="$OUT_DIR/one-sink-$attempt"
    mkdir -p "$CAP1" || test_result_finish FAIL "Cannot create $CAP1"
    W1=$(coresight_uptime)
    coresight_multi_capture "$CS_ROOT" /dev "$CAP1" "$CS_ROOT/$SINK" "$ALL" "$loops" "$STM_MESSAGES" >"$CAP1/capture.log" 2>&1
    rc=$?
    cat "$CAP1/capture.log"
    if [ "$rc" -ne 0 ] || [ "$CAPACITY" -eq 0 ]; then
        break
    fi
    got=$(wc -c <"$CAP1/$SINK.bin" | tr -d ' ')
    if [ "$got" -ge "$CAPACITY" ]; then
        why="filled its $CAPACITY-byte buffer and wrapped"
    elif [ "$got" -gt "$DECODE_LIMIT" ]; then
        why="captured $got bytes, more than the $DECODE_LIMIT-byte decode limit"
    else
        break
    fi
    if [ "$loops" -le 500 ]; then
        log_info "$SINK $why at $loops workload iterations, checking the newest $DECODE_LIMIT bytes"
        WRAPPED=1
        break
    fi
    coresight_capture_window "$WINDOWS" "one-sink-$attempt" "$SINK one-sink loops=$loops" "$W1" "$got" -
    loops=$((loops / 4))
    [ "$loops" -ge 500 ] || loops=500
    log_info "$SINK $why, repeating with $loops workload iterations"
    rm -f "$CAP1/$SINK.bin"
done
CC_SILENT=""
if [ "$rc" -eq 0 ] && [ "$WRAPPED" -eq 1 ]; then
    # The newest 8 MiB of a wrapped or oversized capture hold every
    # source's latest trace and decode in bounded time.
    if ! tail -c "$DECODE_LIMIT" "$CAP1/$SINK.bin" >"$CAP1/$SINK.tail" ||
        ! mv "$CAP1/$SINK.tail" "$CAP1/$SINK.bin"; then
        test_result_finish FAIL "Cannot keep the newest part of the wrapped capture in $CAP1"
    fi
fi
W1_BYTES=$(wc -c <"$CAP1/$SINK.bin" 2>/dev/null | tr -d ' ')
case "$rc" in
    0)
        if check_capture "$CAP1" "$SINK"; then
            coresight_capture_window "$WINDOWS" "one-sink-$attempt" "$SINK one-sink loops=$loops" "$W1" "${W1_BYTES:--}" 1
        else
            coresight_capture_window "$WINDOWS" "one-sink-$attempt" "$SINK one-sink loops=$loops" "$W1" "${W1_BYTES:--}" 0
        fi
        ;;
    4) test_result_record SKIP "The shared-sink capture did not run: $(tail -n 1 "$CAP1/capture.log")" ;;
    *)
        coresight_capture_window "$WINDOWS" "one-sink-$attempt" "$SINK one-sink loops=$loops" "$W1" - 0
        test_result_record FAIL "The concurrent capture into $SINK failed: $(tail -n 1 "$CAP1/capture.log"), see $CAP1"
        ;;
esac

if [ "$TWO_SINKS" -eq 1 ]; then
    pair=""
    for s1 in $sinks; do
        for s2 in $sinks; do
            [ "$s1" = "$s2" ] && continue
            g1=""
            g2=""
            while read -r name cpu; do
                [ "$cpu" != "$CTL_CPU" ] || continue
                got=$(coresight_active_sink_for "$CS_ROOT/$name" "$s1 $s2") || continue
                [ "$got" = "$s1" ] && [ -z "$g1" ] && g1=$name
                [ "$got" = "$s2" ] && [ -z "$g2" ] && g2=$name
            done <"$OUT_DIR/cpu-sources.txt"
            if [ -n "$g1" ] && [ -n "$g2" ]; then
                pair="$s1 $s2 $g1 $g2"
                break 2
            fi
        done
    done
    if [ -z "$pair" ]; then
        log_info "With two sinks enabled every CPU source selects the same sink on this topology (sinks:$sinks), the parallel two-sink capture is not applicable"
    else
        # shellcheck disable=SC2086 # Sink and source names.
        set -- $pair
        CAP2="$OUT_DIR/two-sinks"
        mkdir -p "$CAP2" || test_result_finish FAIL "Cannot create $CAP2"
        for s in "$1" "$2"; do
            if [ -e "$CS_ROOT/$s/buf_modes_available" ]; then
                coresight_etr_set_buffer "$CS_ROOT/$s" "$BUFFER_SIZE" "$ETR_RESTORE" ||
                    test_result_finish FAIL "$s rejected buffer_size=$BUFFER_SIZE"
            fi
        done
        log_info "Parallel capture: $3 into $1 and $4 into $2"
        W2=$(coresight_uptime)
        coresight_multi_capture "$CS_ROOT" /dev "$CAP2" "$CS_ROOT/$1 $CS_ROOT/$2" "$3 $4" "$loops" >"$CAP2/capture.log" 2>&1
        rc=$?
        cat "$CAP2/capture.log"
        case "$rc" in
            0)
                # Each source is checked against its own sink and the other.
                for half in a b; do
                    mkdir -p "$CAP2/$half" || test_result_finish FAIL "Cannot create $CAP2/$half"
                    cp "$CAP2/$1.bin" "$CAP2/$2.bin" "$CAP2/$half/" || test_result_finish FAIL "Cannot copy the captures to $CAP2/$half"
                done
                awk -v n="$3" '$1 == n' "$CAP2/sources.txt" >"$CAP2/a/sources.txt"
                awk -v n="$4" '$1 == n' "$CAP2/sources.txt" >"$CAP2/b/sources.txt"
                w_ok=1
                check_capture "$CAP2/a" "$1" "$2" || w_ok=0
                check_capture "$CAP2/b" "$2" "$1" || w_ok=0
                coresight_capture_window "$WINDOWS" two-sinks "$1+$2 two-sinks loops=$loops" "$W2" \
                    "$(cat "$CAP2/$1.bin" "$CAP2/$2.bin" 2>/dev/null | wc -c | tr -d ' ')" "$w_ok"
                ;;
            4) test_result_record SKIP "The two-sink capture did not run: $(tail -n 1 "$CAP2/capture.log")" ;;
            *) test_result_record FAIL "The parallel capture into $1 and $2 failed: $(tail -n 1 "$CAP2/capture.log"), see $CAP2" ;;
        esac
    fi
fi

for entry in $CC_SILENT; do
    solo_check "${entry%%:*}" "${entry#*:}" "$OUT_DIR/solo-${entry%%:*}"
done
coresight_idle_release_all "$IDLE_RESTORE" ||
    test_result_record FAIL "Could not restore the cpuidle states recorded in $IDLE_RESTORE"

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    if coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log" ||
        [ -s "$OUT_DIR/kernel-known-issues.log" ]; then
        coresight_tmc_ready_report "$OUT_DIR/kernel-faults.log" "$WINDOWS" "$OUT_DIR" "concurrent captures" "$OUT_DIR/kernel-known-issues.log"
    fi
else
    log_warn "Kernel log is unavailable, trace driver messages during the captures were not checked"
fi

test_result_finish
