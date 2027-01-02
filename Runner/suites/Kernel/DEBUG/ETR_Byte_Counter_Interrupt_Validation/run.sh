#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the CTCU byte counter of a TMC-ETR: with irq_enabled set and an ETR
# buffer of at least 1 MiB the CTCU raises one interrupt per buffer_size / 20
# bytes entering the ETR, so the CTCU interrupt count in /proc/interrupts must
# grow by bytes_read / (buffer_size / 20) within tolerance. The bytes are read
# through the byte-cntr read of /dev/tmc_etrN while the trace runs.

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

TESTNAME="ETR_Byte_Counter_Interrupt_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

BUFFER_SIZES="0x100000 0x1000000"
DURATION=8
BC_TOL_PCT=30
BC_TOL_ABS=2

usage() {
    cat <<EOF
Usage: $0 [options]

  --buffer-sizes V   space separated ETR buffer sizes, each at least 1 MiB (default "0x100000 0x1000000")
  --duration N       traced seconds per buffer size (default 8)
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
        --buffer-sizes)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--buffer-sizes needs a value"
            BUFFER_SIZES=$2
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
bc_num --duration "$DURATION"
bc_num --tolerance-pct "$BC_TOL_PCT"
bc_num --abs-tolerance "$BC_TOL_ABS"


bc_common_setup
checked=0
for size in $BUFFER_SIZES; do
    bc_size --buffer-sizes "$size"
    size=$BC_SIZE_OUT
    if [ "$size" -lt 1048576 ]; then
        test_result_finish FAIL "--buffer-sizes entry $size is below 1 MiB, the driver starts no byte counter below it (see Attribute_Validation)"
    fi
    label="size-$size"
    bc_stream_checked "$label" "$size" "$DURATION"
    rc=$?
    case "$rc" in
        0) ;;
        3)
            test_result_record FAIL "$label: the byte-cntr read of $BC_DEV was refused ($BC_RES) although irq_enabled$BC_PORT=1, the path is enabled and buffer_size is $size"
            continue
            ;;
        4)
            test_result_record FAIL "$label: the byte-cntr reader did not reach end of file after the trace stopped (still blocked 20 s after the stop, or its own deadline expired first), reader: $BC_RES"
            continue
            ;;
        5)
            test_result_record FAIL "$label: a byte-cntr read of $BC_DEV failed: $BC_RES"
            continue
            ;;
        *)
            test_result_record FAIL "$label: the trace path through ${BC_ETR##*/} could not be enabled"
            continue
            ;;
    esac
    if [ "$BC_BYTES" -eq 0 ]; then
        test_result_record FAIL "$label: no trace data was read from $BC_DEV although ${BC_SRC##*/} ran a workload on CPU $BC_CPU"
        continue
    fi
    case "$BC_CC" in
        0)
            checked=$((checked + 1))
            test_result_record PASS "$label: $BC_IRQ CTCU interrupts for $BC_BYTES bytes at $BC_THR bytes per interrupt"
            ;;
        3)
            checked=$((checked + 1))
            test_result_record FAIL "$(bc_loss_reason "$label")"
            ;;
        2)
            checked=$((checked + 1))
            test_result_record FAIL "$(bc_few_bytes_reason "$label")"
            ;;
        *)
            checked=$((checked + 1))
            log_info "[$label] CTCU interrupt lines after the run:"
            bc_irq_lines | cut -c1-160
            test_result_record FAIL "$label: $BC_IRQ CTCU interrupts for $BC_BYTES bytes read, expected about $((BC_BYTES / BC_THR)) at $BC_THR bytes per interrupt (buffer_size $size / $BC_DIV)"
            ;;
    esac
done
bc_kernel_check "interrupt count"
if [ "$checked" -eq 0 ]; then
    test_result_finish_skip_unless_failed "No buffer size produced enough trace to compare the interrupt count with the bytes read"
fi
test_result_finish
