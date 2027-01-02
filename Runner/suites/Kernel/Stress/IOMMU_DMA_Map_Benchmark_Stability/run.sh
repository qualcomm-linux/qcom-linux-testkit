#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Stability: repeated bind/run/unbind cycles of the kernel DMA map benchmark
# with DMA-API, file descriptor and memory health checks.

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

TESTNAME="IOMMU_DMA_Map_Benchmark_Stability"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# Seed the clock and let time sync settle before the first verdict line, so
# log timestamps match the job (durations use a monotonic clock).
ensure_reasonable_clock || log_warn "System clock still looks invalid; log timestamps may be wrong"
wait_for_time_sync || log_warn "System clock is not synchronized after the bounded wait; measured durations use a monotonic clock"
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DEVICE=""
ITERATIONS=10
SECONDS_RUN=2
FREE_ENTRIES_SLACK=64
SLAB_GROWTH_KB=32768
FAULT_REGEX='dma_map_benchmark|map_benchmark|arm-smmu|iommu|DMA-API'
OUT_DIR=""

usage() {
    cat <<EOF2
Usage: $0 [--iterations N] [--seconds N] [--slab-growth-kb N] [--device NAME] [--help]
  SUnreclaim may grow by at most --slab-growth-kb (default $SLAB_GROWTH_KB) after iteration 1.
  Runs N bind/run/unbind cycles (default $ITERATIONS) of $SECONDS_RUN s each.
EOF2
}


while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --device) DEVICE="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --iterations) ITERATIONS="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --seconds) SECONDS_RUN="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --slab-growth-kb) SLAB_GROWTH_KB="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
if ! is_unsigned_number "$ITERATIONS" || ! is_unsigned_number "$SECONDS_RUN" || ! is_unsigned_number "$SLAB_GROWTH_KB"; then
    test_result_finish FAIL "Invalid --iterations '$ITERATIONS' or --seconds '$SECONDS_RUN' or --slab-growth-kb '$SLAB_GROWTH_KB'"
fi
if [ "$ITERATIONS" -lt 1 ] || [ "$SECONDS_RUN" -lt 1 ] || [ "$SECONDS_RUN" -gt 300 ]; then
    test_result_finish FAIL "Invalid --iterations $ITERATIONS or --seconds $SECONDS_RUN (seconds 1..300)"
fi

cleanup() {
    dmb_cleanup
}
trap 'cleanup' EXIT
trap 'cleanup; test_result_finish FAIL "interrupted"' HUP INT TERM

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies python3 awk grep readlink; then
    test_result_finish SKIP "Image-provided utilities python3 awk grep readlink are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence directory under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "kernel: $(uname -r 2>/dev/null) iterations=$ITERATIONS seconds=$SECONDS_RUN"

dmb_prepare "$DEVICE" "$OUT_DIR"
target=$DMB_TARGET
mark=$DMB_MARK

fd_count() { find "/proc/$$/fd" -type l 2>/dev/null | wc -l | tr -d ' '; }

dmb_api_baseline
fd0=$(fd_count)
log_info "Baseline: fds=$fd0 MemAvailable=$(meminfo_kb MemAvailable)kB SUnreclaim=$(meminfo_kb SUnreclaim)kB api_error_count=${DMB_API_ERR0:-n/a} api_free=${DMB_API_FREE0:-n/a}"

slab_base=""
i=0
bad=""
while [ "$i" -lt "$ITERATIONS" ]; do
    i=$((i + 1))
    if [ "$i" -gt 1 ]; then
        if ! dmb_unbind; then
            bad="iteration $i: restoring $target failed"; break
        fi
        if ! dmb_bind "$target" || ! dmb_wait_node 5; then
            bad="iteration $i: rebinding $target did not recreate $DMB_DEBUGFS/dma_map_benchmark"; break
        fi
    fi
    g=1
    case $((i % 3)) in 1) g=512 ;; 2) g=1 ;; 0) g=511 ;; esac
    dmb_run_client "$OUT_DIR/iteration.txt" --granule "$g" --threads 2 --dir bidirectional --dma-bits 32 --seconds "$SECONDS_RUN" || true
    line=$(cat "$OUT_DIR/iteration.txt")
    rc=$(dmb_field rc "$line" || true)
    m=$(dmb_field map_100ns "$line" || true)
    u=$(dmb_field unmap_100ns "$line" || true)
    fd=$(fd_count)
    log_info "iteration $i/$ITERATIONS granule=$g: $line | fds=$fd SUnreclaim=$(meminfo_kb SUnreclaim)kB MemAvailable=$(meminfo_kb MemAvailable)kB"
    if [ "$rc" != 0 ]; then
        bad="iteration $i: ioctl failed: $line"; break
    fi
    if ! is_unsigned_number "$m" || ! is_unsigned_number "$u" || { [ "$m" -eq 0 ] && [ "$u" -eq 0 ]; }; then
        bad="iteration $i: no latency data: $line"; break
    fi
    su=$(meminfo_kb SUnreclaim)
    if [ "$i" -eq 1 ]; then
        slab_base=$su
    elif is_unsigned_number "$su" && is_unsigned_number "$slab_base" && [ "$su" -gt $((slab_base + SLAB_GROWTH_KB)) ]; then
        bad="iteration $i: SUnreclaim grew $slab_base -> $su kB (limit +$SLAB_GROWTH_KB kB after iteration 1), kernel allocations survive unbind"; break
    fi
    if [ "$fd" -gt "$fd0" ]; then
        bad="iteration $i: open file descriptors grew $fd0 -> $fd"; break
    fi
    if ! api_bad=$(dmb_api_violation "$FREE_ENTRIES_SLACK"); then
        bad="iteration $i: $api_bad"; break
    fi
done
if [ -z "$bad" ]; then
    if [ ! -e "$DMB_DEBUGFS/dma_map_benchmark" ]; then
        bad="after $ITERATIONS iterations $DMB_DEBUGFS/dma_map_benchmark is missing, driver no longer bound"
    else
        dmb_run_client "$OUT_DIR/final.txt" --granule 1 --threads 1 --dir bidirectional --dma-bits 32 --seconds 1 || true
        line=$(cat "$OUT_DIR/final.txt")
        if [ "$(dmb_field rc "$line" || true)" != 0 ]; then
            bad="after $ITERATIONS iterations the node no longer answers: $line"
        fi
    fi
fi
if [ -n "$bad" ]; then
    test_result_record FAIL "$bad"
else
    test_result_record PASS "$ITERATIONS bind/run/unbind iterations: ioctl ok, fds stable at $fd0, no DMA-API error or leak, SUnreclaim within +$SLAB_GROWTH_KB kB"
fi
log_info "End: fds=$(fd_count) MemAvailable=$(meminfo_kb MemAvailable)kB SUnreclaim=$(meminfo_kb SUnreclaim)kB (SUnreclaim is gated per iteration, MemAvailable is system-wide and only logged)"

dmb_kernel_window_check "$mark" "$OUT_DIR" "$DMB_SMMU_REGEX" "$FAULT_REGEX"

cleanup
test_result_finish
