#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Functional validation of the kernel DMA map benchmark on an IOMMU-attached
# platform device: ioctl positive paths, boundaries and negative errors.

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
FAULT_REGEX='dma_map_benchmark|map_benchmark|arm-smmu|iommu|DMA-API'
OUT_DIR=""
CLEANED=0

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
        --seconds) SECONDS_RUN="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --wide-bits) WIDE_BITS="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        --cycles) CYCLES="${2:-}"; shift 2 || test_result_finish FAIL "Option $1 needs a value" ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done
val=""
for v in SECONDS_RUN WIDE_BITS CYCLES; do
    eval "val=\${$v}"
    is_uint "$val" || test_result_finish FAIL "Invalid $v '$val', expected an unsigned integer"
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
    [ "$CLEANED" -eq 1 ] && return 0
    CLEANED=1
    if [ -n "$DMB_DEV" ]; then
        if dmb_unbind; then
            log_info "Cleanup: $DMB_DEV unbound from $DMB_DRIVER, driver_override and previous driver restored"
        else
            log_fail "Cleanup: could not restore every state of $DMB_DEV (driver_override or previous driver)"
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

api_err0=$(dmb_api_read error_count || true)
api_free0=$(dmb_api_read num_free_entries || true)
if [ -n "$api_err0" ]; then
    log_info "DMA-API debug present: error_count=$api_err0 num_free_entries=${api_free0:-n/a}"
else
    log_info "DMA-API debug (CONFIG_DMA_API_DEBUG) not present, error_count and leak checks not applicable"
fi

# call <label> <client args...>: run the client, keep its line in $LINE.
call() {
    call_label=$1
    shift
    LINE=$(dmb_client "$@")
    log_info "  $call_label: $LINE"
    C_RC=$(dmb_field rc "$LINE" || true)
    C_ERR=$(dmb_field errname "$LINE" || true)
    C_MAP=$(dmb_field map_100ns "$LINE" || true)
    C_UNMAP=$(dmb_field unmap_100ns "$LINE" || true)
}

# expect_ok <label> <client args...>: rc 0 and a measured, bounded latency.
expect_ok() {
    eo_label=$1
    shift
    call "$eo_label" "$@" --seconds "$SECONDS_RUN"
    if [ "$C_RC" != 0 ]; then
        test_result_record FAIL "$eo_label: ioctl failed rc=${C_RC:-?} errno=${C_ERR:-?}: $LINE"
        return 1
    fi
    if ! is_uint "$C_MAP" || ! is_uint "$C_UNMAP" || [ "$C_MAP" -gt 1000000000000 ] || [ "$C_UNMAP" -gt 1000000000000 ]; then
        test_result_record FAIL "$eo_label: unparsable or overflowed latency: $LINE"
        return 1
    fi
    if [ "$C_MAP" -eq 0 ] && [ "$C_UNMAP" -eq 0 ]; then
        test_result_record FAIL "$eo_label: map and unmap average are both 0 (100 ns units), no data: $LINE"
        return 1
    fi
    test_result_record PASS "$eo_label: map=$((C_MAP * 100))ns unmap=$((C_UNMAP * 100))ns"
    return 0
}

# expect_einval <label> <client args...>: the driver must reject with EINVAL
# (map_benchmark_ioctl validates before running any thread).
expect_einval() {
    ee_label=$1
    shift
    call "$ee_label" "$@"
    if [ "$C_RC" = "-1" ] && [ "$C_ERR" = "EINVAL" ]; then
        test_result_record PASS "$ee_label: rejected with EINVAL"
    else
        test_result_record FAIL "$ee_label: expected rc=-1 errno=EINVAL, got rc=${C_RC:-?} errno=${C_ERR:-?}: $LINE"
    fi
}

# api_check <label>: DMA-API error_count unchanged and no leaked mappings.
api_check() {
    [ -n "$api_err0" ] || return 0
    ac_err=$(dmb_api_read error_count || true)
    ac_free=$(dmb_api_read num_free_entries || true)
    if [ -z "$ac_err" ]; then
        log_warn "$1: DMA-API error_count unreadable, error growth unverified"
    elif [ "$ac_err" -gt "$api_err0" ]; then
        test_result_record FAIL "$1: DMA-API debug error_count grew $api_err0 -> $ac_err"
        api_err0=$ac_err
    else
        test_result_record PASS "$1: DMA-API error_count unchanged at $ac_err"
    fi
    if [ -n "$api_free0" ] && [ -n "$ac_free" ]; then
        if [ "$ac_free" -lt $((api_free0 - FREE_ENTRIES_SLACK)) ]; then
            test_result_record FAIL "$1: DMA-API num_free_entries fell $api_free0 -> $ac_free (more than $FREE_ENTRIES_SLACK), mappings leaked"
        else
            test_result_record PASS "$1: DMA-API num_free_entries $api_free0 -> $ac_free, no mapping leak"
        fi
    fi
}

ncpu=$(online_cpu_count)

log_info "Case group 1: sanity"
expect_ok "sanity granule=1 threads=1 bidirectional dma_bits=32" --granule 1 --threads 1 --dir bidirectional --dma-bits 32
api_check "sanity"

