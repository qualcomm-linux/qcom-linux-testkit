#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Regression cases for the FastRPC allocator discovery used by DSP_AudioPD.
#
# Each case builds a small fake devicetree and rpmsg sysfs tree and checks
# fastrpc_dt_allocator_check() and the DT helpers it uses. No target hardware
# is needed.
#
# Usage: tests/fastrpc_allocator_discovery.sh
# Exit status: 0 when all cases pass, 1 otherwise.

unset ROOT_DIR TOOLS __INIT_ENV_LOADED __RUN_STDOUT_ACTIVE
TESTS_DIR="$(cd "$(dirname "$0")" && pwd)" || exit 1
REPO_DIR="${TESTS_DIR%/*}"
# shellcheck disable=SC1091
. "$REPO_DIR/Runner/utils/functestlib.sh"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fastrpc-allocator.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT
failures=0
checks=0

# expect <name> <expected-rc> <command...>
expect() {
    e_name="$1"
    e_want="$2"
    shift 2
    e_out=$("$@" 2>&1)
    e_rc=$?
    checks=$((checks + 1))
    if [ "$e_rc" -eq "$e_want" ]; then
        printf 'ok   %s\n' "$e_name"
    else
        printf 'FAIL %s: rc=%s want=%s out=%s\n' "$e_name" "$e_rc" "$e_want" "$e_out"
        failures=$((failures + 1))
    fi
}

# prop_strings <file> <string>... writes a NUL-terminated string list.
prop_strings() {
    ps_file="$1"
    shift
    : >"$ps_file"
    for ps_value in "$@"; do
        printf '%s\000' "$ps_value" >>"$ps_file"
    done
}

# prop_u32 <file> <value>... writes big-endian 32-bit cells.
prop_u32() {
    pu_file="$1"
    shift
    : >"$pu_file"
    for pu_value in "$@"; do
        for pu_shift in 24 16 8 0; do
            # shellcheck disable=SC2059
            printf "\\$(printf '%03o' $(((pu_value >> pu_shift) & 255)))"
        done
    done >>"$pu_file"
}

# make_board <dir> <pool-kind> <compatible>...
# Builds <dir>/dt with an ADSP fastrpc node whose memory-region points at
# reserved-memory/adsp-rpc-remote-heap, and <dir>/rpmsg with a device bound
# to the qcom,fastrpc driver. pool-kind is reg, size or none.
make_board() {
    mb_dir="$1"
    mb_pool="$2"
    shift 2
    mb_dt="$mb_dir/dt"
    mb_heap="$mb_dt/reserved-memory/adsp-rpc-remote-heap"
    mb_node="$mb_dt/soc@0/remoteproc@6800000/glink-edge/fastrpc"
    mkdir -p "$mb_heap" "$mb_node/compute-cb@3" "$mb_dir/rpmsg/devices/rpmsg0" "$mb_dir/rpmsg/drivers/qcom,fastrpc"
    prop_u32 "$mb_heap/phandle" 77
    case "$mb_pool" in
        reg) prop_u32 "$mb_heap/reg" 0 2147483648 0 8388608 ;;
        size) prop_u32 "$mb_heap/size" 0 8388608
              prop_u32 "$mb_heap/alignment" 0 4194304
              prop_u32 "$mb_heap/alloc-ranges" 0 2147483648 0 2147483648 ;;
    esac
    prop_strings "$mb_heap/compatible" shared-dma-pool
    prop_strings "$mb_node/compatible" "$@"
    prop_u32 "$mb_node/memory-region" 77
    prop_u32 "$mb_node/qcom,vmids" 3 24
    prop_strings "$mb_node/compute-cb@3/compatible" qcom,fastrpc-compute-cb
    ln -s "$mb_node" "$mb_dir/rpmsg/devices/rpmsg0/of_node"
    ln -s "$mb_dir/rpmsg/drivers/qcom,fastrpc" "$mb_dir/rpmsg/devices/rpmsg0/driver"
}

check() {
    c_board="$WORK/$1"
    fastrpc_dt_allocator_check "$c_board/dt" "$c_board/dt/soc@0/remoteproc@6800000/glink-edge/fastrpc${2:-}" "$c_board/rpmsg/devices"
}

# Glymur: SoC-specific compatible list and a dynamically allocated pool.
make_board "$WORK/glymur" size qcom,glymur-fastrpc qcom,kaanapali-fastrpc
expect "SoC-specific compatible list with dynamic pool" 0 check glymur
expect "dynamic pool counts as an allocation" 0 dt_reserved_memory_has_allocation "$WORK/glymur/dt/reserved-memory/adsp-rpc-remote-heap"
expect "compute-cb child is not an allocator" 1 check glymur /compute-cb@3

# Generic compatible and a static pool.
make_board "$WORK/generic" reg qcom,fastrpc
expect "generic compatible with static pool" 0 check generic

# SoC-specific entry followed by the generic fallback.
make_board "$WORK/fallback" reg qcom,sm8750-fastrpc qcom,fastrpc
expect "generic fallback after SoC-specific entry" 0 check fallback
expect "compatible list entries match one by one" 0 dt_node_has_compatible "$WORK/fallback/dt/soc@0/remoteproc@6800000/glink-edge/fastrpc" qcom,fastrpc
expect "no partial compatible match" 1 dt_node_has_compatible "$WORK/fallback/dt/soc@0/remoteproc@6800000/glink-edge/fastrpc" qcom,sm8750

# Not a FastRPC node.
make_board "$WORK/other" reg qcom,glink-edge
expect "unrelated compatible is ignored" 1 check other

# Disabled allocator node.
make_board "$WORK/disabled" reg qcom,fastrpc
prop_strings "$WORK/disabled/dt/soc@0/remoteproc@6800000/status" disabled
expect "disabled allocator is ignored" 1 check disabled

# Broken allocators are reported, not skipped.
make_board "$WORK/novmids" size qcom,glymur-fastrpc qcom,kaanapali-fastrpc
rm "$WORK/novmids/dt/soc@0/remoteproc@6800000/glink-edge/fastrpc/qcom,vmids"
expect "missing qcom,vmids is a failure" 2 check novmids

make_board "$WORK/nopool" none qcom,fastrpc
expect "pool with neither reg nor size is a failure" 2 check nopool

make_board "$WORK/badphandle" reg qcom,fastrpc
prop_u32 "$WORK/badphandle/dt/soc@0/remoteproc@6800000/glink-edge/fastrpc/memory-region" 78
expect "unresolved memory-region is a failure" 2 check badphandle

make_board "$WORK/pooloff" size qcom,fastrpc
prop_strings "$WORK/pooloff/dt/reserved-memory/adsp-rpc-remote-heap/status" disabled
expect "disabled pool is a failure" 2 check pooloff

make_board "$WORK/unbound" size qcom,glymur-fastrpc qcom,kaanapali-fastrpc
rm "$WORK/unbound/rpmsg/devices/rpmsg0/driver"
expect "allocator without a bound driver is a failure" 2 check unbound

make_board "$WORK/otherdrv" size qcom,glymur-fastrpc qcom,kaanapali-fastrpc
mkdir -p "$WORK/otherdrv/rpmsg/drivers/other"
ln -sfn "$WORK/otherdrv/rpmsg/drivers/other" "$WORK/otherdrv/rpmsg/devices/rpmsg0/driver"
expect "allocator bound to another driver is a failure" 2 check otherdrv

printf '%s checks, %s failures\n' "$checks" "$failures"
[ "$failures" -eq 0 ]
