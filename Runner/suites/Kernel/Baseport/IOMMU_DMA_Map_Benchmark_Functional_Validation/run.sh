#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Functional validation of the kernel DMA map benchmark on an IOMMU-attached
# platform device: ioctl positive paths and boundaries, bind cycles and
# single-device exclusivity. The EINVAL argument checks are in
# IOMMU_DMA_Map_Benchmark_Negative_Validation.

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

TESTNAME="IOMMU_DMA_Map_Benchmark_Functional_Validation"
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
WIDE_BITS=48
CYCLES=3
CYCLE_BROKE=0
WIDE_NOTE=""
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
  --seconds N       seconds per benchmark call (1..300), default $SECONDS_RUN
  --wide-bits N     second dma_bits value, default $WIDE_BITS
  --cycles N        bind/run/unbind cycles, default $CYCLES
  --help
EOF2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --device) DEVICE="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --seconds) SECONDS_RUN="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --wide-bits) WIDE_BITS="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --cycles) CYCLES="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
val=""
for v in SECONDS_RUN WIDE_BITS CYCLES; do
    eval "val=\${$v}"
    is_unsigned_number "$val" || test_result_finish FAIL "Invalid $v '$val', expected an unsigned integer"
done
if [ "$SECONDS_RUN" -lt 1 ] || [ "$SECONDS_RUN" -gt 300 ]; then
    test_result_finish FAIL "Invalid --seconds $SECONDS_RUN, the driver accepts 1..300"
fi
if [ "$WIDE_BITS" -lt 33 ] || [ "$WIDE_BITS" -gt 64 ]; then
    test_result_finish FAIL "Invalid --wide-bits $WIDE_BITS, expected 33..64"
fi
if [ "$CYCLES" -lt 1 ]; then
    test_result_finish FAIL "Invalid --cycles 0"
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
log_info "Benchmark node ready for $target, ${SECONDS_RUN}s per call"

dmb_api_baseline

ncpu=$(online_cpu_count)

log_info "Case group 1: sanity"
dmb_expect_ok "sanity granule=1 threads=1 bidirectional dma_bits=32" "$SECONDS_RUN" --granule 1 --threads 1 --dir bidirectional --dma-bits 32
dmb_api_check "sanity" "$FREE_ENTRIES_SLACK"

log_info "Case group 2: granule boundaries (1, 2, 16, 511 = 2M-4K, 512 = 2M, 1024 = driver maximum)"
for g in 1 2 16 511 512 1024; do
    dmb_expect_ok "granule=$g" "$SECONDS_RUN" --granule "$g" --threads 1 --dir bidirectional --dma-bits 32
done
dmb_api_check "granules" "$FREE_ENTRIES_SLACK"

log_info "Case group 3: DMA directions"
for d in bidirectional to-device from-device; do
    dmb_expect_ok "dir=$d" "$SECONDS_RUN" --granule 1 --threads 1 --dir "$d" --dma-bits 32
done
dmb_api_check "directions" "$FREE_ENTRIES_SLACK"

log_info "Case group 4: DMA mask widths 32 and $WIDE_BITS"
dmb_expect_ok "dma_bits=32" "$SECONDS_RUN" --granule 1 --threads 1 --dir bidirectional --dma-bits 32
dmb_call "dma_bits=$WIDE_BITS" --granule 1 --threads 1 --dir bidirectional --dma-bits "$WIDE_BITS" --seconds "$SECONDS_RUN"
if [ "$DMB_RC" = 0 ]; then
    dmb_check_ok "dma_bits=$WIDE_BITS" || true
elif [ "$DMB_ERR" = "EINVAL" ]; then
    # map_benchmark_ioctl returns EINVAL when dma_set_mask() refuses the
    # width, which depends on the device's addressing capability.
    log_warn "dma_bits=$WIDE_BITS: dma_set_mask refused by the device (EINVAL), width unsupported on $target"
    WIDE_NOTE="dma_bits=$WIDE_BITS refused by $target (EINVAL), wide mask NOT covered"
    for nb in 40 36; do
        [ "$nb" -lt "$WIDE_BITS" ] || continue
        dmb_call "dma_bits=$nb" --granule 1 --threads 1 --dir bidirectional --dma-bits "$nb" --seconds "$SECONDS_RUN"
        if [ "$DMB_RC" = 0 ]; then
            dmb_check_ok "dma_bits=$nb (fallback, $WIDE_BITS refused)" || true
            WIDE_NOTE="$WIDE_NOTE; fallback width $nb tried"
            break
        elif [ "$DMB_ERR" != "EINVAL" ]; then
            test_result_record FAIL "dma_bits=$nb (fallback): ioctl failed rc=${DMB_RC:-?} errno=${DMB_ERR:-?}: $DMB_LINE"
            break
        fi
    done
    log_warn "$WIDE_NOTE"
