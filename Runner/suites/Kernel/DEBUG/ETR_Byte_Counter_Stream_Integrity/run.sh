#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate that the byte-cntr read of a TMC-ETR loses no trace data across
# buffer switches: the streamed bytes plus the last buffer are whole formatter
# frames that decode to the source trace ID with an alignment synchronization
# packet, the driver reports no data overwrite and the bytes read cover the
# bytes the CTCU counted.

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

TESTNAME="ETR_Byte_Counter_Stream_Integrity"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

BUFFER_SIZE=0x100000
DURATION=10
WINDOW=524288
BC_TOL_PCT=30
BC_TOL_ABS=2

usage() {
    cat <<EOF
Usage: $0 [options]

  --buffer-size V    ETR buffer size, at least 1 MiB; the default switches buffers often (default 0x100000)
  --duration N       traced seconds (default 10)
  --window N         bytes decoded at the start and end of the stream (default 524288)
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
        --window)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--window needs a value"
            WINDOW=$2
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
bc_size --buffer-size "$BUFFER_SIZE"
BUFFER_SIZE=$BC_SIZE_OUT
bc_num --duration "$DURATION"
bc_num --window "$WINDOW"
bc_num --tolerance-pct "$BC_TOL_PCT"
bc_num --abs-tolerance "$BC_TOL_ABS"


if [ "$BUFFER_SIZE" -lt 1048576 ]; then
    test_result_finish FAIL "--buffer-size $BUFFER_SIZE is below 1 MiB, the driver starts no byte counter below it"
fi
bc_common_setup
bc_stream_run integrity "$BUFFER_SIZE" "$DURATION"
rc=$?
case "$rc" in
    0) ;;
    3) test_result_finish FAIL "The byte-cntr read of $BC_DEV was refused ($BC_RES) with irq_enabled$BC_PORT=1 and buffer_size $BUFFER_SIZE" ;;
    4) test_result_finish FAIL "The byte-cntr reader did not reach end of file after the trace stopped (still blocked 20 s after the stop, or its own deadline expired first), reader: $BC_RES" ;;
    5) test_result_finish FAIL "A byte-cntr read of $BC_DEV failed: $BC_RES" ;;
    *) test_result_finish FAIL "The trace path through ${BC_ETR##*/} could not be enabled" ;;
esac
if [ "$BC_BYTES" -eq 0 ]; then
    test_result_finish FAIL "No trace data was read from $BC_DEV although ${BC_SRC##*/} ran a workload on CPU $BC_CPU"
fi
if [ "$BC_STREAM_BYTES" -gt 0 ]; then
    test_result_record PASS "The byte-cntr read streamed $BC_STREAM_BYTES bytes while the trace was running"
else
    test_result_record FAIL "The byte-cntr read returned no data while the trace was running, only the last buffer ($BC_TAIL_BYTES bytes) was readable"
fi
if [ "$BC_BYTES" -ge "$BUFFER_SIZE" ]; then
    test_result_record PASS "$BC_BYTES bytes read exceed the $BUFFER_SIZE byte buffer, so the stream crossed at least one buffer switch"
else
    log_warn "Only $BC_BYTES bytes were read for a $BUFFER_SIZE byte buffer, no full buffer switch was proven, raise --duration"
fi
if [ $((BC_STREAM_BYTES % 16)) -eq 0 ] && [ $((BC_TAIL_BYTES % 16)) -eq 0 ]; then
    test_result_record PASS "Streamed ($BC_STREAM_BYTES) and last-buffer ($BC_TAIL_BYTES) bytes are whole 16-byte formatter frames"
else
    test_result_record FAIL "Streamed ($BC_STREAM_BYTES) or last-buffer ($BC_TAIL_BYTES) bytes are not a multiple of the 16-byte formatter frame, data was cut or lost at a buffer switch"
fi
if kernel_log_since "$BC_KLOG_MARK" "$BC_OUT/kernel-during-test.log" && grep -F 'Data overwrite happened' "$BC_OUT/kernel-during-test.log" >"$BC_OUT/overwrite.log"; then
    log_file_with_label "data-overwrite" "$BC_OUT/overwrite.log" 10
    test_result_record FAIL "The driver reported 'Data overwrite happened': the reader fell behind and trace data was overwritten"
else
    test_result_record PASS "The driver reported no data overwrite"
fi
if cap_detail=$(coresight_source_window_check "$BC_RUN_DIR" "$WINDOW"); then
    test_result_record PASS "The stream decodes to the source trace ID: $cap_detail"
else
    test_result_record FAIL "The stream holds no decodable trace from ${BC_SRC##*/}: $cap_detail, see $BC_RUN_DIR"
fi
bc_count_check integrity
case $? in
    0) test_result_record PASS "$BC_IRQ CTCU interrupts counted for $BC_BYTES bytes read, the read covers the counted bytes" ;;
    2) test_result_record FAIL "$(bc_few_bytes_reason integrity)" ;;
    3)
        if [ "$BC_OW_COUNT" -eq 0 ]; then
            test_result_record FAIL "The last buffer wrapped after the last switch: it came back full ($BC_TAIL_BYTES bytes) and the CTCU counted $BC_IRQ interrupts for $BC_BYTES bytes read, about $((BC_IRQ * BC_THR - BC_BYTES)) bytes were lost"
        else
            log_warn "Interrupt cross-check: $BC_IRQ interrupts for $BC_BYTES bytes read, above the range by the data loss already recorded as FAIL above"
        fi
        ;;
    *)
        lost=$(((BC_IRQ * BC_THR) - BC_BYTES))
        if [ "$lost" -gt $((BC_THR * BC_TOL_ABS)) ] && [ $((lost * 100)) -gt $((BC_IRQ * BC_THR * BC_TOL_PCT)) ]; then
            test_result_record FAIL "The CTCU counted $((BC_IRQ * BC_THR)) bytes ($BC_IRQ interrupts) but only $BC_BYTES bytes were read, about $lost bytes are missing"
        else
            log_warn "Interrupt count outside the expected range, but the read covers the counted bytes ($BC_IRQ interrupts for $BC_BYTES bytes), see Interrupt_Validation"
        fi
        ;;
esac
bc_kernel_check "stream integrity"
test_result_finish
