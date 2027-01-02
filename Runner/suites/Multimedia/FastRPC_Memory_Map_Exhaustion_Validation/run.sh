#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# FastRPC mapping exhaustion and recovery: CHUNK_KB buffers are mapped with
# fastrpc_mmap() until a mapping is refused, at most MAX_MB or MEM_PERCENT
# percent of MemAvailable. The refusal must be a clean AEE_ENOMEMORY or
# AEE_EFAILED, the first mappings must still read back on the DSP once the
# two newest chunks are released, every mapping must unmap, and two new map
# and DSP read cycles must work, with no kernel fault or DSP crash.
# Reaching the cap without a refusal is a limit_reached KPI and the step is
# judged on the mappings, the release and the recovery; running out of DMA
# heap before a refusal is a SKIP.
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

TESTNAME="FastRPC_Memory_Map_Exhaustion_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DOMAIN_NAMES=""
PD_SELECT="both"
CHUNK_KB="16384"
MAX_MB="6144"
MEM_PERCENT="50"
TIMEOUT="600"

usage() {
    cat <<EOF
Usage: $0 [options]

  --domain-names V      DSP domains, space or comma separated (adsp cdsp cdsp1 gdsp0 gdsp1),
                        empty to test every runnable domain (default: discovered)
  --pd V                signed, unsigned or both protection domains (default: both)
  --chunk-kb V          size of each mapped buffer in KiB, at least 4 (default: 16384)
  --max-mb V            upper bound of the mapped memory in MiB (default: 6144)
  --mem-percent V       upper bound in percent of MemAvailable, 1 to 90 (default: 50)
  --timeout V           bound of each domain and PD step in seconds (default: 600)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --domain-names|--pd|--chunk-kb|--max-mb|--mem-percent|--timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --domain-names) DOMAIN_NAMES=$2 ;;
                --pd) PD_SELECT=$2 ;;
                --chunk-kb) CHUNK_KB=$2 ;;
                --max-mb) MAX_MB=$2 ;;
                --mem-percent) MEM_PERCENT=$2 ;;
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
case "$CHUNK_KB" in
    ""|*[!0-9]*) test_result_finish FAIL "--chunk-kb must be a number, got '$CHUNK_KB'" ;;
esac
[ "$CHUNK_KB" -ge 4 ] || test_result_finish FAIL "--chunk-kb must be at least 4, got $CHUNK_KB"
case "$MAX_MB" in
    ""|*[!0-9]*) test_result_finish FAIL "--max-mb must be a number, got '$MAX_MB'" ;;
esac
[ "$MAX_MB" -ge 1 ] || test_result_finish FAIL "--max-mb must be at least 1, got $MAX_MB"
case "$MEM_PERCENT" in
    ""|*[!0-9]*) test_result_finish FAIL "--mem-percent must be a number, got '$MEM_PERCENT'" ;;
esac
{ [ "$MEM_PERCENT" -ge 1 ] && [ "$MEM_PERCENT" -le 90 ]; } || test_result_finish FAIL "--mem-percent must be 1 to 90, got $MEM_PERCENT"
case "$TIMEOUT" in
    ""|*[!0-9]*) test_result_finish FAIL "--timeout must be a number, got '$TIMEOUT'" ;;
esac
[ "$TIMEOUT" -ge 1 ] || test_result_finish FAIL "--timeout must be at least 1, got $TIMEOUT"
log_info "Options: domain-names=${DOMAIN_NAMES:-none} pd=${PD_SELECT:-none} chunk-kb=${CHUNK_KB:-none} max-mb=${MAX_MB:-none} mem-percent=${MEM_PERCENT:-none} timeout=${TIMEOUT:-none}"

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

reached=0
for target in $FASTRPC_MMAP_TARGETS; do
    fastrpc_mmap_step "$target" exhaustion "$TIMEOUT" "$OUT_DIR" --chunk-kb "$CHUNK_KB" --max-mb "$MAX_MB" --mem-percent "$MEM_PERCENT"
    case $? in
        0) reached=$((reached + 1)) ;;
        2) log_info "$(fastrpc_mmap_target_label "$target"): $FASTRPC_MMAP_STEP_REASON" ;;
    esac
done
[ "$reached" -gt 0 ] ||
    test_result_finish_skip_unless_failed "No target completed an exhaustion cycle: ${TEST_RESULT_FIRST_SKIP:-no cycle recorded}"
test_result_finish
