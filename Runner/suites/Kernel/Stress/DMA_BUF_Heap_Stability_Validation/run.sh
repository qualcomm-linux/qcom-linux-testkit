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

TESTNAME="DMA_BUF_Heap_Stability_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"

if [ "${DMABUF_HEAPS+x}" = "x" ]; then
    DMABUF_HEAPS_SRC="environment"
else
    DMABUF_HEAPS="auto"
    DMABUF_HEAPS_SRC="default"
fi
if [ "${DMABUF_WORKERS+x}" = "x" ]; then
    DMABUF_WORKERS_SRC="environment"
else
    DMABUF_WORKERS="auto"
    DMABUF_WORKERS_SRC="default"
fi
if [ "${DMABUF_ALLOCS+x}" = "x" ]; then
    DMABUF_ALLOCS_SRC="environment"
else
    DMABUF_ALLOCS="32"
    DMABUF_ALLOCS_SRC="default"
fi
if [ "${DMABUF_ALLOCATION_BYTES+x}" = "x" ]; then
    DMABUF_ALLOCATION_BYTES_SRC="environment"
else
    DMABUF_ALLOCATION_BYTES="65536"
    DMABUF_ALLOCATION_BYTES_SRC="default"
fi
if [ "${DMABUF_ROUNDS+x}" = "x" ]; then
    DMABUF_ROUNDS_SRC="environment"
else
    DMABUF_ROUNDS="4"
    DMABUF_ROUNDS_SRC="default"
fi
if [ "${DMABUF_ITERATIONS+x}" = "x" ]; then
    DMABUF_ITERATIONS_SRC="environment"
else
    DMABUF_ITERATIONS="10"
    DMABUF_ITERATIONS_SRC="default"
fi
if [ "${DMABUF_DURATION+x}" = "x" ]; then
    DMABUF_DURATION_SRC="environment"
else
    DMABUF_DURATION="0"
    DMABUF_DURATION_SRC="default"
fi
if [ "${DMABUF_TIMEOUT+x}" = "x" ]; then
    DMABUF_TIMEOUT_SRC="environment"
else
    DMABUF_TIMEOUT="600"
    DMABUF_TIMEOUT_SRC="default"
fi
if [ "${DMABUF_MEM_TOLERANCE_MIB+x}" = "x" ]; then
    DMABUF_MEM_TOLERANCE_MIB_SRC="environment"
else
    DMABUF_MEM_TOLERANCE_MIB="64"
    DMABUF_MEM_TOLERANCE_MIB_SRC="default"
fi
if [ "${DMABUF_MEM_BUDGET_PCT+x}" = "x" ]; then
    DMABUF_MEM_BUDGET_PCT_SRC="environment"
else
    DMABUF_MEM_BUDGET_PCT="40"
    DMABUF_MEM_BUDGET_PCT_SRC="default"
fi
if [ "${DMABUF_RECOVER_SECONDS+x}" = "x" ]; then
    DMABUF_RECOVER_SECONDS_SRC="environment"
else
    DMABUF_RECOVER_SECONDS="15"
    DMABUF_RECOVER_SECONDS_SRC="default"
fi

DMABUF_TOTAL_BUDGET=3600

