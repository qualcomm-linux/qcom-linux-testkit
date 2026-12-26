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
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

DEVICE=""
ITERATIONS=10
SECONDS_RUN=2
FREE_ENTRIES_SLACK=64
SLAB_GROWTH_KB=32768
FAULT_REGEX='dma_map_benchmark|map_benchmark|arm-smmu|iommu|DMA-API'
OUT_DIR=""
CLEANED=0

usage() {
    cat <<EOF2
Usage: $0 [--iterations N] [--seconds N] [--slab-growth-kb N] [--device NAME] [--help]
  SUnreclaim may grow by at most --slab-growth-kb (default $SLAB_GROWTH_KB) after iteration 1.
  Runs N bind/run/unbind cycles (default $ITERATIONS) of $SECONDS_RUN s each.
EOF2
}

is_uint() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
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
if ! is_uint "$ITERATIONS" || ! is_uint "$SECONDS_RUN" || ! is_uint "$SLAB_GROWTH_KB"; then
    test_result_finish FAIL "Invalid --iterations '$ITERATIONS' or --seconds '$SECONDS_RUN' or --slab-growth-kb '$SLAB_GROWTH_KB'"
fi
if [ "$ITERATIONS" -lt 1 ] || [ "$SECONDS_RUN" -lt 1 ] || [ "$SECONDS_RUN" -gt 300 ]; then
    test_result_finish FAIL "Invalid --iterations $ITERATIONS or --seconds $SECONDS_RUN (seconds 1..300)"
fi

cleanup() {
    [ "$CLEANED" -eq 1 ] && return 0
    CLEANED=1
    if [ -n "$DMB_DEV" ]; then
        if dmb_unbind; then
            log_info "Cleanup: $DMB_DEV unbound from $DMB_DRIVER, driver_override and previous driver restored"
        else
            log_fail "Cleanup: could not restore every state of $DMB_DEV"
            test_result_record FAIL "Cleanup could not restore the state of $DMB_DEV" || true
            if [ "${TEST_RESULT_FINALIZED:-0}" -eq 1 ]; then
                printf '%s FAIL\n' "$TESTNAME" >"$RES_FILE"
            fi
        fi
    fi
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
meminfo_kb() { awk -v k="$1:" '$1 == k { print $2 }' /proc/meminfo 2>/dev/null; }

api_err0=$(dmb_api_read error_count || true)
api_free0=$(dmb_api_read num_free_entries || true)
fd0=$(fd_count)
log_info "Baseline: fds=$fd0 MemAvailable=$(meminfo_kb MemAvailable)kB SUnreclaim=$(meminfo_kb SUnreclaim)kB api_error_count=${api_err0:-n/a} api_free=${api_free0:-n/a}"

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
    line=$(dmb_client --granule "$g" --threads 2 --dir bidirectional --dma-bits 32 --seconds "$SECONDS_RUN")
    rc=$(dmb_field rc "$line" || true)
    m=$(dmb_field map_100ns "$line" || true)
    u=$(dmb_field unmap_100ns "$line" || true)
    fd=$(fd_count)
    log_info "iteration $i/$ITERATIONS granule=$g: $line | fds=$fd SUnreclaim=$(meminfo_kb SUnreclaim)kB MemAvailable=$(meminfo_kb MemAvailable)kB"
    if [ "$rc" != 0 ]; then
        bad="iteration $i: ioctl failed: $line"; break
    fi
    if ! is_uint "$m" || ! is_uint "$u" || { [ "$m" -eq 0 ] && [ "$u" -eq 0 ]; }; then
        bad="iteration $i: no latency data: $line"; break
    fi
    su=$(meminfo_kb SUnreclaim)
    if [ "$i" -eq 1 ]; then
        slab_base=$su
    elif is_uint "$su" && is_uint "$slab_base" && [ "$su" -gt $((slab_base + SLAB_GROWTH_KB)) ]; then
        bad="iteration $i: SUnreclaim grew $slab_base -> $su kB (limit +$SLAB_GROWTH_KB kB after iteration 1), kernel allocations survive unbind"; break
    fi
    if [ "$fd" -gt "$fd0" ]; then
        bad="iteration $i: open file descriptors grew $fd0 -> $fd"; break
    fi
    if [ -n "$api_err0" ]; then
        e=$(dmb_api_read error_count || true)
        if [ -n "$e" ] && [ "$e" -gt "$api_err0" ]; then
            bad="iteration $i: DMA-API error_count grew $api_err0 -> $e"; break
        fi
        f=$(dmb_api_read num_free_entries || true)
        if [ -n "$f" ] && [ -n "$api_free0" ] && [ "$f" -lt $((api_free0 - FREE_ENTRIES_SLACK)) ]; then
            bad="iteration $i: DMA-API num_free_entries fell $api_free0 -> $f, mappings leaked"; break
        fi
    fi
done
if [ -z "$bad" ]; then
    if [ ! -e "$DMB_DEBUGFS/dma_map_benchmark" ]; then
        bad="after $ITERATIONS iterations $DMB_DEBUGFS/dma_map_benchmark is missing, driver no longer bound"
    else
        line=$(dmb_client --granule 1 --threads 1 --dir bidirectional --dma-bits 32 --seconds 1)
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

if [ -n "$mark" ] && kernel_log_since "$mark" "$OUT_DIR/kernel-during-test.log" 2>/dev/null; then
    kernel_log_filter_faults "$OUT_DIR/kernel-during-test.log" "$FAULT_REGEX" >"$OUT_DIR/kernel-faults.log" || true
    grep -E 'Unhandled (context|stream) fault|arm-smmu.*(fault|error)|DMA-API: |dma_map_(single|sg) failed' "$OUT_DIR/kernel-during-test.log" >"$OUT_DIR/kernel-smmu.log" 2>/dev/null || true
    if [ -s "$OUT_DIR/kernel-faults.log" ] || [ -s "$OUT_DIR/kernel-smmu.log" ]; then
        log_file_with_label KERNEL-FAULTS "$OUT_DIR/kernel-faults.log" 60
        log_file_with_label KERNEL-SMMU "$OUT_DIR/kernel-smmu.log" 60
        test_result_record FAIL "Kernel log shows IOMMU, DMA-API or benchmark faults during the run (blocks above)"
    else
        test_result_record PASS "No IOMMU context fault, DMA-API warning or benchmark fault in the kernel log window"
    fi
else
    log_warn "Kernel log window unavailable, faults unverified"
fi

cleanup
test_result_finish
