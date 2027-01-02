#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Debug build validation of STM packet sequence integrity through an ETR: N
# numbered messages are written to the STM class device, the ETR system
# memory buffer is read back, the STM trace ID is de-formatted and the STPv2
# stream decoded by stp_sequence.py. Every number 1..N must arrive exactly
# once and in order.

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

TESTNAME="ETR-STM-Packet-Sequence-Integrity"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0
CS_ROOT="${CS_ROOT:-/sys/bus/coresight/devices}"
DEV_ROOT="${DEV_ROOT:-/dev}"
DECODER="$SCRIPT_DIR/stp_sequence.py"

COUNTS="1000 100"
SINK_SEL=""
BUFFER_SIZE=0x400000
MAX_BUFFER_SIZE=0x4000000

usage() {
    cat <<EOF2
Usage: $0 [options]

  --counts "N [N...]"   Numbered messages written and checked, one capture per
                        number (default "$COUNTS")
  --sink NAME           ETR to capture into (default tmc_etr0 when the STM
                        reaches it, else the first ETR the STM reaches)
  --buffer-size BYTES   Initial ETR buffer size (default $BUFFER_SIZE); a
                        capture that fills it is repeated with twice the size
  --max-buffer-size B   Largest buffer tried (default $MAX_BUFFER_SIZE)
  -h, --help            This text
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --counts|--sink|--buffer-size|--max-buffer-size)
            [ "$#" -ge 2 ] || test_result_finish FAIL "Option $1 needs a value"
            case "$1" in
                --counts) COUNTS=$2 ;;
                --sink) SINK_SEL=$2 ;;
                --buffer-size) BUFFER_SIZE=$2 ;;
                --max-buffer-size) MAX_BUFFER_SIZE=$2 ;;
            esac
            shift 2
            ;;
        -h|--help)
            usage
            test_result_finish SKIP "Usage requested, nothing was tested"
            ;;
        *)
            usage >&2
            test_result_finish FAIL "Unknown option: $1"
            ;;
    esac
done

[ -n "$COUNTS" ] || test_result_finish FAIL "--counts needs at least one number"
for c in $COUNTS; do
    case "$c" in
        ''|*[!0-9]*|0) test_result_finish FAIL "--counts entries must be positive numbers, got '$c'" ;;
    esac
done
case "$SINK_SEL" in
    *[!A-Za-z0-9_.-]*) test_result_finish FAIL "--sink must be a CoreSight sink name, got '$SINK_SEL'" ;;
esac
PAGE_SIZE=$(getconf PAGESIZE 2>/dev/null || printf '4096\n')
for spec in "buffer-size:$BUFFER_SIZE" "max-buffer-size:$MAX_BUFFER_SIZE"; do
    v=${spec#*:}
    case "$v" in
        0x*|0X*)
            case "${v#0[xX]}" in
                ''|*[!0-9a-fA-F]*) test_result_finish FAIL "--${spec%%:*} must be a decimal or 0x hex byte count, got '$v'" ;;
            esac
            ;;
        ''|*[!0-9]*) test_result_finish FAIL "--${spec%%:*} must be a decimal or 0x hex byte count, got '$v'" ;;
    esac
    if [ $((v)) -le 0 ] || [ $((v % PAGE_SIZE)) -ne 0 ]; then
        test_result_finish FAIL "--${spec%%:*} $v must be a positive multiple of the $PAGE_SIZE-byte page size"
    fi
done
if [ $((MAX_BUFFER_SIZE)) -lt $((BUFFER_SIZE)) ]; then
    test_result_finish FAIL "--max-buffer-size $MAX_BUFFER_SIZE is smaller than --buffer-size $BUFFER_SIZE"
fi

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk od cat readlink wc python3; then
    test_result_finish SKIP "Image-provided utilities for the STP decode are unavailable (awk od cat readlink wc python3)"
fi
[ -r "$DECODER" ] || test_result_finish FAIL "Bundled STP decoder $DECODER is missing"
if [ ! -d "$CS_ROOT" ]; then
    reason=$(coresight_bus_absent_reason)
    case $? in
        1) test_result_finish FAIL "$reason" ;;
        *) test_result_finish SKIP "$reason" ;;
    esac
