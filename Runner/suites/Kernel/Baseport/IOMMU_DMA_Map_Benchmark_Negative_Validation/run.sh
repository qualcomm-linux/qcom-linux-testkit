#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Negative ABI validation of the kernel DMA map benchmark ioctl on an
# IOMMU-attached platform device: every out-of-range argument that
# map_benchmark_ioctl() validates (kernel/dma/map_benchmark.c) must be
# rejected with EINVAL before any mapping thread runs, without DMA-API errors
# or IOMMU faults, and the node must still serve a valid call afterwards.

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
# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_dma_map_benchmark.sh"

TESTNAME="IOMMU_DMA_Map_Benchmark_Negative_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# Seed the clock and let time sync settle before the first verdict line, so
# log timestamps match the job (durations use a monotonic clock).
ensure_reasonable_clock || log_warn "System clock still looks invalid; log timestamps may be wrong"
wait_for_time_sync || log_warn "System clock is not synchronized after the bounded wait; measured durations use a monotonic clock"
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DEVICE=""
SECONDS_RUN=1
# num_free_entries is a system-wide DMA-API debug counter other drivers move
# too, so a mapping leak is a drop larger than this many entries.
FREE_ENTRIES_SLACK=64
OUT_DIR=""

usage() {
    cat <<EOF2
Usage: $0 [options]
  --device NAME     platform device to bind (unbound from its driver and
                    restored on exit); default is the first unbound
                    IOMMU-attached platform device
  --seconds N       seconds of the valid calls before and after the rejected
                    ones (1..300), default $SECONDS_RUN
  --help
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --device) DEVICE="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --seconds) SECONDS_RUN="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
is_unsigned_number "$SECONDS_RUN" || test_result_finish FAIL "Invalid --seconds '$SECONDS_RUN', expected an unsigned integer"
if [ "$SECONDS_RUN" -lt 1 ] || [ "$SECONDS_RUN" -gt 300 ]; then
    test_result_finish FAIL "Invalid --seconds $SECONDS_RUN, the driver accepts 1..300"
fi

cleanup() {
    dmb_cleanup
}
trap 'cleanup' EXIT
trap 'cleanup; test_result_finish FAIL "interrupted"' HUP INT TERM

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies python3 awk grep readlink; then
    test_result_finish SKIP "Image-provided utilities python3 awk grep readlink are unavailable for the DMA map benchmark client"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence directory under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "kernel: $(uname -r 2>/dev/null) cpus=$(online_cpu_count)"

dmb_prepare "$DEVICE" "$OUT_DIR"
target=$DMB_TARGET
mark=$DMB_MARK
log_info "Benchmark node ready for $target"
dmb_api_baseline

# A rejected call proves validation only when the same node accepts a valid one.
log_info "Step 1: valid call before the rejected ones"
if ! dmb_expect_ok "valid call before the rejected ones" "$SECONDS_RUN" --granule 1 --threads 1 --dir bidirectional --dma-bits 32; then
    dmb_kernel_window_check "$mark" "$OUT_DIR"
    cleanup
    test_result_finish FAIL "The benchmark node rejects a valid call, the EINVAL cases would prove nothing"
fi

log_info "Step 2: out-of-range ioctl arguments, each must fail with EINVAL"
dmb_expect_einval "threads=0 (minimum 1)" --granule 1 --threads 0 --seconds 1
dmb_expect_einval "threads=1025 (maximum 1024)" --granule 1 --threads 1025 --seconds 1
dmb_expect_einval "seconds=0 (minimum 1)" --granule 1 --threads 1 --seconds 0
dmb_expect_einval "seconds=301 (maximum 300)" --granule 1 --threads 1 --seconds 301
dmb_expect_einval "granule=0 (minimum 1)" --granule 0 --threads 1 --seconds 1
dmb_expect_einval "granule=1025 (maximum 1024)" --granule 1025 --threads 1 --seconds 1
dmb_expect_einval "direction=3 (valid 0..2)" --granule 1 --threads 1 --seconds 1 --raw-dir 3
dmb_expect_einval "dma_trans_ns=10000001 (maximum 10 ms)" --granule 1 --threads 1 --seconds 1 --trans-ns 10000001
dmb_expect_einval "node=9999 (not an online NUMA node)" --granule 1 --threads 1 --seconds 1 --node 9999
# map_mode first ships in v7.1 (dmb_kernel_has_map_mode); an older kernel
# ignores the byte, reads expansion[] and runs single mode.
if dmb_kernel_has_map_mode; then
    kver=$DMB_KVER
    dmb_expect_einval "map_mode=2 (valid 0..1, kernel $kver has map_mode)" --granule 1 --threads 1 --seconds 1 --raw-mode 2
else
    kver=$DMB_KVER
    dmb_call "map_mode=2 (kernel ${kver:-unknown} predates map_mode)" --granule 1 --threads 1 --seconds 1 --raw-mode 2
    if [ "$DMB_RC" = "-1" ] && [ "$DMB_ERR" = "EINVAL" ]; then
        test_result_record PASS "map_mode=2: rejected with EINVAL (map_mode backported to kernel $kver)"
    elif [ "$DMB_RC" = 0 ]; then
        log_info "map_mode=2: accepted by kernel ${kver:-unknown}, which predates map_mode (v7.1) and ignores the byte; the mode check is not part of this kernel"
    else
        test_result_record FAIL "map_mode=2 on kernel ${kver:-unknown}: expected rc 0 (byte ignored) or EINVAL, got rc=${DMB_RC:-?} errno=${DMB_ERR:-?}: $DMB_LINE"
    fi
fi
dmb_api_check "after the rejected calls" "$FREE_ENTRIES_SLACK"
if [ -n "$mark" ] && kernel_log_since "$mark" "$OUT_DIR/kernel-einval.log" 2>/dev/null; then
    grep -E 'invalid (map mode|thread number|duration seconds|transmission delay|numa node|granule size|DMA direction)' \
        "$OUT_DIR/kernel-einval.log" >"$OUT_DIR/kernel-einval-reasons.log" 2>/dev/null || true
    log_info "Kernel reasons for the rejections (pr_err of map_benchmark_ioctl):"
    log_file_with_label EINVAL-REASONS "$OUT_DIR/kernel-einval-reasons.log" 20
fi

log_info "Step 3: valid call after the rejected ones"
dmb_expect_ok "valid call after the rejected ones" "$SECONDS_RUN" --granule 1 --threads 1 --dir bidirectional --dma-bits 32
dmb_api_check "after the final valid call" "$FREE_ENTRIES_SLACK"

dmb_kernel_window_check "$mark" "$OUT_DIR"
cleanup
test_result_finish