log_info "Case group 2: granule boundaries (1, 2, 16, 511 = 2M-4K, 512 = 2M, 1024 = driver maximum)"
for g in 1 2 16 511 512 1024; do
    expect_ok "granule=$g" --granule "$g" --threads 1 --dir bidirectional --dma-bits 32
done
api_check "granules"

log_info "Case group 3: DMA directions"
for d in bidirectional to-device from-device; do
    expect_ok "dir=$d" --granule 1 --threads 1 --dir "$d" --dma-bits 32
done
api_check "directions"

log_info "Case group 4: DMA mask widths 32 and $WIDE_BITS"
expect_ok "dma_bits=32" --granule 1 --threads 1 --dir bidirectional --dma-bits 32
call "dma_bits=$WIDE_BITS" --granule 1 --threads 1 --dir bidirectional --dma-bits "$WIDE_BITS" --seconds "$SECONDS_RUN"
if [ "$C_RC" = 0 ]; then
    test_result_record PASS "dma_bits=$WIDE_BITS: accepted, map=$((C_MAP * 100))ns unmap=$((C_UNMAP * 100))ns"
elif [ "$C_ERR" = "EINVAL" ]; then
    # map_benchmark_ioctl returns EINVAL when dma_set_mask() refuses the
    # width, which depends on the device's addressing capability.
    log_warn "dma_bits=$WIDE_BITS: dma_set_mask refused by the device (EINVAL), width unsupported on $target"
    WIDE_NOTE="dma_bits=$WIDE_BITS refused by $target (EINVAL), wide mask NOT covered"
    for nb in 40 36; do
        [ "$nb" -lt "$WIDE_BITS" ] || continue
        call "dma_bits=$nb" --granule 1 --threads 1 --dir bidirectional --dma-bits "$nb" --seconds "$SECONDS_RUN"
        if [ "$C_RC" = 0 ]; then
            test_result_record PASS "dma_bits=$nb (fallback, $WIDE_BITS refused): accepted, map=$((C_MAP * 100))ns unmap=$((C_UNMAP * 100))ns"
            WIDE_NOTE="$WIDE_NOTE; fallback width $nb measured"
            break
        fi
    done
    log_warn "$WIDE_NOTE"
else
    test_result_record FAIL "dma_bits=$WIDE_BITS: ioctl failed rc=${C_RC:-?} errno=${C_ERR:-?}: $LINE"
fi
api_check "dma_bits"

log_info "Note: sg mode reaches dma_map_sg only on kernels whose struct map_benchmark has map_mode (kernel $(uname -r 2>/dev/null)); older kernels ignore the byte and run single mode"
log_info "Case group 5: scatter-gather mode (granule = number of one-page entries)"
for g in 1 16 512; do
    expect_ok "sg granule=$g" --granule "$g" --threads 1 --dir bidirectional --dma-bits 32 --mode sg
done
api_check "sg"

log_info "Case group 6: one thread per online CPU ($ncpu)"
expect_ok "threads=$ncpu" --granule 1 --threads "$ncpu" --dir bidirectional --dma-bits 32
api_check "threads"

log_info "Case group 7: negative ioctl arguments (driver validates before running)"
expect_einval "threads=0" --granule 1 --threads 0 --seconds 1
expect_einval "threads=1025" --granule 1 --threads 1025 --seconds 1
expect_einval "seconds=0" --granule 1 --threads 1 --seconds 0
expect_einval "seconds=301" --granule 1 --threads 1 --seconds 301
expect_einval "granule=0" --granule 0 --threads 1 --seconds 1
expect_einval "granule=1025" --granule 1025 --threads 1 --seconds 1
expect_einval "direction=3" --granule 1 --threads 1 --seconds 1 --raw-dir 3
expect_einval "trans_ns=10000001" --granule 1 --threads 1 --seconds 1 --trans-ns 10000001
expect_einval "node=9999" --granule 1 --threads 1 --seconds 1 --node 9999
expect_ok "valid call after the rejected ones" --granule 1 --threads 1 --dir bidirectional --dma-bits 32
api_check "negative"

log_info "Case group 8: $CYCLES bind/run/unbind cycles"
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
    if ! expect_ok "cycle $cy granule=1" --granule 1 --threads 1 --dir bidirectional --dma-bits 32; then
        CYCLE_BROKE=1
        break
    fi
done
api_check "cycles"
if [ "$CYCLE_BROKE" -eq 1 ]; then
    log_fail "Bind cycle failed, exclusivity group needs a working node and is not run"
    dmesg 2>/dev/null | grep -E 'dma_map_benchmark|map_benchmark|iommu|arm-smmu' | tail -n 30 | sed 's/^/[KERNEL-BIND] /'
fi

log_info "Case group 9: the driver serves one device only"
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
    expect_ok "first device still usable after the refused bind" --granule 1 --threads 1 --dir bidirectional --dma-bits 32
fi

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
    log_warn "Kernel log window unavailable (dmesg not readable), faults unverified"
fi

[ -z "$WIDE_NOTE" ] || log_info "Summary: $WIDE_NOTE"
cleanup
test_result_finish