fi
[ "$(id -u)" -eq 0 ] || test_result_finish SKIP "Enabling CoreSight sources needs root"
ensure_reasonable_clock
wait_for_time_sync || log_info "Clock not synchronized; only monotonic time is used for durations"

OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Selection: counts='$COUNTS' sink='${SINK_SEL:-auto}' buffer=$BUFFER_SIZE max=$MAX_BUFFER_SIZE decoder=$DECODER python=$(python3 --version 2>&1)"
ETR_RESTORE="$OUT_DIR/etr-restore.txt"
STM_STATE="$OUT_DIR/stm-state.txt"
IDLE_RESTORE="$OUT_DIR/cpuidle-restore.txt"
STM_ATTRS="$OUT_DIR/stm-attrs.txt"
: >"$ETR_RESTORE" || test_result_finish FAIL "Cannot write $ETR_RESTORE"
: >"$STM_STATE" || test_result_finish FAIL "Cannot write $STM_STATE"

cleanup() {
    cleanup_rc=0
    coresight_idle_release_all "$IDLE_RESTORE" || cleanup_rc=1
    if ! coresight_etr_restore_buffers "$ETR_RESTORE"; then
        log_fail "Could not restore the ETR buffer settings recorded in $ETR_RESTORE"
        cleanup_rc=1
    fi
    if ! coresight_restore_attrs "$STM_ATTRS"; then
        log_fail "Could not restore the STM port settings recorded in $STM_ATTRS"
        cleanup_rc=1
    fi
    if ! coresight_stm_release "$STM_STATE"; then
        log_warn "The STP policy or module set up for the STM could not be fully removed"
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
trap 'test_result_finish FAIL "ETR STM sequence validation interrupted, inspect $OUT_DIR"' HUP INT TERM

LOG_MARK=$(kernel_log_mark || printf '0\n')

STM=$(coresight_stm_device "$CS_ROOT") ||
    test_result_finish SKIP "No CoreSight STM with an STM class character device under $CS_ROOT"
coresight_stm_prepare "$STM" "$STM_STATE" 2>"$OUT_DIR/stm-prepare.err"
case $? in
    0) log_info "STM $STM accepts writes through $DEV_ROOT/$STM" ;;
    4) test_result_finish SKIP "STM $STM cannot be used: $(cat "$OUT_DIR/stm-prepare.err")" ;;
    *) test_result_finish FAIL "STM $STM cannot be written: $(cat "$OUT_DIR/stm-prepare.err")" ;;
esac

