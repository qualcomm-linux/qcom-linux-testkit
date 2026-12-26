#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# FastRPC mapping stability: ITERATIONS map, DSP read and unmap cycles of
# 4 KiB to 4 MiB buffers, or as many as fit in DURATION seconds, with the
# DSP session closed and reopened every REOPEN_EVERY cycles. Every cycle
# must succeed, the open fds of the client must not grow by more than
# MAX_FD_GROWTH after the warm-up, and VmRSS growth is reported (gated by
# MAX_RSS_GROWTH_KB when it is set).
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

TESTNAME="FastRPC_Memory_Map_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DOMAIN_NAMES=""
PD_SELECT="both"
ITERATIONS="1000"
DURATION="0"
REOPEN_EVERY="50"
MAX_FD_GROWTH="2"
MAX_RSS_GROWTH_KB="0"
TIMEOUT="900"

usage() {
    cat <<EOF
Usage: $0 [options]

  --domain-names V      DSP domains, space or comma separated (adsp cdsp cdsp1 gdsp0 gdsp1),
                        empty to test every runnable domain (default: discovered)
  --pd V                signed, unsigned or both protection domains (default: both)
  --iterations V        map cycles (default: 1000)
  --duration V          stop starting cycles after this many seconds, 0 for none (default: 0)
  --reopen-every V      cycles between session reopens, 0 for never (default: 50)
  --max-fd-growth V     allowed growth of open fds after the warm-up (default: 2)
  --max-rss-growth-kb V allowed VmRSS growth in kB, 0 to report only (default: 0)
  --timeout V           bound of each domain and PD step in seconds (default: 900)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --domain-names|--pd|--iterations|--duration|--reopen-every|--max-fd-growth|--max-rss-growth-kb|--timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --domain-names) DOMAIN_NAMES=$2 ;;
                --pd) PD_SELECT=$2 ;;
                --iterations) ITERATIONS=$2 ;;
                --duration) DURATION=$2 ;;
                --reopen-every) REOPEN_EVERY=$2 ;;
                --max-fd-growth) MAX_FD_GROWTH=$2 ;;
                --max-rss-growth-kb) MAX_RSS_GROWTH_KB=$2 ;;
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
case "$ITERATIONS" in
    ""|*[!0-9]*) test_result_finish FAIL "--iterations must be a number, got '$ITERATIONS'" ;;
esac
[ "$ITERATIONS" -ge 1 ] || test_result_finish FAIL "--iterations must be at least 1, got $ITERATIONS"
case "$DURATION" in
    ""|*[!0-9]*) test_result_finish FAIL "--duration must be a number, got '$DURATION'" ;;
esac
[ "$DURATION" -ge 0 ] || test_result_finish FAIL "--duration must be at least 0, got $DURATION"
case "$REOPEN_EVERY" in
    ""|*[!0-9]*) test_result_finish FAIL "--reopen-every must be a number, got '$REOPEN_EVERY'" ;;
esac
[ "$REOPEN_EVERY" -ge 0 ] || test_result_finish FAIL "--reopen-every must be at least 0, got $REOPEN_EVERY"
case "$MAX_FD_GROWTH" in
    ""|*[!0-9]*) test_result_finish FAIL "--max-fd-growth must be a number, got '$MAX_FD_GROWTH'" ;;
esac
[ "$MAX_FD_GROWTH" -ge 0 ] || test_result_finish FAIL "--max-fd-growth must be at least 0, got $MAX_FD_GROWTH"
case "$MAX_RSS_GROWTH_KB" in
    ""|*[!0-9]*) test_result_finish FAIL "--max-rss-growth-kb must be a number, got '$MAX_RSS_GROWTH_KB'" ;;
esac
[ "$MAX_RSS_GROWTH_KB" -ge 0 ] || test_result_finish FAIL "--max-rss-growth-kb must be at least 0, got $MAX_RSS_GROWTH_KB"
case "$TIMEOUT" in
    ""|*[!0-9]*) test_result_finish FAIL "--timeout must be a number, got '$TIMEOUT'" ;;
esac
[ "$TIMEOUT" -ge 1 ] || test_result_finish FAIL "--timeout must be at least 1, got $TIMEOUT"
log_info "Options: domain-names=${DOMAIN_NAMES:-none} pd=${PD_SELECT:-none} iterations=${ITERATIONS:-none} duration=${DURATION:-none} reopen-every=${REOPEN_EVERY:-none} max-fd-growth=${MAX_FD_GROWTH:-none} max-rss-growth-kb=${MAX_RSS_GROWTH_KB:-none} timeout=${TIMEOUT:-none}"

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
    fastrpc_mmap_step "$target" stability "$TIMEOUT" "$OUT_DIR" --iterations "$ITERATIONS" --duration "$DURATION" --reopen-every "$REOPEN_EVERY" --max-fd-growth "$MAX_FD_GROWTH" --max-rss-growth-kb "$MAX_RSS_GROWTH_KB" || true
done
[ "$TEST_RESULT_PASS_COUNT" -gt 0 ] ||
    test_result_finish_skip_unless_failed "No memory-map check ran: ${TEST_RESULT_FIRST_SKIP:-nothing recorded}"
test_result_finish
