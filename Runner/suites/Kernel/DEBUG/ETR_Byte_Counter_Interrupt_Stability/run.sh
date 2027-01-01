#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Repeat the byte-cntr trace session ITERATIONS times and assert on every
# iteration that the reader streams data, the CTCU interrupt count follows the
# bytes read, the CTCU interrupt line and the driver stay present, no file
# descriptor leaks and the kernel logs no CoreSight fault.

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

TESTNAME="ETR_Byte_Counter_Interrupt_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

ITERATIONS=5
DURATION=5
BUFFER_SIZE=0x1000000
MAX_SLAB_KB=0
BC_TOL_PCT=30
BC_TOL_ABS=2

usage() {
    cat <<EOF
Usage: $0 [options]

  --iterations N     trace sessions (default 5)
  --duration N       traced seconds per iteration (default 5)
  --buffer-size V    ETR buffer size, at least 1 MiB (default 0x1000000)
  --max-slab-growth-kb N optional goal for SUnreclaim growth over the run in kB, 0 reports only (default 0)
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
        --iterations)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--iterations needs a value"
            ITERATIONS=$2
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
        --max-slab-growth-kb)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--max-slab-growth-kb needs a value"
            MAX_SLAB_KB=$2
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
bc_num --iterations "$ITERATIONS"
bc_num --duration "$DURATION"
bc_size --buffer-size "$BUFFER_SIZE"
BUFFER_SIZE=$BC_SIZE_OUT
bc_num --max-slab-growth-kb "$MAX_SLAB_KB"
bc_num --tolerance-pct "$BC_TOL_PCT"
bc_num --abs-tolerance "$BC_TOL_ABS"


if [ "$BUFFER_SIZE" -lt 1048576 ]; then
    test_result_finish FAIL "--buffer-size $BUFFER_SIZE is below 1 MiB, the driver starts no byte counter below it"
fi
[ "$ITERATIONS" -ge 1 ] || test_result_finish FAIL "--iterations must be at least 1"
bc_common_setup
fd0=$(find /proc/$$/fd -mindepth 1 2>/dev/null | wc -l | tr -d ' ')
mem0=$(meminfo_kb MemAvailable) || mem0=0
slab0=$(meminfo_kb SUnreclaim) || slab0=0
log_info "Baseline: fds=$fd0 MemAvailable=${mem0}kB SUnreclaim=${slab0}kB, $ITERATIONS iterations of ${DURATION}s"
log_info "iter | bytes | interrupts | expected | reader | fds | MemAvailable kB"
i=1
bad=0
while [ "$i" -le "$ITERATIONS" ]; do
    bc_stream_checked "iter-$i" "$BUFFER_SIZE" "$DURATION"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        test_result_record FAIL "Iteration $i/$ITERATIONS: the session failed (code $rc): $(printf '%s' "${BC_RES:-}" | cut -c1-200)"
        bad=1
        break
    fi
    cc=$BC_CC
    fds=$(find /proc/$$/fd -mindepth 1 2>/dev/null | wc -l | tr -d ' ')
    log_info "$i | $BC_BYTES | $BC_IRQ | $((BC_BYTES / BC_THR)) | stream=$BC_STREAM_BYTES | $fds | $(meminfo_kb MemAvailable)"
    if [ "$BC_STREAM_BYTES" -le 0 ]; then
        test_result_record FAIL "Iteration $i/$ITERATIONS: the byte-cntr reader streamed no data"
        bad=1
        break
    fi
    if [ "$cc" -eq 2 ]; then
        test_result_record FAIL "Iteration $i/$ITERATIONS: $(bc_few_bytes_reason "iter-$i")"
        bad=1
        break
    fi
    if [ "$cc" -eq 3 ]; then
        test_result_record FAIL "Iteration $i/$ITERATIONS: $(bc_loss_reason "iter-$i")"
        bad=1
        break
    fi
    if [ "$cc" -eq 1 ]; then
        test_result_record FAIL "Iteration $i/$ITERATIONS: $BC_IRQ CTCU interrupts for $BC_BYTES bytes, expected about $((BC_BYTES / BC_THR))"
        bad=1
        break
    fi
    if [ -z "$(bc_irq_lines)" ] || [ ! -d "$BC_CTCU" ]; then
        test_result_record FAIL "Iteration $i/$ITERATIONS: the CTCU device or its interrupt line disappeared"
        bad=1
        break
    fi
    if [ "$fds" -ne "$fd0" ]; then
        test_result_record FAIL "Iteration $i/$ITERATIONS: the test shell holds $fds file descriptors, $fd0 at the start, a descriptor leaked"
        bad=1
        break
    fi
    i=$((i + 1))
done
mem1=$(meminfo_kb MemAvailable) || mem1=0
slab1=$(meminfo_kb SUnreclaim) || slab1=0
log_info "End: MemAvailable ${mem0}kB -> ${mem1}kB, SUnreclaim ${slab0}kB -> ${slab1}kB"
if [ "$MAX_SLAB_KB" -gt 0 ] && [ $((slab1 - slab0)) -gt "$MAX_SLAB_KB" ]; then
    test_result_record FAIL "SUnreclaim grew by $((slab1 - slab0)) kB over $ITERATIONS iterations, above the goal of $MAX_SLAB_KB kB"
fi
if [ "$bad" -eq 0 ]; then
    test_result_record PASS "$ITERATIONS byte-cntr sessions each streamed data with a matching CTCU interrupt count and no descriptor leak"
fi
bc_kernel_check "stability"
test_result_finish