# Make sure the stimulus ports carry data: STMSPER (port_enable) must enable
# every port and STMSPSCR (port_select) must not restrict the group, as the
# STM-Trace-Marker suite does before it traces (port_enable 0xffffffff).
: >"$STM_ATTRS" || test_result_finish FAIL "Cannot write $STM_ATTRS"
for stm_attr in port_select:0 port_enable:0xffffffff hwevent_enable:0; do
    stm_an=${stm_attr%%:*}
    stm_av=${stm_attr#*:}
    [ -e "$CS_ROOT/$STM/$stm_an" ] || {
        log_info "STM attribute $stm_an is absent, left alone"
        continue
    }
    stm_old=$(cat "$CS_ROOT/$STM/$stm_an" 2>/dev/null || printf '?')
    coresight_save_attr "$STM_ATTRS" "$CS_ROOT/$STM/$stm_an" || log_warn "Cannot record $stm_an, it will not be restored"
    if coresight_try_write "$CS_ROOT/$STM/$stm_an" "$stm_av" "$OUT_DIR/stm-attr.err"; then
        log_info "STM $stm_an: $stm_old -> $stm_av, reads back $(cat "$CS_ROOT/$STM/$stm_an" 2>/dev/null)"
    else
        log_warn "STM $stm_an write of $stm_av rejected ($(tr '\n' ' ' <"$OUT_DIR/stm-attr.err")), value stays $stm_old"
    fi
done

# A TMC control unit (qcom,<soc>-ctcu) filters the trace IDs each ETR accepts.
# When the DT declares one that is not registered, the ETR drops the STM trace ID
# and holds only formatter padding, so load coresight_ctcu first.
log_info "TMC control unit check: DT compatible qcom,<soc>-ctcu, registered $CS_ROOT/ctcu*, else modprobe coresight_ctcu"
coresight_ctcu_prepare "$CS_ROOT" >"$OUT_DIR/ctcu.txt"
CTCU_STATE=$(head -n 1 "$OUT_DIR/ctcu.txt")
log_info "TMC control unit: $CTCU_STATE"

# ETR choice: the STM must reach it.
stm_real=$(CDPATH='' cd "$CS_ROOT/$STM" && pwd -P) || test_result_finish FAIL "Cannot resolve $CS_ROOT/$STM"
cands=""
etr_list=$(coresight_etr_devices "$CS_ROOT")
for etr in $etr_list; do
    name=${etr##*/}
    [ -c "$DEV_ROOT/$name" ] || continue
    if [ -n "$SINK_SEL" ] && [ "$SINK_SEL" != "$name" ]; then
        continue
    fi
    cands="$cands $name"
done
if [ -n "$SINK_SEL" ] && [ -z "$cands" ]; then
    test_result_finish FAIL "--sink $SINK_SEL is not an ETR with a character device (ETRs: $(printf '%s' "$etr_list" | tr '\n' ' '))"
fi
[ -n "$cands" ] || test_result_finish SKIP "No TMC-ETR (buf_modes_available) with a character device under $CS_ROOT"
ordered=""
case " $cands " in
    *" tmc_etr0 "*) ordered="tmc_etr0" ;;
esac
for name in $cands; do
    [ "$name" = tmc_etr0 ] || ordered="$ordered $name"
done
SINK=""
for name in $ordered; do
    want=$(CDPATH='' cd "$CS_ROOT/$name" && pwd -P) || continue
    if coresight_find_sink "$stm_real" "$DEV_ROOT" "" "$want" >/dev/null 2>&1; then
        SINK=$name
        break
    fi
    log_info "STM $STM has no output path to $name"
done
[ -n "$SINK" ] || test_result_finish SKIP "STM $STM reaches none of the ETRs:$cands"
log_info "STM $STM routed to $SINK, buffer modes: $(cat "$CS_ROOT/$SINK/buf_modes_available" 2>/dev/null), preferred: $(cat "$CS_ROOT/$SINK/buf_mode_preferred" 2>/dev/null)"

coresight_idle_hold_all "$IDLE_RESTORE"
[ "$?" -ne 1 ] || test_result_finish FAIL "Could not hold every online CPU out of power-down idle, see $IDLE_RESTORE"

# run_case <count>
# Capture <count> numbered STM messages into the ETR, repeating with a bigger
# buffer when the capture filled it, then decode and check the sequence.
run_case() {
    rc_count=$1
    rc_size=$((BUFFER_SIZE))
    rc_attempt=0
    rc_wrapped=0
    while :; do
        rc_attempt=$((rc_attempt + 1))
        rc_dir="$OUT_DIR/n$rc_count-try$rc_attempt"
        mkdir -p "$rc_dir" || test_result_finish FAIL "Cannot create $rc_dir"
        if ! coresight_etr_set_buffer "$CS_ROOT/$SINK" "$rc_size" "$ETR_RESTORE"; then
            test_result_record FAIL "$SINK rejected buffer_size=$rc_size for the $rc_count-message case"
            return 1
        fi
        rc_cap=$(coresight_sink_capacity "$CS_ROOT/$SINK") || rc_cap=0
        log_info "[n=$rc_count try $rc_attempt] $rc_count messages through $DEV_ROOT/$STM into $SINK, buffer $rc_cap bytes"
        rc_t0=$(get_monotonic_seconds)
        coresight_multi_capture "$CS_ROOT" "$DEV_ROOT" "$rc_dir" "$CS_ROOT/$SINK" "$STM" 0 "$rc_count" >"$rc_dir/capture.log" 2>&1
        rc_rc=$?
        cat "$rc_dir/capture.log"
        case "$rc_rc" in
            0) ;;
            4)
                test_result_record SKIP "The $rc_count-message capture did not run: $(tail -n 1 "$rc_dir/capture.log")"
                return 0
                ;;
            *)
                test_result_record FAIL "The $rc_count-message capture into $SINK failed: $(tail -n 1 "$rc_dir/capture.log"), see $rc_dir"
                return 1
                ;;
        esac
        rc_bytes=$(wc -c <"$rc_dir/$SINK.bin" | tr -d ' ')
        log_info "[n=$rc_count try $rc_attempt] STM writer result (bytes written, reopen note): $(tr '\n' ';' <"$rc_dir/stm-written.txt" 2>/dev/null)"
        log_info "[n=$rc_count try $rc_attempt] workers (pid status): $(tr '\n' ';' <"$rc_dir/workers.txt" 2>/dev/null)"
        coresight_log_tmc "$CS_ROOT" "n=$rc_count after capture"
        coresight_log_hex "n=$rc_count $SINK capture" "$rc_dir/$SINK.bin" 128
        log_info "[n=$rc_count try $rc_attempt] captured $rc_bytes bytes in $(($(get_monotonic_seconds) - rc_t0)) s (buffer $rc_cap)"
        if [ "$rc_cap" -gt 0 ] && [ "$rc_bytes" -ge "$rc_cap" ]; then
            if [ "$rc_size" -lt $((MAX_BUFFER_SIZE)) ]; then
                rc_size=$((rc_size * 2))
                if [ "$rc_size" -gt $((MAX_BUFFER_SIZE)) ]; then
                    rc_size=$((MAX_BUFFER_SIZE))
                fi
                log_info "[n=$rc_count] the capture filled the $rc_cap-byte buffer and wrapped; repeating with $rc_size bytes"
                : >"$rc_dir/$SINK.bin"
                continue
            fi
            rc_wrapped=1
            log_info "[n=$rc_count] the capture still fills the largest buffer ($rc_cap bytes), the oldest messages may be overwritten"
        fi
        break
    done
    rc_id=$(awk -v s="$STM" '$1 == s { print $2 }' "$rc_dir/sources.txt")
    case "$rc_id" in
        ''|-|*[!0-9]*)
            test_result_record FAIL "STM $STM reported no numeric trace ID while enabled (sources: $(tr '\n' ';' <"$rc_dir/sources.txt"))"
            return 1
            ;;
    esac
    coresight_frame_decode "$rc_dir/$SINK.bin" ids >"$rc_dir/ids.txt" 2>/dev/null || true
    log_info "[n=$rc_count] trace IDs in the capture (id bytes):"
    log_file_with_label "ids-n$rc_count" "$rc_dir/ids.txt" 20
    : >"$rc_dir/stm.stream"
    coresight_frame_decode "$rc_dir/$SINK.bin" ids "$rc_id" 0 "$rc_dir/stm.stream" >/dev/null 2>&1 || true
    log_info "[n=$rc_count] STM trace ID $rc_id: $(wc -l <"$rc_dir/stm.stream" | tr -d ' ') de-formatted bytes"
    rc_stm_bytes=$(wc -l <"$rc_dir/stm.stream" | tr -d ' ')
    if [ "$rc_stm_bytes" -eq 0 ]; then
        log_info "[n=$rc_count] no formatter frame of trace ID $rc_id in the $rc_bytes captured bytes although $(head -n 1 "$rc_dir/stm-written.txt" 2>/dev/null) bytes were written to /dev/$STM; STM sysfs: enable_source=$(cat "$CS_ROOT/$STM/enable_source" 2>/dev/null) traceid=$(cat "$CS_ROOT/$STM/traceid" 2>/dev/null)"
    fi
    log_info "[n=$rc_count] python3 $DECODER $rc_dir/stm.stream --count $rc_count"
    rc_wflag=""
    if [ "$rc_wrapped" -eq 1 ]; then
        rc_wflag="--wrapped"
    fi
    python3 "$DECODER" "$rc_dir/stm.stream" --count "$rc_count" $rc_wflag >"$rc_dir/decode.txt" 2>&1
    rc_dec=$?
    cat "$rc_dir/decode.txt"
    log_info "[n=$rc_count] decoder status $rc_dec"
    rc_note=$(sed -n '/^stp:/p;/^expected=/p' "$rc_dir/decode.txt" | tr '\n' ';')
    case "$rc_dec" in
        0)
            test_result_record PASS "STM messages 1..$rc_count each arrived exactly once and in order through $SINK, trace ID $rc_id ($rc_note)"
            ;;
        3)
            if [ "$rc_wrapped" -eq 1 ]; then
                test_result_record SKIP "The $rc_count-message capture wrapped the largest buffer ($MAX_BUFFER_SIZE bytes) and lost only the oldest messages ($(grep '^result=' "$rc_dir/decode.txt")), the kept tail is in order; raise --max-buffer-size"
            else
                test_result_record FAIL "The first messages are missing although $SINK did not fill its $rc_cap-byte buffer: $(grep '^lost_numbers=' "$rc_dir/decode.txt") ($rc_note)"
            fi
            ;;
        1)
            test_result_record FAIL "STM sequence broken for $rc_count messages into $SINK: $(sed -n '/^lost_numbers=/p;/^duplicated_numbers=/p;/^first_out_of_order=/p' "$rc_dir/decode.txt" | tr '\n' ' ')($rc_note), see $rc_dir"
            ;;
        *)
            if [ "$rc_stm_bytes" -eq 0 ]; then
                test_result_record FAIL "$SINK holds no data of STM trace ID $rc_id for $rc_count messages ($(head -n 1 "$rc_dir/stm-written.txt" 2>/dev/null) bytes written to /dev/$STM, $rc_bytes bytes captured, trace IDs seen: $(tr '\n' ';' <"$rc_dir/ids.txt" 2>/dev/null); TMC control unit: $CTCU_STATE), see $rc_dir"
                return 1
            fi
            test_result_record FAIL "The STP stream of trace ID $rc_id in $SINK cannot be decoded for $rc_count messages: $(grep '^result=' "$rc_dir/decode.txt"), captured $rc_bytes bytes, see $rc_dir"
            ;;
    esac
}

