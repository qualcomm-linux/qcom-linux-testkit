#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# FastRPC mapping latency: for each buffer size the client times
# fastrpc_mmap() and fastrpc_munmap() of one mapped and DSP-verified
# buffer, WARMUP untimed runs then SAMPLES timed ones, and prints min,
# median, p90 and max in microseconds. GOAL_MAP_US and GOAL_UNMAP_US are
# optional median goals; there is no default goal.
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

TESTNAME="FastRPC_Memory_Map_KPI"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DOMAIN_NAMES=""
PD_SELECT="both"
SIZES_KB="4 1024 16384"
SAMPLES="30"
WARMUP="5"
GOAL_MAP_US=""
GOAL_UNMAP_US=""
TIMEOUT="300"

usage() {
    cat <<EOF
Usage: $0 [options]

  --domain-names V      DSP domains, space or comma separated (adsp cdsp cdsp1 gdsp0 gdsp1),
                        empty to test every runnable domain (default: discovered)
  --pd V                signed, unsigned or both protection domains (default: both)
  --sizes-kb V          buffer sizes in KiB (default: 4 1024 16384)
  --samples V           timed samples per size, at least 3 (default: 30)
  --warmup V            untimed runs before the samples (default: 5)
  --goal-map-us V       optional goal of the fastrpc_mmap median in microseconds
  --goal-unmap-us V     optional goal of the fastrpc_munmap median in microseconds
  --timeout V           bound of each domain and PD step in seconds (default: 300)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --domain-names|--pd|--sizes-kb|--samples|--warmup|--goal-map-us|--goal-unmap-us|--timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --domain-names) DOMAIN_NAMES=$2 ;;
                --pd) PD_SELECT=$2 ;;
                --sizes-kb) SIZES_KB=$2 ;;
                --samples) SAMPLES=$2 ;;
                --warmup) WARMUP=$2 ;;
                --goal-map-us) GOAL_MAP_US=$2 ;;
                --goal-unmap-us) GOAL_UNMAP_US=$2 ;;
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
case "$SIZES_KB" in
    ""|*[!0-9,\ ]*) test_result_finish FAIL "--sizes-kb must list KiB sizes, got '$SIZES_KB'" ;;
esac
for size in $(printf '%s' "$SIZES_KB" | tr ',' ' '); do
    case "$size" in 0*) test_result_finish FAIL "--sizes-kb sizes must not start with 0, got $size" ;; esac
    [ "$size" -ge 4 ] || test_result_finish FAIL "--sizes-kb sizes must be at least 4 KiB, got $size"
    [ $((size % 4)) -eq 0 ] || test_result_finish FAIL "--sizes-kb sizes must be page multiples (4 KiB), got $size"
done
case "$SAMPLES" in
    ""|*[!0-9]*) test_result_finish FAIL "--samples must be a number, got '$SAMPLES'" ;;
esac
[ "$SAMPLES" -ge 3 ] || test_result_finish FAIL "--samples must be at least 3, got $SAMPLES"
case "$WARMUP" in
    ""|*[!0-9]*) test_result_finish FAIL "--warmup must be a number, got '$WARMUP'" ;;
esac
[ "$WARMUP" -ge 0 ] || test_result_finish FAIL "--warmup must be at least 0, got $WARMUP"
case "$GOAL_MAP_US" in
    "") ;;
    *[!0-9]*|0*) test_result_finish FAIL "--goal-map-us must be a positive number, got '$GOAL_MAP_US'" ;;
esac
case "$GOAL_UNMAP_US" in
    "") ;;
    *[!0-9]*|0*) test_result_finish FAIL "--goal-unmap-us must be a positive number, got '$GOAL_UNMAP_US'" ;;
esac
case "$TIMEOUT" in
    ""|*[!0-9]*) test_result_finish FAIL "--timeout must be a number, got '$TIMEOUT'" ;;
esac
[ "$TIMEOUT" -ge 1 ] || test_result_finish FAIL "--timeout must be at least 1, got $TIMEOUT"
log_info "Options: domain-names=${DOMAIN_NAMES:-none} pd=${PD_SELECT:-none} sizes-kb=${SIZES_KB:-none} samples=${SAMPLES:-none} warmup=${WARMUP:-none} goal-map-us=${GOAL_MAP_US:-none} goal-unmap-us=${GOAL_UNMAP_US:-none} timeout=${TIMEOUT:-none}"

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
    # shellcheck disable=SC2086 # Optional goals expand to nothing when unset.
    fastrpc_mmap_step "$target" kpi "$TIMEOUT" "$OUT_DIR" --sizes "$SIZES_KB" --samples "$SAMPLES" --warmup "$WARMUP" ${GOAL_MAP_US:+--goal-map-us "$GOAL_MAP_US"} ${GOAL_UNMAP_US:+--goal-unmap-us "$GOAL_UNMAP_US"} || true
done
[ "$TEST_RESULT_PASS_COUNT" -gt 0 ] ||
    test_result_finish_skip_unless_failed "No memory-map check ran: ${TEST_RESULT_FIRST_SKIP:-nothing recorded}"
test_result_finish
