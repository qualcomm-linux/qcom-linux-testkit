#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# KPI of the CTCU byte counter of a TMC-ETR: CTCU interrupt rate, byte-cntr
# read throughput and bytes per interrupt for a fixed busy workload on one CPU
# trace source, with warm-up samples, median, minimum and maximum, and
# optional goals.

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

TESTNAME="ETR_Byte_Counter_Interrupt_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

SAMPLES=5
WARMUP=1
DURATION=8
BUFFER_SIZE=0x1000000
MIN_IRQ_RATE=0
MIN_KBPS=0
BC_TOL_PCT=30
BC_TOL_ABS=2

usage() {
    cat <<EOF
Usage: $0 [options]

  --samples N        measured samples (default 5)
  --warmup N         warm-up samples not reported (default 1)
  --duration N       traced seconds per sample (default 8)
  --buffer-size V    ETR buffer size, at least 1 MiB (default 0x1000000)
  --min-irq-rate N   optional goal: median interrupts per second, 0 none (default 0)
  --min-throughput-kbps N optional goal: median read throughput in kB/s, 0 none (default 0)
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
        --samples)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--samples needs a value"
            SAMPLES=$2
            shift 2
            ;;
        --warmup)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--warmup needs a value"
            WARMUP=$2
            shift 2
            ;;
        --duration)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--duration needs a value"
            DURATION=$2
            shift 2
            ;;
        --buffer-size)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--buffer-size needs a value"
            BUFFER_SIZE=$2
            shift 2
            ;;
        --min-irq-rate)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--min-irq-rate needs a value"
            MIN_IRQ_RATE=$2
            shift 2
            ;;
        --min-throughput-kbps)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--min-throughput-kbps needs a value"
            MIN_KBPS=$2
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
bc_num --samples "$SAMPLES"
bc_num --warmup "$WARMUP"
bc_num --duration "$DURATION"
bc_size --buffer-size "$BUFFER_SIZE"
BUFFER_SIZE=$BC_SIZE_OUT
bc_num --min-irq-rate "$MIN_IRQ_RATE"
bc_num --min-throughput-kbps "$MIN_KBPS"
bc_num --tolerance-pct "$BC_TOL_PCT"
bc_num --abs-tolerance "$BC_TOL_ABS"


if [ "$BUFFER_SIZE" -lt 1048576 ]; then
    test_result_finish FAIL "--buffer-size $BUFFER_SIZE is below 1 MiB, the driver starts no byte counter below it"
fi
[ "$SAMPLES" -ge 1 ] || test_result_finish FAIL "--samples must be at least 1"
bc_common_setup
mkdir -p "$PWD/results" || test_result_finish FAIL "Cannot create $PWD/results"
TABLE="$PWD/results/$TESTNAME.tsv"
printf 'sample\tbytes\tinterrupts\tms\tirq_per_s\tread_kB_per_s\tbytes_per_irq\tstream_bytes\tread_ms\ttrace_kB_per_s\n' >"$TABLE" ||
    test_result_finish FAIL "Cannot write $TABLE"