for n in $COUNTS; do
    run_case "$n"
done

if kernel_log_since "$LOG_MARK" "$OUT_DIR/kernel-during-test.log"; then
    klines=$(wc -l <"$OUT_DIR/kernel-during-test.log" | tr -d ' ')
    log_info "CoreSight kernel fault scan: source kernel log after mark '$LOG_MARK' (kernel_log_since), $klines line(s) read; counted: fault blocks (WARNING/BUG/Oops) naming coresight|tmc_|etm4|etm_|ete_|stm_|tpdm|tpda|tnoc|ctcu|funnel|replicator, and 'coresight <dev>: ...error|fail|timeout|unable' messages; benign: /$CORESIGHT_KNOWN_FAULT_REGEX/ ($CORESIGHT_KNOWN_FAULT_ISSUE)"
    coresight_kernel_faults "$OUT_DIR/kernel-during-test.log" "$OUT_DIR/kernel-faults.log" "$OUT_DIR/kernel-known-issues.log"
    kfault_rc=$?
    kbenign=$(wc -l <"$OUT_DIR/kernel-known-issues.log" 2>/dev/null | tr -d ' ')
    kcounted=$(wc -l <"$OUT_DIR/kernel-faults.log" 2>/dev/null | tr -d ' ')
    log_file_with_label "kernel-benign (known issue $CORESIGHT_KNOWN_FAULT_ISSUE)" "$OUT_DIR/kernel-known-issues.log" 20
    log_file_with_label "kernel-counted (CoreSight fault rule)" "$OUT_DIR/kernel-faults.log" 40
    log_info "CoreSight kernel fault scan summary: collected=$klines benign=${kbenign:-0} counted=${kcounted:-0}"
    if [ "$kfault_rc" -eq 0 ]; then
        test_result_record FAIL "CoreSight kernel faults during the captures (${kcounted:-0} lines, first counted: $(head -n 1 "$OUT_DIR/kernel-faults.log"))"
    else
        log_info "No CoreSight kernel fault in the capture window"
    fi
else
    log_warn "Kernel log is unavailable, trace driver messages during the captures were not checked"
fi

test_result_finish
