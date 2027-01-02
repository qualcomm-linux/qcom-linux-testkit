#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the byte-cntr read of a TMC-ETR under overlapping clients and CPU
# load: while one reader streams, N clients open the node and N writers change
# irq_enabled at the same time. Every extra open must get EBUSY, every write
# must be refused, and the streaming reader keeps its data and its interrupt
# count.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_byte_cntr.sh"

TESTNAME="ETR_Byte_Counter_Interrupt_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

CLIENTS=auto
LOAD_CPUS=auto
BUFFER_SIZE=0x1000000
DURATION=10
BC_TOL_PCT=30
BC_TOL_ABS=2

usage() {
    cat <<EOF
Usage: $0 [options]

  --clients N|auto   overlapping open clients and attribute writers (default auto: one of each per online CPU)
  --load-cpus N|auto other CPUs kept busy during the run (default auto: every online CPU but the source CPU)
  --buffer-size V    ETR buffer size, at least 1 MiB (default 0x1000000)
  --duration N       traced seconds (default 10)
  --tolerance-pct N  accepted interrupt-count deviation in percent (default 30)
  --abs-tolerance N  accepted interrupt-count deviation in interrupts, if larger (default 2)
  --etr V            ETR device name (default the first ETR wired to the CTCU)
  --help             show this text
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --etr)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--etr needs a value"
            # shellcheck disable=SC2034 # Read by lib_byte_cntr.sh.
            BC_ETR_WANT=$2
            shift 2
            ;;
        --clients)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--clients needs a value"
            CLIENTS=$2
            shift 2
            ;;
        --load-cpus)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--load-cpus needs a value"
            LOAD_CPUS=$2
            shift 2
            ;;
        --buffer-size)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--buffer-size needs a value"
            BUFFER_SIZE=$2
            shift 2
            ;;
        --duration)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--duration needs a value"
            DURATION=$2
            shift 2
            ;;
        --tolerance-pct)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--tolerance-pct needs a value"
            BC_TOL_PCT=$2
            shift 2
            ;;
        --abs-tolerance)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--abs-tolerance needs a value"
            BC_TOL_ABS=$2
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
[ "$CLIENTS" = auto ] || bc_num --clients "$CLIENTS"
[ "$LOAD_CPUS" = auto ] || bc_num --load-cpus "$LOAD_CPUS"
bc_size --buffer-size "$BUFFER_SIZE"
BUFFER_SIZE=$BC_SIZE_OUT
bc_num --duration "$DURATION"
bc_num --tolerance-pct "$BC_TOL_PCT"
bc_num --abs-tolerance "$BC_TOL_ABS"


if [ "$BUFFER_SIZE" -lt 1048576 ]; then
    test_result_finish FAIL "--buffer-size $BUFFER_SIZE is below 1 MiB, the driver starts no byte counter below it"
fi
[ "$CLIENTS" = auto ] || [ "$CLIENTS" -ge 1 ] || test_result_finish FAIL "--clients must be at least 1"
bc_common_setup
ATTR="$BC_CTCU/irq_enabled$BC_PORT"
online_cpus=$(get_online_cpus | tr '\n' ' ')
nproc_n=0
other_cpus=""
for c in $online_cpus; do
    nproc_n=$((nproc_n + 1))
    [ "$c" = "$BC_CPU" ] || other_cpus="$other_cpus $c"
done
[ "$nproc_n" -ge 1 ] || nproc_n=1
log_info "Online CPUs (/sys/devices/system/cpu/online): ${online_cpus:-none read}"
if [ "$CLIENTS" = auto ]; then
    CLIENTS=$nproc_n
    log_info "--clients auto: $CLIENTS, one opener and one writer per online CPU"
fi
if [ "$LOAD_CPUS" = auto ]; then
    LOAD_CPUS=$((nproc_n - 1))
    log_info "--load-cpus auto: $LOAD_CPUS, every online CPU but source CPU $BC_CPU"
fi
log_info "Concurrency: $CLIENTS open clients and $CLIENTS attribute writers, $LOAD_CPUS load CPUs among online CPUs other than the source:${other_cpus:- none}, source CPU $BC_CPU"

