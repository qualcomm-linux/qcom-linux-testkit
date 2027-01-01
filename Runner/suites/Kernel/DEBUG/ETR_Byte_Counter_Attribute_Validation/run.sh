#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate the irq_enabled<port> ABI of the CTCU byte counter: read back of 0
# and 1, refusal of invalid values, refusal of a change while the byte counter
# is armed, no interrupts with irq_enabled=0, and no byte counter for an ETR
# buffer below the 1 MiB minimum.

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

TESTNAME="ETR_Byte_Counter_Attribute_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DURATION=5

usage() {
    cat <<EOF
Usage: $0 [options]

  --duration N       traced seconds per run (default 5)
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
        --duration)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--duration needs a value"
            DURATION=$2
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


bc_common_setup
ATTR="$BC_CTCU/irq_enabled$BC_PORT"
BIG=16777216
SMALL=1044480

# A1 read back of both values, in both directions.
a1=1
for v in 0 1 0 1; do
    bc_set "$ATTR" "$v" || a1=0
done
if [ "$a1" -eq 1 ]; then
    test_result_record PASS "irq_enabled$BC_PORT accepts 0 and 1 in both directions and reads each back"
else
    test_result_record FAIL "irq_enabled$BC_PORT did not read back a written 0 or 1 while no trace was enabled"
fi
bc_set "$ATTR" 0 || true

# A2 invalid values are refused and leave the value alone.
a2=1
for v in x abc; do
    before=$(cat "$ATTR" 2>/dev/null)
    if err=$(bc_try_write "$ATTR" "$v"); then
        log_info "[sysfs] irq_enabled$BC_PORT <- $v: accepted, reads back $(cat "$ATTR" 2>/dev/null)"
        a2=0
    else
        log_info "[sysfs] irq_enabled$BC_PORT <- $v: refused ($err), reads back $(cat "$ATTR" 2>/dev/null)"
        [ "$(cat "$ATTR" 2>/dev/null)" = "$before" ] || a2=0
    fi
done
if [ "$a2" -eq 1 ]; then
    test_result_record PASS "irq_enabled$BC_PORT refuses non-numeric values and keeps its value"
else
    test_result_record FAIL "irq_enabled$BC_PORT accepted a non-numeric value or changed on a refused write"
fi

# Control: armed with a buffer of 16 MiB the byte counter raises interrupts.
bc_window_run control "$BIG" 1 "$DURATION" || test_result_finish FAIL "The control trace could not be enabled"
if [ "$BC_BYTES" -lt $((BC_THR * 2)) ]; then
    log_info "[control] only $BC_BYTES bytes in ${DURATION}s, fewer than two blocks of $BC_THR bytes: one longer control run of $((DURATION * BC_EXTEND))s"
    coresight_sink_drain "$BC_ETR" /dev "$BC_OUT"
    bc_window_run control-long "$BIG" 1 $((DURATION * BC_EXTEND)) || test_result_finish FAIL "The longer control trace could not be enabled"
fi
control_irq=$BC_IRQ
control_bytes=$BC_BYTES
if [ "$control_bytes" -ge $((BC_THR * 2)) ] && [ "$control_irq" -gt 0 ]; then
    test_result_record PASS "Control with irq_enabled=1 and a $BIG byte buffer: $control_irq interrupts for $control_bytes bytes"
    control_ok=1
elif [ "$control_bytes" -lt $((BC_THR * 2)) ]; then
    test_result_record FAIL "$(bc_few_bytes_reason control); the irq_enabled=0 and below-1-MiB no-interrupt checks were not run"
    control_ok=0
else
    test_result_record FAIL "Control with irq_enabled=1 and a $BIG byte buffer raised no CTCU interrupt for $control_bytes bytes, see Interrupt_Validation"
    control_ok=0
fi

# A3 a change is refused while the byte counter is armed.
if bc_trace_on "$BIG" 1 "$BC_OUT"; then
    a3=1
    for v in 0 1; do
        if err=$(bc_try_write "$ATTR" "$v") && [ "$v" = 0 ]; then
            log_info "[sysfs] irq_enabled$BC_PORT <- $v while armed: accepted, reads back $(cat "$ATTR" 2>/dev/null)"
            a3=0
        else
            log_info "[sysfs] irq_enabled$BC_PORT <- $v while armed: ${err:-accepted as no change}, reads back $(cat "$ATTR" 2>/dev/null)"
        fi
    done
    [ "$(cat "$ATTR" 2>/dev/null)" = 1 ] || a3=0
    if [ "$a3" -eq 1 ]; then
        test_result_record PASS "irq_enabled$BC_PORT=0 is refused while the byte counter is armed by an enabled trace path, the value stays 1"
    else
        test_result_record FAIL "irq_enabled$BC_PORT could be changed to 0 while the trace path was enabled and the byte counter armed (ABI: the value can't be changed while the byte-cntr is running)"
    fi
else
    test_result_record FAIL "The trace path for the armed-write check could not be enabled"
fi
bc_trace_off || test_result_record FAIL "The armed trace path could not be disabled"
coresight_sink_drain "$BC_ETR" /dev "$BC_OUT"
if bc_set "$ATTR" 0; then
    test_result_record PASS "irq_enabled$BC_PORT=0 is accepted again after the trace path was disabled"
else
    test_result_record FAIL "irq_enabled$BC_PORT=0 stayed refused after the trace path was disabled"
fi

if [ "$control_ok" -eq 1 ]; then
    bc_window_run disabled "$BIG" 0 "$DURATION" || test_result_finish FAIL "The irq_enabled=0 trace could not be enabled"
    if [ "$BC_BYTES" -eq 0 ]; then
        test_result_record FAIL "irq_enabled=0: no trace was read from $BC_DEV, the run proves nothing"
    elif [ "$BC_IRQ" -eq 0 ]; then
        test_result_record PASS "irq_enabled=0: $BC_BYTES bytes traced and no CTCU interrupt"
    else
        test_result_record FAIL "irq_enabled=0: $BC_IRQ CTCU interrupts for $BC_BYTES traced bytes, the byte counter must stay off"
    fi
    bc_window_run small "$SMALL" 1 "$DURATION" || test_result_finish FAIL "The small-buffer trace could not be enabled"
    if [ "$BC_BYTES" -eq 0 ]; then
        test_result_record FAIL "buffer_size $SMALL: no trace was read from $BC_DEV, the run proves nothing"
    elif [ "$BC_IRQ" -eq 0 ]; then
        test_result_record PASS "buffer_size $SMALL (below 1 MiB) with irq_enabled=1: $BC_BYTES bytes traced, no byte counter interrupt, the generic read is used"
    else
        test_result_record FAIL "buffer_size $SMALL (below 1 MiB, BYTE_CNTR_MIN_BUF_SIZE) with irq_enabled=1 raised $BC_IRQ CTCU interrupts, the byte counter must not start"
    fi
fi
bc_kernel_check "irq_enabled ABI"
test_result_finish