# usage
# Prints the CLI contract to stdout, returns 0 and has no side effects.
usage() {
    printf '%s\n' \
        "Usage: ./run.sh [options]" \
        "  --heaps POLICY             auto or exact whitespace-separated heap names (default: auto)" \
        "  --workers                auto or 0..256, auto and 0 fork 2 x the online CPUs (default: auto, env DMABUF_WORKERS)" \
        "  --allocs                 value 1..5000 (default: 32, env DMABUF_ALLOCS)" \
        "  --size                   value 4096..16777216 (default: 65536, env DMABUF_ALLOCATION_BYTES)" \
        "  --rounds                 value 1..1000 (default: 4, env DMABUF_ROUNDS)" \
        "  --iterations             value 1..10000 (default: 10, env DMABUF_ITERATIONS)" \
        "  --duration               value 0..3000 (default: 0, env DMABUF_DURATION)" \
        "  --timeout                value 1..3000 (default: 600, env DMABUF_TIMEOUT)" \
        "  --mem-tolerance-mib      value 0..4096 (default: 64, env DMABUF_MEM_TOLERANCE_MIB)" \
        "  --mem-budget-pct         value 1..80 (default: 40, env DMABUF_MEM_BUDGET_PCT)" \
        "  --recover-seconds        value 0..300 (default: 15, env DMABUF_RECOVER_SECONDS)" \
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
            --workers)
                [ "$#" -ge 2 ] || return 2
                DMABUF_WORKERS="$2"
                DMABUF_WORKERS_SRC="cli"
                shift 2
                ;;
            --workers=*)
                DMABUF_WORKERS=${1#*=}
                DMABUF_WORKERS_SRC="cli"
                shift
                ;;
            --allocs)
                [ "$#" -ge 2 ] || return 2
                DMABUF_ALLOCS="$2"
                DMABUF_ALLOCS_SRC="cli"
                shift 2
                ;;
            --allocs=*)
                DMABUF_ALLOCS=${1#*=}
                DMABUF_ALLOCS_SRC="cli"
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
            --rounds)
                [ "$#" -ge 2 ] || return 2
                DMABUF_ROUNDS="$2"
                DMABUF_ROUNDS_SRC="cli"
                shift 2
                ;;
            --rounds=*)
                DMABUF_ROUNDS=${1#*=}
                DMABUF_ROUNDS_SRC="cli"
                shift
                ;;
            --iterations)
                [ "$#" -ge 2 ] || return 2
                DMABUF_ITERATIONS="$2"
                DMABUF_ITERATIONS_SRC="cli"
                shift 2
                ;;
            --iterations=*)
                DMABUF_ITERATIONS=${1#*=}
                DMABUF_ITERATIONS_SRC="cli"
                shift
                ;;
            --duration)
                [ "$#" -ge 2 ] || return 2
                DMABUF_DURATION="$2"
                DMABUF_DURATION_SRC="cli"
                shift 2
                ;;
            --duration=*)
                DMABUF_DURATION=${1#*=}
                DMABUF_DURATION_SRC="cli"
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
            --mem-tolerance-mib)
                [ "$#" -ge 2 ] || return 2
                DMABUF_MEM_TOLERANCE_MIB="$2"
                DMABUF_MEM_TOLERANCE_MIB_SRC="cli"
                shift 2
                ;;
            --mem-tolerance-mib=*)
                DMABUF_MEM_TOLERANCE_MIB=${1#*=}
                DMABUF_MEM_TOLERANCE_MIB_SRC="cli"
                shift
                ;;
            --mem-budget-pct)
                [ "$#" -ge 2 ] || return 2
                DMABUF_MEM_BUDGET_PCT="$2"
                DMABUF_MEM_BUDGET_PCT_SRC="cli"
                shift 2
                ;;
            --mem-budget-pct=*)
                DMABUF_MEM_BUDGET_PCT=${1#*=}
                DMABUF_MEM_BUDGET_PCT_SRC="cli"
                shift
                ;;
            --recover-seconds)
                [ "$#" -ge 2 ] || return 2
                DMABUF_RECOVER_SECONDS="$2"
                DMABUF_RECOVER_SECONDS_SRC="cli"
                shift 2
                ;;
            --recover-seconds=*)
                DMABUF_RECOVER_SECONDS=${1#*=}
                DMABUF_RECOVER_SECONDS_SRC="cli"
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
log_info "Starting $TESTNAME (Bounded repetition of the concurrent DMA-BUF heap workload with resource-health checks)"
log_info "[DMABUF-POLICY] heaps=$DMABUF_HEAPS(${DMABUF_HEAPS_SRC}) workers=$DMABUF_WORKERS(${DMABUF_WORKERS_SRC}) allocs=$DMABUF_ALLOCS(${DMABUF_ALLOCS_SRC}) size=$DMABUF_ALLOCATION_BYTES(${DMABUF_ALLOCATION_BYTES_SRC}) rounds=$DMABUF_ROUNDS(${DMABUF_ROUNDS_SRC}) iterations=$DMABUF_ITERATIONS(${DMABUF_ITERATIONS_SRC}) duration=$DMABUF_DURATION(${DMABUF_DURATION_SRC}) timeout=$DMABUF_TIMEOUT(${DMABUF_TIMEOUT_SRC}) mem_tolerance_mib=$DMABUF_MEM_TOLERANCE_MIB(${DMABUF_MEM_TOLERANCE_MIB_SRC}) mem_budget_pct=$DMABUF_MEM_BUDGET_PCT(${DMABUF_MEM_BUDGET_PCT_SRC}) recover_seconds=$DMABUF_RECOVER_SECONDS(${DMABUF_RECOVER_SECONDS_SRC})"

# auto and 0 both let the client fork 2 x the online CPUs it may run on
# (effective_workers in dmabuf_heap_stress_client.py); it prints the count.
if [ "$DMABUF_WORKERS" = "auto" ]; then
    DMABUF_WORKERS=0
fi
dmabuf_msg=$(decimal_range_check "workers" "$DMABUF_WORKERS" 0 256) || {
    test_result_finish FAIL "$TESTNAME FAIL: $dmabuf_msg"
}
dmabuf_msg=$(decimal_range_check "allocs" "$DMABUF_ALLOCS" 1 5000) || {
    test_result_finish FAIL "$TESTNAME FAIL: $dmabuf_msg"
}
dmabuf_msg=$(decimal_range_check "size" "$DMABUF_ALLOCATION_BYTES" 4096 16777216) || {
    test_result_finish FAIL "$TESTNAME FAIL: $dmabuf_msg"
}
dmabuf_msg=$(decimal_range_check "rounds" "$DMABUF_ROUNDS" 1 1000) || {
    test_result_finish FAIL "$TESTNAME FAIL: $dmabuf_msg"
}
dmabuf_msg=$(decimal_range_check "iterations" "$DMABUF_ITERATIONS" 1 10000) || {
    test_result_finish FAIL "$TESTNAME FAIL: $dmabuf_msg"
}
dmabuf_msg=$(decimal_range_check "duration" "$DMABUF_DURATION" 0 3000) || {
    test_result_finish FAIL "$TESTNAME FAIL: $dmabuf_msg"
}
dmabuf_msg=$(decimal_range_check "timeout" "$DMABUF_TIMEOUT" 1 3000) || {
    test_result_finish FAIL "$TESTNAME FAIL: $dmabuf_msg"
}
dmabuf_msg=$(decimal_range_check "mem-tolerance-mib" "$DMABUF_MEM_TOLERANCE_MIB" 0 4096) || {
    test_result_finish FAIL "$TESTNAME FAIL: $dmabuf_msg"
}
dmabuf_msg=$(decimal_range_check "mem-budget-pct" "$DMABUF_MEM_BUDGET_PCT" 1 80) || {
    test_result_finish FAIL "$TESTNAME FAIL: $dmabuf_msg"
}
dmabuf_msg=$(decimal_range_check "recover-seconds" "$DMABUF_RECOVER_SECONDS" 0 300) || {
    test_result_finish FAIL "$TESTNAME FAIL: $dmabuf_msg"
}
if [ "$DMABUF_DURATION" -gt 0 ] && [ "$DMABUF_DURATION" -ge "$DMABUF_TIMEOUT" ]; then
    test_result_finish FAIL "$TESTNAME FAIL: duration ${DMABUF_DURATION}s must be below the per-heap timeout ${DMABUF_TIMEOUT}s"
fi

DMABUF_CLIENT_ARGS="--workers $DMABUF_WORKERS --allocs $DMABUF_ALLOCS --size $DMABUF_ALLOCATION_BYTES --rounds $DMABUF_ROUNDS --iterations $DMABUF_ITERATIONS --duration $DMABUF_DURATION --mem-tolerance-mib $DMABUF_MEM_TOLERANCE_MIB --mem-budget-pct $DMABUF_MEM_BUDGET_PCT --recover-seconds $DMABUF_RECOVER_SECONDS"
export DMABUF_CLIENT_ARGS
if ! mkdir -p "$RESULT_DIR"; then
    test_result_finish FAIL "$TESTNAME FAIL: cannot create evidence directory $RESULT_DIR"
fi
log_info "Evidence directory: $RESULT_DIR"

dmabuf_client_suite "stability" "$DMABUF_TOTAL_BUDGET"