log_info "Workload: busy loop on CPU $BC_CPU traced by ${BC_SRC##*/} into ${BC_ETR##*/}, buffer $BUFFER_SIZE, block $(bc_threshold "$BUFFER_SIZE") bytes, debug build"
total=$((WARMUP + SAMPLES))
i=1
invalid=0
while [ "$i" -le "$total" ]; do
    bc_stream_checked "kpi-$i" "$BUFFER_SIZE" "$DURATION"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        test_result_record FAIL "Sample $i: the session failed (code $rc), the measurement is invalid: $(printf '%s' "${BC_RES:-}" | cut -c1-200)"
        invalid=1
        break
    fi
    cc=$BC_CC
    if [ "$cc" -eq 2 ]; then
        test_result_record FAIL "Sample $i: $(bc_few_bytes_reason "kpi-$i"), the sample is invalid"
        invalid=1
        break
    fi
    if [ "$cc" -eq 3 ]; then
        test_result_record FAIL "Sample $i: $(bc_loss_reason "kpi-$i"), the measurement is invalid"
        invalid=1
        break
    fi
    if [ "$cc" -eq 1 ]; then
        test_result_record FAIL "Sample $i: $BC_IRQ interrupts for $BC_BYTES bytes are not consistent with the block size $BC_THR, the measurement is invalid"
        invalid=1
        break
    fi
    # read_kB_per_s: bytes the byte-cntr read returned while streaming, over the
    # reader's open-to-EOF time; trace_kB_per_s: all trace (stream plus the last
    # buffer read after the stop) over the traced time, the source's trace rate.
    row=$(awk -v n="$i" -v b="$BC_BYTES" -v q="$BC_IRQ" -v ms="$BC_MS" -v sb="$BC_STREAM_BYTES" -v rms="$BC_READ_MS" 'BEGIN { if (rms <= 0) rms = ms; printf "%d\t%d\t%d\t%d\t%.2f\t%.2f\t%.0f\t%d\t%d\t%.2f\n", n, b, q, ms, q * 1000 / ms, sb / 1024 * 1000 / rms, (q > 0 ? b / q : 0), sb, rms, b / 1024 * 1000 / ms }')
    if [ "$i" -le "$WARMUP" ]; then
        log_info "warm-up sample (not reported): $row"
    else
        printf '%s\n' "$row" >>"$TABLE"
        log_info "sample: $row"
    fi
    i=$((i + 1))
done
if [ "$invalid" -eq 0 ]; then
    log_info "KPI table $TABLE (columns: sample bytes interrupts ms irq_per_s read_kB_per_s bytes_per_irq stream_bytes read_ms trace_kB_per_s):"
    cat "$TABLE"
    st=$(bc_stats "$TABLE" 5)
    rate_med=$(printf '%s\n' "$st" | awk '{ print $1 }')
    log_info "interrupt rate [1/s]: median=$rate_med min=$(printf '%s\n' "$st" | awk '{ print $2 }') max=$(printf '%s\n' "$st" | awk '{ print $3 }')"
    st=$(bc_stats "$TABLE" 6)
    kbps_med=$(printf '%s\n' "$st" | awk '{ print $1 }')
    log_info "byte-cntr read throughput [kB/s, streamed bytes over reader open-to-EOF time]: median=$kbps_med min=$(printf '%s\n' "$st" | awk '{ print $2 }') max=$(printf '%s\n' "$st" | awk '{ print $3 }')"
    st=$(bc_stats "$TABLE" 10)
    log_info "trace rate [kB/s, all trace over the traced time]: median=$(printf '%s\n' "$st" | awk '{ print $1 }') min=$(printf '%s\n' "$st" | awk '{ print $2 }') max=$(printf '%s\n' "$st" | awk '{ print $3 }')"
    st=$(bc_stats "$TABLE" 7)
    log_info "bytes per interrupt: median=$(printf '%s\n' "$st" | awk '{ print $1 }') min=$(printf '%s\n' "$st" | awk '{ print $2 }') max=$(printf '%s\n' "$st" | awk '{ print $3 }') (programmed block $(bc_threshold "$BUFFER_SIZE"))"
    if [ "$MIN_IRQ_RATE" -gt 0 ] && ! awk -v m="$rate_med" -v g="$MIN_IRQ_RATE" 'BEGIN { exit !(m >= g) }'; then
        test_result_record FAIL "Median interrupt rate $rate_med/s is below the goal of $MIN_IRQ_RATE/s"
    fi
    if [ "$MIN_KBPS" -gt 0 ] && ! awk -v m="$kbps_med" -v g="$MIN_KBPS" 'BEGIN { exit !(m >= g) }'; then
        test_result_record FAIL "Median byte-cntr read throughput $kbps_med kB/s (streamed bytes over the reader's open-to-EOF time) is below the goal of $MIN_KBPS kB/s"
    fi
    test_result_record PASS "$SAMPLES verified samples: median $rate_med interrupts/s and $kbps_med kB/s streamed through the byte-cntr read"
fi
bc_kernel_check "KPI"
test_result_finish