else
    test_result_record FAIL "dma_bits=$WIDE_BITS: ioctl failed rc=${DMB_RC:-?} errno=${DMB_ERR:-?}: $DMB_LINE"
fi
dmb_api_check "dma_bits" "$FREE_ENTRIES_SLACK"

log_info "Case group 5: scatter-gather mode (granule = number of one-page entries), when the driver has map_mode"
dmb_probe_map_mode
case $? in
    0)
        for g in 1 16 512; do
            dmb_expect_ok "sg granule=$g" "$SECONDS_RUN" --granule "$g" --threads 1 --dir bidirectional --dma-bits 32 --mode sg
        done
        dmb_api_check "sg" "$FREE_ENTRIES_SLACK"
        ;;
    1)
        log_warn "Case group 5 (scatter-gather) not covered: the driver ignores map_mode (kernel ${DMB_KVER:-unknown}, map_mode ships from v7.1), so --mode sg would run dma_map_single"
        ;;
    *)
        log_warn "Case group 5 (scatter-gather) not run: the map_mode probe failed (FAIL above)"
        ;;
esac

log_info "Case group 6: one thread per online CPU ($ncpu)"
dmb_expect_ok "threads=$ncpu" "$SECONDS_RUN" --granule 1 --threads "$ncpu" --dir bidirectional --dma-bits 32
dmb_api_check "threads" "$FREE_ENTRIES_SLACK"

log_info "Case group 7: $CYCLES bind/run/unbind cycles"
cy=0
while [ "$cy" -lt "$CYCLES" ]; do
    cy=$((cy + 1))
    if ! dmb_unbind; then
        test_result_record FAIL "cycle $cy: restoring $target failed"
        CYCLE_BROKE=1
        break
    fi
    w=0
    while [ -e "$DMB_DEBUGFS/dma_map_benchmark" ] && [ "$w" -lt 5 ]; do
        sleep 1
        w=$((w + 1))
    done
    if [ -e "$DMB_DEBUGFS/dma_map_benchmark" ]; then
        test_result_record FAIL "cycle $cy: $DMB_DEBUGFS/dma_map_benchmark still present 5 s after unbind"
        CYCLE_BROKE=1
        break
    fi
    if ! dmb_bind "$target" || ! dmb_wait_node 5; then
        test_result_record FAIL "cycle $cy: rebinding $target did not recreate $DMB_DEBUGFS/dma_map_benchmark"
        CYCLE_BROKE=1
        break
    fi
    if ! dmb_expect_ok "cycle $cy granule=1" "$SECONDS_RUN" --granule 1 --threads 1 --dir bidirectional --dma-bits 32; then
        CYCLE_BROKE=1
        break
    fi
done
dmb_api_check "cycles" "$FREE_ENTRIES_SLACK"
if [ "$CYCLE_BROKE" -eq 1 ]; then
    log_fail "Bind cycle failed, exclusivity group needs a working node and is not run"
    dmesg 2>/dev/null | grep -E 'dma_map_benchmark|map_benchmark|iommu|arm-smmu' | tail -n 30 | sed 's/^/[KERNEL-BIND] /'
fi

log_info "Case group 8: the driver serves one device only"
second=""
if [ "$CYCLE_BROKE" -eq 0 ]; then
    second=$(dmb_candidates | awk -v t="$target" '$1 != t { print $1; exit }')
fi
if [ -z "$second" ]; then
    log_info "No second candidate or earlier cycle failure, exclusivity case not run"
else
    sdir=$(dmb_dev_dir "$second")
    printf '%s' "$DMB_DRIVER" >"$sdir/driver_override" 2>/dev/null || true
    if printf '%s' "$second" >"$DMB_PLATFORM_ROOT/drivers/$DMB_DRIVER/bind" 2>/dev/null; then
        test_result_record FAIL "A second device $second bound to $DMB_DRIVER while $target is bound, the probe must fail"
        printf '%s' "$second" >"$DMB_PLATFORM_ROOT/drivers/$DMB_DRIVER/unbind" 2>/dev/null || true
    else
        test_result_record PASS "Binding second device $second was refused while $target is bound"
    fi
    printf '\n' >"$sdir/driver_override" 2>/dev/null || true
    dmb_expect_ok "first device still usable after the refused bind" "$SECONDS_RUN" --granule 1 --threads 1 --dir bidirectional --dma-bits 32
fi

dmb_kernel_window_check "$mark" "$OUT_DIR"

[ -z "$WIDE_NOTE" ] || log_info "Summary: $WIDE_NOTE"
cleanup
test_result_finish
