#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Concurrent FastRPC mappings: WORKERS processes, each with its own DSP
# user session, run THREADS threads that share that session. Every thread
# maps, DSP-reads and unmaps distinct buffers ROUNDS times. All cycles
# must succeed, the workers must overlap in time, and the kernel log and
# remoteproc state must stay clean. WORKERS auto (the default) fills the
# free kernel sessions of the domain outside ADSP (its device-tree
# compute-cb nodes less the open FastRPC descriptors, such as the DSP
# daemon's); an explicit WORKERS is capped there. Where the capacity is not
# measured (ADSP, no compute-cb node) auto uses the online CPUs, at most
# the generic bound of 4 and at least 2. A domain with fewer than two free
# sessions is a SKIP.
# Config 2/overlay: needs the FastRPC test package (calculator stub and DSP
# skeleton) of the overlay image and python3 with ctypes.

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
. "$TOOLS/lib_fastrpc.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_fastrpc_mmap.sh"

TESTNAME="FastRPC_Memory_Map_Concurrency"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DOMAIN_NAMES=""
PD_SELECT="both"
WORKERS="auto"
# THREADS is a chosen test value (threads sharing one session), not target-dependent.
THREADS="2"
ROUNDS="50"
TIMEOUT="300"

usage() {
    cat <<EOF
Usage: $0 [options]

  --domain-names V      DSP domains, space or comma separated (adsp cdsp cdsp1 gdsp0 gdsp1),
                        empty to test every runnable domain (default: discovered)
  --pd V                signed, unsigned or both protection domains (default: both)
  --workers V           processes with their own DSP session, at least 2, or auto: the free
                        sessions of the domain (default: auto)
  --threads V           threads sharing each session (default: 2)
  --rounds V            map, DSP read and unmap cycles per thread (default: 50)
  --timeout V           bound of each domain and PD step in seconds (default: 300)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --domain-names|--pd|--workers|--threads|--rounds|--timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --domain-names) DOMAIN_NAMES=$2 ;;
                --pd) PD_SELECT=$2 ;;
                --workers) WORKERS=$2 ;;
                --threads) THREADS=$2 ;;
                --rounds) ROUNDS=$2 ;;
                --timeout) TIMEOUT=$2 ;;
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
case "$DOMAIN_NAMES" in
    *[!A-Za-z0-9,\ ]*) test_result_finish FAIL "--domain-names must list domain names, got '$DOMAIN_NAMES'" ;;
esac
case "$PD_SELECT" in
    signed|unsigned|both) ;;
    *) test_result_finish FAIL "--pd must be signed, unsigned or both, got '$PD_SELECT'" ;;
esac
case "$WORKERS" in
    auto) ;;
    ""|*[!0-9]*) test_result_finish FAIL "--workers must be auto or a number, got '$WORKERS'" ;;
    *) [ "$WORKERS" -ge 2 ] || test_result_finish FAIL "--workers must be at least 2, got $WORKERS" ;;
esac
case "$THREADS" in
    ""|*[!0-9]*) test_result_finish FAIL "--threads must be a number, got '$THREADS'" ;;
esac
[ "$THREADS" -ge 1 ] || test_result_finish FAIL "--threads must be at least 1, got $THREADS"
case "$ROUNDS" in
    ""|*[!0-9]*) test_result_finish FAIL "--rounds must be a number, got '$ROUNDS'" ;;
esac
[ "$ROUNDS" -ge 1 ] || test_result_finish FAIL "--rounds must be at least 1, got $ROUNDS"
case "$TIMEOUT" in
    ""|*[!0-9]*) test_result_finish FAIL "--timeout must be a number, got '$TIMEOUT'" ;;
esac
[ "$TIMEOUT" -ge 10 ] || test_result_finish FAIL "--timeout must be at least 10, got $TIMEOUT"
log_info "Options: domain-names=${DOMAIN_NAMES:-none} pd=${PD_SELECT:-none} workers=${WORKERS:-none} threads=${THREADS:-none} rounds=${ROUNDS:-none} timeout=${TIMEOUT:-none}"

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr cut wc head find id; then
    test_result_finish SKIP "Image-provided utilities for the FastRPC memory-map test are unavailable (awk grep sed tr cut wc head find id)"
fi
[ "$(id -u 2>/dev/null)" = 0 ] ||
    test_result_finish SKIP "Not root: the FastRPC device nodes, DMA heap and kernel log need root"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"

fastrpc_mmap_select_targets "$DOMAIN_NAMES" "$PD_SELECT" || test_result_finish FAIL "$FASTRPC_MMAP_REASON"
[ -n "$FASTRPC_MMAP_TARGETS" ] ||
    test_result_finish SKIP "No runnable FastRPC domain and PD for PD mode $PD_SELECT: ${FASTRPC_MMAP_EXCLUDED:-no DSP remoteproc with a FastRPC device node was discovered}"
fastrpc_mmap_prepare
case $? in
    0) ;;
    *) test_result_finish SKIP "$FASTRPC_MMAP_REASON" ;;
esac

