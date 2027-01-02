#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Functional test of the FastRPC memory-map API on every runnable DSP
# domain and protection domain: rpcmem DMA buffers of several sizes are
# mapped into the DSP user process with fastrpc_mmap(FASTRPC_MAP_FD), the
# DSP sums each mapped buffer through the calculator skeleton and the sum
# must equal the CPU sum, then fastrpc_munmap() must release it. The same fd
# is remapped with new data, a second map returns AEE_EALREADY, a second or
# unmapped unmap AEE_ENOSUCHMAP, fd -1, a nonzero offset and reserved flags
# AEE_EBADPARM, and a pipe fd is refused by the kernel MEM_MAP ioctl; the
# session must still map afterwards. With the hap_example skeleton the DSP
# also looks the mapping up with HAP_mmap_get().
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

TESTNAME="FastRPC_Memory_Map_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DOMAIN_NAMES=""
PD_SELECT="both"
SIZES_KB="4 68 1024 8192"
TIMEOUT="180"

usage() {
    cat <<EOF
Usage: $0 [options]

  --domain-names V      DSP domains, space or comma separated (adsp cdsp cdsp1 gdsp0 gdsp1),
                        empty to test every runnable domain (default: discovered)
  --pd V                signed, unsigned or both protection domains (default: both)
  --sizes-kb V          buffer sizes in KiB, space or comma separated (default: 4 68 1024 8192)
  --timeout V           bound of each domain and PD step in seconds (default: 180)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --domain-names|--pd|--sizes-kb|--timeout)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --domain-names) DOMAIN_NAMES=$2 ;;
                --pd) PD_SELECT=$2 ;;
                --sizes-kb) SIZES_KB=$2 ;;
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
case "$TIMEOUT" in
    ""|*[!0-9]*) test_result_finish FAIL "--timeout must be a number, got '$TIMEOUT'" ;;
esac
[ "$TIMEOUT" -ge 1 ] || test_result_finish FAIL "--timeout must be at least 1, got $TIMEOUT"
log_info "Options: domain-names=${DOMAIN_NAMES:-none} pd=${PD_SELECT:-none} sizes-kb=${SIZES_KB:-none} timeout=${TIMEOUT:-none}"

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

if [ -n "$FASTRPC_MMAP_HAP_LIB" ]; then
    set -- --hap-lib "$FASTRPC_MMAP_HAP_LIB"
else
    set --
    log_info "libhap_example.so or libhap_example_skel.so is not installed, the DSP-side HAP_mmap_get check is not run"
fi
for target in $FASTRPC_MMAP_TARGETS; do
    fastrpc_mmap_step "$target" api "$TIMEOUT" "$OUT_DIR" --sizes "$SIZES_KB" "$@" || true
done
[ "$TEST_RESULT_PASS_COUNT" -gt 0 ] ||
    test_result_finish_skip_unless_failed "No memory-map check ran: ${TEST_RESULT_FIRST_SKIP:-nothing recorded}"
test_result_finish
