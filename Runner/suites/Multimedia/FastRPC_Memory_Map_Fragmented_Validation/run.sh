#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Many concurrent FastRPC mappings from fragmented memory: BUFFERS rpcmem
# buffers of mixed page counts are allocated, every third is freed and
# replaced by a buffer of another size, all of them are mapped with
# fastrpc_mmap() at once and the DSP must read each one back. They are
# unmapped in a seeded random order while the DSP rereads their
# neighbours, and a large mapping must work after the set is released.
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

TESTNAME="FastRPC_Memory_Map_Fragmented_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DOMAIN_NAMES=""
PD_SELECT="both"
BUFFERS="48"
SEED="1"
FINAL_SIZE_KB="4096"
TIMEOUT="240"

usage() {
    cat <<EOF
Usage: $0 [options]

  --domain-names V      DSP domains, space or comma separated (adsp cdsp cdsp1 gdsp0 gdsp1),
                        empty to test every runnable domain (default: discovered)
  --pd V                signed, unsigned or both protection domains (default: both)
  --buffers V           buffers mapped at the same time, at least 2 (default: 48)
  --seed V              seed of the size choice and unmap order (default: 1)
  --final-size-kb V     size of the mapping after the release in KiB (default: 4096)
  --timeout V           bound of each domain and PD step in seconds (default: 240)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --domain-names|--pd|--buffers|--seed|--final-size-kb|--timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --domain-names) DOMAIN_NAMES=$2 ;;
                --pd) PD_SELECT=$2 ;;
                --buffers) BUFFERS=$2 ;;
                --seed) SEED=$2 ;;
                --final-size-kb) FINAL_SIZE_KB=$2 ;;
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
case "$BUFFERS" in
    ""|*[!0-9]*) test_result_finish FAIL "--buffers must be a number, got '$BUFFERS'" ;;
esac
[ "$BUFFERS" -ge 2 ] || test_result_finish FAIL "--buffers must be at least 2, got $BUFFERS"
case "$SEED" in
    ""|*[!0-9]*) test_result_finish FAIL "--seed must be a number, got '$SEED'" ;;
esac
[ "$SEED" -ge 0 ] || test_result_finish FAIL "--seed must be at least 0, got $SEED"
case "$FINAL_SIZE_KB" in
    ""|*[!0-9]*) test_result_finish FAIL "--final-size-kb must be a number, got '$FINAL_SIZE_KB'" ;;
esac
[ "$FINAL_SIZE_KB" -ge 1 ] || test_result_finish FAIL "--final-size-kb must be at least 1, got $FINAL_SIZE_KB"
case "$TIMEOUT" in
    ""|*[!0-9]*) test_result_finish FAIL "--timeout must be a number, got '$TIMEOUT'" ;;
esac
[ "$TIMEOUT" -ge 1 ] || test_result_finish FAIL "--timeout must be at least 1, got $TIMEOUT"
log_info "Options: domain-names=${DOMAIN_NAMES:-none} pd=${PD_SELECT:-none} buffers=${BUFFERS:-none} seed=${SEED:-none} final-size-kb=${FINAL_SIZE_KB:-none} timeout=${TIMEOUT:-none}"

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
    fastrpc_mmap_step "$target" fragmented "$TIMEOUT" "$OUT_DIR" --buffers "$BUFFERS" --seed "$SEED" --final-size-kb "$FINAL_SIZE_KB" || true
done
[ "$TEST_RESULT_PASS_COUNT" -gt 0 ] ||
    test_result_finish_skip_unless_failed "No memory-map check ran: ${TEST_RESULT_FIRST_SKIP:-nothing recorded}"
test_result_finish