conc_hook() {
    ch_dir=$1
    ch_pids=""
    ch_load=0
    for ch_cpu in $other_cpus; do
        [ "$ch_load" -lt "$LOAD_CPUS" ] || break
        cpu_load_start "$ch_cpu" || log_warn "Load on CPU $ch_cpu did not start"
        ch_load=$((ch_load + 1))
    done
    log_info "Load started on $ch_load CPU(s)"
    ch_i=1
    while [ "$ch_i" -le "$CLIENTS" ]; do
        log_info "[cmd] python3 $TOOLS/byte_cntr_client.py open $BC_DEV --hold 2"
        python3 "$TOOLS/byte_cntr_client.py" open "$BC_DEV" --hold 2 >"$ch_dir/open-$ch_i.result" 2>&1 &
        ch_pids="$ch_pids $!"
        (
            if bc_try_write "$ATTR" 0 >"$ch_dir/write-$ch_i.err"; then
                echo accepted >"$ch_dir/write-$ch_i.status"
            else
                echo refused >"$ch_dir/write-$ch_i.status"
            fi
        ) &
        ch_pids="$ch_pids $!"
        ch_i=$((ch_i + 1))
    done
    for ch_pid in $ch_pids; do
        wait "$ch_pid" 2>/dev/null || true
    done
}
BC_HOOK=conc_hook
bc_stream_checked concurrent "$BUFFER_SIZE" "$DURATION"
rc=$?
# shellcheck disable=SC2034 # Read by lib_byte_cntr.sh.
BC_HOOK=""
case "$rc" in
    0) ;;
    3) test_result_finish FAIL "The streaming reader's open of $BC_DEV was refused ($BC_RES)" ;;
    4) test_result_finish FAIL "While clients overlapped, the byte-cntr reader did not reach end of file after the trace stopped (still blocked 20 s after the stop, or its own deadline expired first), reader: $BC_RES" ;;
    5) test_result_finish FAIL "While clients overlapped, a byte-cntr read of $BC_DEV failed: $BC_RES" ;;
    *) test_result_finish FAIL "The trace path through ${BC_ETR##*/} could not be enabled" ;;
esac
# The contention checks apply to every session run, a repeated one too: an open
# let past EBUSY makes the reader lose trace, which repeats the session.
busy=0
other=0
other_in=""
accepted=0
accepted_in=""
sessions=0
for lbl in $BC_RUN_LABELS; do
    sessions=$((sessions + 1))
    dir="$BC_OUT/$lbl"
    s_other=0
    s_acc=0
    i=1
    while [ "$i" -le "$CLIENTS" ]; do
        r=$(cat "$dir/open-$i.result" 2>/dev/null)
        log_info "[$lbl] client $i open: ${r:-no result}"
        if [ "$(bc_kv "$r" open_err)" = EBUSY ]; then
            busy=$((busy + 1))
        else
            s_other=$((s_other + 1))
        fi
        st=$(cat "$dir/write-$i.status" 2>/dev/null)
        log_info "[$lbl] writer $i irq_enabled<-0: ${st:-no result} $(cat "$dir/write-$i.err" 2>/dev/null)"
        [ "$st" = refused ] || s_acc=$((s_acc + 1))
        i=$((i + 1))
    done
    if [ "$s_other" -gt 0 ]; then
        other=$((other + s_other))
        other_in="$other_in $lbl:$s_other"
    fi
    if [ "$s_acc" -gt 0 ]; then
        accepted=$((accepted + s_acc))
        accepted_in="$accepted_in $lbl:$s_acc"
    fi
done
if [ "$other" -eq 0 ]; then
    test_result_record PASS "All $busy overlapping opens of $BC_DEV in $sessions session(s) got EBUSY while the reader streamed"
else
    test_result_record FAIL "$other of $((CLIENTS * sessions)) overlapping opens of $BC_DEV in $sessions session(s) did not get EBUSY while a byte-cntr session was open (session:count$other_in), see $BC_OUT/<session>/open-*.result"
fi
if [ "$accepted" -eq 0 ]; then
    test_result_record PASS "All $((CLIENTS * sessions)) concurrent irq_enabled writes in $sessions session(s) were refused during the session"
else
    test_result_record FAIL "$accepted of $((CLIENTS * sessions)) concurrent irq_enabled<-0 writes in $sessions session(s) were not refused while the byte counter was running (session:count$accepted_in)"
fi
if [ "$BC_STREAM_BYTES" -gt 0 ]; then
    test_result_record PASS "The streaming reader kept its data under contention: $BC_STREAM_BYTES bytes streamed, $BC_TAIL_BYTES in the last buffer"
else
    test_result_record FAIL "The streaming reader received no data while clients overlapped, reader: $BC_RES"
fi
case "$BC_CC" in
    0) test_result_record PASS "CTCU interrupts match the bytes read under contention: $BC_IRQ for $BC_BYTES bytes" ;;
    2) test_result_record FAIL "$(bc_few_bytes_reason concurrent)" ;;
    3) test_result_record FAIL "$(bc_loss_reason concurrent) under contention" ;;
    *) test_result_record FAIL "CTCU interrupts $BC_IRQ do not match $BC_BYTES bytes at $BC_THR bytes per interrupt under contention" ;;
esac
bc_kernel_check "concurrent clients"
test_result_finish