for target in $FASTRPC_MMAP_TARGETS; do
    label=$(fastrpc_mmap_target_label "$target")
    # Each worker opens its own session, so more workers than the sessions
    # the target accepts only measure the session count. auto takes every
    # free kernel session where the device tree gives the count. Where it
    # does not (the ADSP duplicate sessions, no compute-cb node), auto starts
    # from the online CPUs within the generic bound 2..4 and the DSP capacity
    # is then probed: the ADSP of some SoCs accepts fewer concurrent signed
    # user PDs next to the boot daemons, and no attribute or DT property
    # states how many.
    if [ "$WORKERS" = auto ]; then
        workers=$(online_cpu_count)
        [ "$workers" -gt 4 ] && workers=4
        [ "$workers" -ge 2 ] || workers=2
        start="auto, $(online_cpu_count) online CPU(s), generic bound 2..4"
    else
        workers=$WORKERS
        start="--workers $WORKERS"
    fi
    probe=0
    if ! fastrpc_mmap_session_capacity "${target%%:*}"; then
        log_info "[FASTRPC-MMAP-SESSIONS] $label: no compute-cb node found in the device tree, kernel capacity unknown, probing the DSP capacity up to $workers ($start)"
        probe=1
    else
        log_info "[FASTRPC-MMAP-SESSIONS] $label: total=$FASTRPC_MMAP_SESSIONS_TOTAL held=$FASTRPC_MMAP_SESSIONS_HELD (${FASTRPC_MMAP_SESSIONS_HOLDERS:-none}) free=$FASTRPC_MMAP_SESSIONS_FREE requested=$WORKERS"
        if [ "$FASTRPC_MMAP_SESSIONS_FREE" -lt 2 ]; then
            test_result_record SKIP "$label concurrency: $FASTRPC_MMAP_SESSIONS_FREE free FastRPC session(s) of $FASTRPC_MMAP_SESSIONS_TOTAL ($FASTRPC_MMAP_SESSIONS_HELD held by ${FASTRPC_MMAP_SESSIONS_HOLDERS:-none}), two workers need two"
            continue
        elif [ "$(domain_to_endpoint_label "${target%%:*}")" = adsp ]; then
            [ "$FASTRPC_MMAP_SESSIONS_FREE" -lt "$workers" ] && workers=$FASTRPC_MMAP_SESSIONS_FREE
            log_info "[FASTRPC-MMAP-SESSIONS] $label: the ADSP duplicate sessions do not give the DSP capacity, probing it up to $workers ($start, at most $FASTRPC_MMAP_SESSIONS_FREE free)"
            probe=1
        elif [ "$WORKERS" = auto ]; then
            workers=$FASTRPC_MMAP_SESSIONS_FREE
            log_info "[FASTRPC-MMAP-SESSIONS] $label: workers=$FASTRPC_MMAP_SESSIONS_TOTAL - $FASTRPC_MMAP_SESSIONS_HELD=$workers (auto: every free session)"
        elif [ "$FASTRPC_MMAP_SESSIONS_FREE" -lt "$WORKERS" ]; then
            workers=$FASTRPC_MMAP_SESSIONS_FREE
            log_info "[FASTRPC-MMAP-SESSIONS] $label: workers=min($WORKERS, $FASTRPC_MMAP_SESSIONS_TOTAL - $FASTRPC_MMAP_SESSIONS_HELD)=$workers"
        fi
    fi
    if [ "$probe" -eq 1 ]; then
        fastrpc_mmap_probe_capacity "$target" "$workers" "$TIMEOUT" "$OUT_DIR" || continue
        log_info "[FASTRPC-MMAP-SESSIONS] $label: DSP capacity=$FASTRPC_MMAP_CAPACITY ($FASTRPC_MMAP_CAPACITY_NOTE)"
        if [ "$FASTRPC_MMAP_CAPACITY" -lt 2 ]; then
            test_result_record SKIP "$label concurrency: the DSP accepts $FASTRPC_MMAP_CAPACITY concurrent session(s) here ($FASTRPC_MMAP_CAPACITY_NOTE), two workers need two"
            continue
        fi
        if [ "$FASTRPC_MMAP_CAPACITY" -lt "$workers" ]; then
            log_info "[FASTRPC-MMAP-SESSIONS] $label: workers=min($workers, DSP capacity $FASTRPC_MMAP_CAPACITY)=$FASTRPC_MMAP_CAPACITY"
            workers=$FASTRPC_MMAP_CAPACITY
        else
            log_info "[FASTRPC-MMAP-SESSIONS] $label: workers=$workers (the DSP held all of them)"
        fi
    fi
    fastrpc_mmap_step "$target" concurrency "$TIMEOUT" "$OUT_DIR" --workers "$workers" --threads "$THREADS" --rounds "$ROUNDS" --deadline $((TIMEOUT - 5)) || true
done
[ "$TEST_RESULT_PASS_COUNT" -gt 0 ] ||
    test_result_finish_skip_unless_failed "No memory-map check ran: ${TEST_RESULT_FIRST_SKIP:-nothing recorded}"
test_result_finish
