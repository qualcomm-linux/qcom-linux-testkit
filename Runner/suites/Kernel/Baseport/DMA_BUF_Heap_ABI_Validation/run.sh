#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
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

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_dmabuf.sh"

TESTNAME="DMA_BUF_Heap_ABI_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"

if [ "${DMABUF_HEAPS+x}" = "x" ]; then
    DMABUF_HEAPS_SRC="environment"
else
    DMABUF_HEAPS="auto"
    DMABUF_HEAPS_SRC="default"
fi
if [ "${DMABUF_ALLOCATION_BYTES+x}" = "x" ]; then
    DMABUF_ALLOCATION_BYTES_SRC="environment"
else
    DMABUF_ALLOCATION_BYTES="65536"
    DMABUF_ALLOCATION_BYTES_SRC="default"
fi
if [ "${DMABUF_TIMEOUT+x}" = "x" ]; then
    DMABUF_TIMEOUT_SRC="environment"
else
    DMABUF_TIMEOUT="120"
    DMABUF_TIMEOUT_SRC="default"
fi

DMABUF_TOTAL_BUDGET=1800

# usage
# Prints the CLI contract to stdout, returns 0 and has no side effects.
usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --heaps POLICY             auto or exact whitespace-separated heap names (default: auto)" \
        "  --size                   value 4096..16777216 (default: 65536, env DMABUF_ALLOCATION_BYTES)" \
        "  --timeout                value 1..900 (default: 120, env DMABUF_TIMEOUT)" \
        "  -h, --help"
}

# parse_args <arguments...>
# Applies CLI values to the DMABUF_* globals, returns 0 or 2 for invalid input.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --heaps)
                [ "$#" -ge 2 ] || return 2
                DMABUF_HEAPS="$2"
                DMABUF_HEAPS_SRC="cli"
                shift 2
                ;;
            --heaps=*)
                DMABUF_HEAPS=${1#*=}
                DMABUF_HEAPS_SRC="cli"
                shift
                ;;
            --size)
                [ "$#" -ge 2 ] || return 2
                DMABUF_ALLOCATION_BYTES="$2"
                DMABUF_ALLOCATION_BYTES_SRC="cli"
                shift 2
                ;;
            --size=*)
                DMABUF_ALLOCATION_BYTES=${1#*=}
                DMABUF_ALLOCATION_BYTES_SRC="cli"
                shift
                ;;
            --timeout)
                [ "$#" -ge 2 ] || return 2
                DMABUF_TIMEOUT="$2"
                DMABUF_TIMEOUT_SRC="cli"
                shift 2
                ;;
            --timeout=*)
                DMABUF_TIMEOUT=${1#*=}
                DMABUF_TIMEOUT_SRC="cli"
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                log_error "Unknown argument: $1"
                return 2
                ;;
        esac
    done
}

# The result file is published for every invocation, a bad option included.
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
trap 'test_result_finish FAIL "$TESTNAME FAIL: interrupted by signal"' HUP INT TERM

if ! parse_args "$@"; then
    usage >&2
    test_result_finish FAIL "$TESTNAME FAIL: invalid command line, see usage above"
fi

# Seed the wall clock before the first step and before the evidence
# directory is named, so console, kernel and directory timestamps
# correlate; durations use a monotonic clock.
ensure_reasonable_clock || log_warn "System clock still looks invalid; log timestamps may be wrong"
wait_for_time_sync || log_warn "System clock is not synchronized after the bounded wait; measured durations use a monotonic clock"
RESULT_DIR="$SCRIPT_DIR/results/$TESTNAME/run-$(date '+%Y%m%d-%H%M%S')-$$"

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME (negative and boundary ABI cases of each DMA-BUF heap)"
log_info "[DMABUF-POLICY] heaps=$DMABUF_HEAPS(${DMABUF_HEAPS_SRC}) size=$DMABUF_ALLOCATION_BYTES(${DMABUF_ALLOCATION_BYTES_SRC}) timeout=$DMABUF_TIMEOUT(${DMABUF_TIMEOUT_SRC})"

dmabuf_msg=$(decimal_range_check "size" "$DMABUF_ALLOCATION_BYTES" 4096 16777216) || {
    test_result_finish FAIL "$TESTNAME FAIL: $dmabuf_msg"
}
dmabuf_msg=$(decimal_range_check "timeout" "$DMABUF_TIMEOUT" 1 900) || {
    test_result_finish FAIL "$TESTNAME FAIL: $dmabuf_msg"
}

DMABUF_CLIENT_ARGS="--size $DMABUF_ALLOCATION_BYTES"
export DMABUF_CLIENT_ARGS
if ! mkdir -p "$RESULT_DIR"; then
    test_result_finish FAIL "$TESTNAME FAIL: cannot create evidence directory $RESULT_DIR"
fi
log_info "Evidence directory: $RESULT_DIR"

dmabuf_client_suite "abi" "$DMABUF_TOTAL_BUDGET"
