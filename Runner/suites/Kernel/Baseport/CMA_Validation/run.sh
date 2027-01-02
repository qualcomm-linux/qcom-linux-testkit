#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# ---------- Repo env + helpers ----------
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
    # No helpers are available yet, so write the result by hand. LAVA must
    # still find a result artifact, and the exit status is always zero.
    printf '%s %s\n' "CMA_Validation" "FAIL" >"./CMA_Validation.res" 2>/dev/null
    exit 0
fi

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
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
. "$TOOLS/lib_dmabuf.sh"

TESTNAME="CMA_Validation"
RES_FILE="./$TESTNAME.res"

if ! test_result_init "$TESTNAME" "$RES_FILE"; then
    printf '%s %s\n' "$TESTNAME" "FAIL" >"$RES_FILE" 2>/dev/null
    exit 0
fi

OUT_DIR="./${TESTNAME}_logs"
CMA_ACTIVE_CHECK="${CMA_ACTIVE_CHECK:-auto}"
CMA_ACTIVE_BYTES=1048576
CMA_ACTIVE_TIMEOUT=30
CMA_TOLERANCE_MIN_KB=4096
CMA_DEBUGFS_MOUNT="/sys/kernel/debug"
CMA_DEBUGFS_MOUNTED=0
CMA_INIT_PATTERN='cma: Reserved|created CMA memory pool|reserved mem: initialized node linux,cma|CMA:.*reserved'
CMA_ALLOC_FAIL_PATTERN='cma_alloc: .*alloc failed|Failed to allocate contiguous memory|dma_alloc_from_contiguous.*fail|cma:.*allocation failed'
CMA_DMESG_MODULES='cma|Reserved memory|OF: reserved mem|dma_alloc_from_contiguous|dma_contiguous'

# cma_cleanup
# Unmount debugfs only when this test mounted it. Returns 0 when nothing needs
# restoring or the unmount succeeded, 1 when the unmount failed.
cma_cleanup() {
    if [ "$CMA_DEBUGFS_MOUNTED" -eq 1 ]; then
        CMA_DEBUGFS_MOUNTED=0
        if ! umount "$CMA_DEBUGFS_MOUNT" 2>/dev/null; then
            log_error "Could not unmount debugfs that this test mounted at $CMA_DEBUGFS_MOUNT"
            return 1
        fi
        log_info "Unmounted debugfs that this test mounted at $CMA_DEBUGFS_MOUNT"
    fi
    return 0
}

# cma_meminfo_kb <key>
# Print the numeric kB value of a /proc/meminfo key, nothing when absent.
cma_meminfo_kb() {
    awk -v key="$1:" '$1 == key { print $2; exit }' /proc/meminfo 2>/dev/null
}

# cma_vmstat <key>
# Print the value of a /proc/vmstat counter, nothing when absent.
cma_vmstat() {
    awk -v key="$1" '$1 == key { print $2; exit }' /proc/vmstat 2>/dev/null
}

# cma_size_to_kb <size>
# Convert a kernel memparse() style size such as 64M, 512K, 1G or plain bytes
# to kB on stdout. Anything after an at sign (placement) is ignored. Returns 1
# for a value that is not understood.
cma_size_to_kb() {
    csk_val="${1%%@*}"
    csk_digits="${csk_val%%[!0-9]*}"
    [ -n "$csk_digits" ] || return 1
    csk_suffix="${csk_val#"$csk_digits"}"
    case "$csk_suffix" in
        '')
            printf '%s\n' $((csk_digits / 1024))
            ;;
        K|k)
            printf '%s\n' "$csk_digits"
            ;;
        M|m)
            printf '%s\n' $((csk_digits * 1024))
            ;;
        G|g)
            printf '%s\n' $((csk_digits * 1024 * 1024))
            ;;
        *)
            return 1
            ;;
    esac
}

# cma_cells_to_bytes <hex>
# Convert a big-endian device-tree property (one or two 32-bit cells, hex
# string from dt_property_hex) to a decimal byte count. Returns 1 otherwise.
cma_cells_to_bytes() {
    case "$1" in
        ????????|????????????????)
            ;;
        *)
            return 1
            ;;
    esac
    case "$1" in
        *[!0-9a-fA-F]*)
            return 1
            ;;
    esac
    printf '%s\n' $((0x$1))
}

# cma_tolerance_kb <expected-kb>
# Print the allowed shortfall, 5 percent of the expectation or
# CMA_TOLERANCE_MIN_KB, whichever is larger. The kernel rounds reservations to
# its CMA alignment, so an exact match is not expected.
cma_tolerance_kb() {
    ctk_tol=$(($1 / 20))
    if [ "$ctk_tol" -lt "$CMA_TOLERANCE_MIN_KB" ]; then
        ctk_tol="$CMA_TOLERANCE_MIN_KB"
    fi
    printf '%s\n' "$ctk_tol"
}

# cma_parse_cmdline
# Sets CMDLINE_CMA_RAW and CMDLINE_CMA_KB from the last cma= token of
# /proc/cmdline and logs related cma_pernuma=/numa_cma= overrides.
cma_parse_cmdline() {
    CMDLINE_CMA_RAW=""
    CMDLINE_CMA_KB=""
    cpc_cmdline=$(cat /proc/cmdline 2>/dev/null || true)
    log_info "Kernel command line: ${cpc_cmdline:-unavailable}"
    # shellcheck disable=SC2086
    set -- $cpc_cmdline
    for cpc_tok in "$@"; do
        case "$cpc_tok" in
            cma=*)
                CMDLINE_CMA_RAW="${cpc_tok#cma=}"
                ;;
            cma_pernuma=*|numa_cma=*)
                log_info "Per-NUMA CMA override on command line: $cpc_tok"
                ;;
        esac
    done
    if [ -n "$CMDLINE_CMA_RAW" ]; then
        CMDLINE_CMA_KB=$(cma_size_to_kb "$CMDLINE_CMA_RAW" || true)
    fi
}

# cma_parse_dt
# Parse enabled reserved-memory nodes. Sets DT_CMA_POOLS (reusable
# shared-dma-pool or linux,cma-default nodes), DT_CMA_DEFAULT, DT_CMA_SUM_KB
# (sum of known pool sizes), DT_CMA_UNSIZED and DT_CMA_BAD (default node that
# the kernel would reject), and logs each candidate node.
cma_parse_dt() {
    DT_CMA_POOLS=0
    DT_CMA_DEFAULT=0
    DT_CMA_SUM_KB=0
    DT_CMA_UNSIZED=0
    DT_CMA_BAD=0
    cpd_list="$OUT_DIR/dt_reserved_memory_nodes.list"
    : >"$cpd_list"
    dt_list_enabled_reserved_memory_nodes "$DT_ROOT" >"$cpd_list" || return 1
    log_info "Enabled reserved-memory nodes: $(kernel_count_lines <"$cpd_list")"

    while IFS= read -r cpd_node || [ -n "$cpd_node" ]; do
        [ -n "$cpd_node" ] || continue
        cpd_name="${cpd_node##*/}"
        cpd_compat=$(dt_property_text "$cpd_node" compatible 2>/dev/null || true)
        cpd_dma=0
        case " $cpd_compat " in
            *" shared-dma-pool "*)
                cpd_dma=1
                ;;
        esac
        cpd_default=0
        if dt_node_has_property "$cpd_node" linux,cma-default; then
            cpd_default=1
        fi
        if [ "$cpd_dma" -eq 0 ] && [ "$cpd_default" -eq 0 ]; then
            continue
        fi

        cpd_reusable=no
        if dt_node_has_property "$cpd_node" reusable; then
            cpd_reusable=yes
        fi
        cpd_nomap=no
        if dt_node_has_property "$cpd_node" no-map; then
            cpd_nomap=yes
        fi

        cpd_size="unspecified"
        cpd_size_kb=""
        cpd_hex=$(dt_property_hex "$cpd_node" size 2>/dev/null || true)
        if [ -n "$cpd_hex" ]; then
            if cpd_bytes=$(cma_cells_to_bytes "$cpd_hex"); then
                cpd_size_kb=$((cpd_bytes / 1024))
                cpd_size="${cpd_bytes} bytes (${cpd_size_kb} kB)"
            else
                cpd_size="unparsable (0x$cpd_hex)"
            fi
        elif dt_node_has_property "$cpd_node" reg; then
            cpd_size="fixed region via reg (not parsed)"
        fi

        cpd_align="unspecified"
        cpd_hex=$(dt_property_hex "$cpd_node" alignment 2>/dev/null || true)
        if [ -n "$cpd_hex" ]; then
            if cpd_bytes=$(cma_cells_to_bytes "$cpd_hex"); then
                cpd_align="${cpd_bytes} bytes"
            else
                cpd_align="unparsable (0x$cpd_hex)"
            fi
        fi

        log_info "[CMA-DT] node=$cpd_name compatible='$cpd_compat' linux,cma-default=$cpd_default reusable=$cpd_reusable no-map=$cpd_nomap size=$cpd_size alignment=$cpd_align"

        if [ "$cpd_reusable" = yes ] && [ "$cpd_nomap" = no ]; then
            DT_CMA_POOLS=$((DT_CMA_POOLS + 1))
            if [ "$cpd_default" -eq 1 ]; then
                DT_CMA_DEFAULT=$((DT_CMA_DEFAULT + 1))
            fi
            if [ -n "$cpd_size_kb" ]; then
                DT_CMA_SUM_KB=$((DT_CMA_SUM_KB + cpd_size_kb))
            else
                DT_CMA_UNSIZED=$((DT_CMA_UNSIZED + 1))
            fi
        elif [ "$cpd_default" -eq 1 ]; then
            # The kernel rejects a default CMA node that is not reusable or
            # that is no-map, so the pool would never become a CMA area.
            DT_CMA_BAD=$((DT_CMA_BAD + 1))
            log_error "linux,cma-default node $cpd_name needs 'reusable' and must not be 'no-map'"
        fi
    done <"$cpd_list"
    return 0
}

# cma_debugfs_dir
# Resolve the CMA debugfs directory, mounting debugfs when this test runs as
# root and it is not mounted. Sets CMA_DEBUGFS_DIR and CMA_DEBUGFS_REASON.
# Returns 0 when the directory exists, 1 otherwise.
cma_debugfs_dir() {
    CMA_DEBUGFS_DIR=""
    CMA_DEBUGFS_REASON=""
    cdd_root=$(socinfra_debugfs_root || true)
    if [ -z "$cdd_root" ]; then
        if [ "$(id -u 2>/dev/null)" = "0" ]; then
            if mount -t debugfs debugfs "$CMA_DEBUGFS_MOUNT" 2>/dev/null; then
                CMA_DEBUGFS_MOUNTED=1
                cdd_root="$CMA_DEBUGFS_MOUNT"
                log_info "Mounted debugfs at $CMA_DEBUGFS_MOUNT for CMA statistics"
            else
                CMA_DEBUGFS_REASON="debugfs is not mounted and mounting it at $CMA_DEBUGFS_MOUNT failed, check that CONFIG_DEBUG_FS is enabled and that no security policy blocks the mount"
                return 1
            fi
        else
            CMA_DEBUGFS_REASON="debugfs is not mounted and this run is not root, rerun as root or mount it with: mount -t debugfs debugfs $CMA_DEBUGFS_MOUNT"
            return 1
        fi
    fi
    if [ ! -d "$cdd_root/cma" ]; then
        CMA_DEBUGFS_REASON="$cdd_root/cma is absent, the kernel does not expose CMA debugfs statistics (CONFIG_CMA_DEBUGFS is optional and often not set), no CMA area was registered, or debugfs access is restricted (lockdown)"
        return 1
    fi
    if [ ! -r "$cdd_root/cma" ] || [ ! -x "$cdd_root/cma" ]; then
        CMA_DEBUGFS_REASON="$cdd_root/cma is not readable by this user, rerun as root"
        return 1
    fi
    CMA_DEBUGFS_DIR="$cdd_root/cma"
    return 0
}

# cma_dump_areas <debugfs-cma-dir>
# Log count, used, maxchunk and any other readable per-area file, and check
# that the numbers are consistent. Sets CMA_AREAS, CMA_AREA_PAGES (sum of
# count) and CMA_AREA_BAD. alloc and free are write-only triggers that
# allocate or release CMA pages, and bitmap is bulk data, so none of them is
# read.
cma_dump_areas() {
    CMA_AREAS=0
    CMA_AREA_PAGES=0
    CMA_AREA_BAD=0
    for cda_area in "$1"/*; do
        [ -d "$cda_area" ] || continue
        CMA_AREAS=$((CMA_AREAS + 1))
        cda_name="${cda_area##*/}"
        cda_count=$(kernel_attribute_value "$cda_area/count" 2>/dev/null || true)
        cda_used=$(kernel_attribute_value "$cda_area/used" 2>/dev/null || true)
        cda_max=$(kernel_attribute_value "$cda_area/maxchunk" 2>/dev/null || true)
        log_info "[CMA-AREA] $cda_name count=${cda_count:-n/a} used=${cda_used:-n/a} maxchunk=${cda_max:-n/a} (pages)"

        cda_others=""
        for cda_file in "$cda_area"/*; do
            [ -f "$cda_file" ] || continue
            cda_base="${cda_file##*/}"
            case "$cda_base" in
                count|used|maxchunk|alloc|free|bitmap)
                    continue
                    ;;
            esac
            [ -r "$cda_file" ] || continue
            cda_value=$(kernel_attribute_value "$cda_file" 2>/dev/null || true)
            cda_others="$cda_others $cda_base=${cda_value:-n/a}"
        done
        if [ -n "$cda_others" ]; then
            log_info "[CMA-AREA] $cda_name other:$cda_others"
        fi
        if [ -e "$cda_area/bitmap" ]; then
            log_info "[CMA-AREA] $cda_name bitmap present (not dumped)"
        fi

        if ! is_unsigned_number "$cda_count" || [ "$cda_count" -eq 0 ]; then
            log_error "CMA area $cda_name has no valid page count: '${cda_count:-}'"
            CMA_AREA_BAD=$((CMA_AREA_BAD + 1))
            continue
        fi
        CMA_AREA_PAGES=$((CMA_AREA_PAGES + cda_count))
        if is_unsigned_number "$cda_used" && [ "$cda_used" -gt "$cda_count" ]; then
            log_error "CMA area $cda_name used ($cda_used) exceeds count ($cda_count)"
            CMA_AREA_BAD=$((CMA_AREA_BAD + 1))
        fi
        if is_unsigned_number "$cda_max" && [ "$cda_max" -gt "$cda_count" ]; then
            log_error "CMA area $cda_name maxchunk ($cda_max) exceeds count ($cda_count)"
            CMA_AREA_BAD=$((CMA_AREA_BAD + 1))
        fi
    done
}

# cma_active_check
# Allocate and release a small buffer from a CMA-backed dma-buf heap with the
# repository DMA-BUF runner, and observe CmaFree, cma_alloc_success and
# cma_alloc_fail around it. Non-destructive: the runner frees everything it
# allocates, and the allocation is CMA_ACTIVE_BYTES.
cma_active_check() {
    if [ "$CMA_ACTIVE_CHECK" = "0" ]; then
        test_result_record SKIP "Active CMA allocation check disabled by CMA_ACTIVE_CHECK=0"
        return 0
    fi
    if [ -z "$CMA_TOTAL_KB" ] || [ "$CMA_TOTAL_KB" -eq 0 ]; then
        test_result_record SKIP "Active CMA allocation check needs a non-zero CmaTotal"
        return 0
    fi

    cac_heap=""
    if [ -d /dev/dma_heap ]; then
        for cac_path in /dev/dma_heap/*; do
            [ -e "$cac_path" ] || continue
            case "${cac_path##*/}" in
                default_cma_region|reserved|linux,cma|default-pool)
                    cac_heap="$cac_path"
                    break
                    ;;
            esac
        done
    fi
    if [ -z "$cac_heap" ]; then
        test_result_record SKIP "Active CMA allocation check skipped, no CMA-backed dma-buf heap under /dev/dma_heap (needs CONFIG_DMABUF_HEAPS_CMA)"
        return 0
    fi
    if [ ! -c "$cac_heap" ] || [ ! -r "$cac_heap" ] || [ ! -w "$cac_heap" ]; then
        test_result_record SKIP "Active CMA allocation check skipped, $cac_heap is not a character device this user can open read/write (run as root)"
        return 0
    fi
    cac_python=$(dmabuf_heap_find_python || true)
    if [ -z "$cac_python" ]; then
        test_result_record SKIP "Active CMA allocation check skipped, no image-provided Python 3 for the DMA-BUF runner"
        return 0
    fi
    cac_runner="$TOOLS/dmabuf_heap_runner.py"
    if [ ! -r "$cac_runner" ]; then
        test_result_record SKIP "Active CMA allocation check skipped, $cac_runner is missing"
        return 0
    fi

    cac_free_before=$(cma_meminfo_kb CmaFree)
    cac_need_kb=$((CMA_ACTIVE_BYTES * 4 / 1024))
    if ! is_unsigned_number "$cac_free_before" || [ "$cac_free_before" -lt "$cac_need_kb" ]; then
        test_result_record SKIP "Active CMA allocation check skipped, CmaFree=${cac_free_before:-unknown} kB is below the ${cac_need_kb} kB headroom"
        return 0
    fi
    cac_succ_before=$(cma_vmstat cma_alloc_success)
    cac_fail_before=$(cma_vmstat cma_alloc_fail)

    cac_log="$OUT_DIR/cma_active_alloc.log"
    cac_report="$OUT_DIR/cma_active_alloc.tsv"
    log_info "[CMA-ACTIVE] heap=$cac_heap bytes=$CMA_ACTIVE_BYTES CmaFree_before=${cac_free_before} kB cma_alloc_success=${cac_succ_before:-n/a} cma_alloc_fail=${cac_fail_before:-n/a}"
    run_with_timeout_log "$CMA_ACTIVE_TIMEOUT" "$cac_log" \
        "$cac_python" "$cac_runner" \
            --heap "$cac_heap" \
            --size "$CMA_ACTIVE_BYTES" \
            --report "$cac_report"
    cac_rc=$?
    log_file_with_label "CMA-ACTIVE" "$cac_log" 20

    cac_status="missing"
    if [ -r "$cac_report" ]; then
        cac_status=$(awk -F '\t' '$1 == "status" { print $2; exit }' "$cac_report")
        [ -n "$cac_status" ] || cac_status="missing"
    fi

    cac_free_after=$(cma_meminfo_kb CmaFree)
    cac_succ_after=$(cma_vmstat cma_alloc_success)
    cac_fail_after=$(cma_vmstat cma_alloc_fail)
    log_info "[CMA-ACTIVE] CmaFree_after=${cac_free_after:-n/a} kB cma_alloc_success=${cac_succ_after:-n/a} cma_alloc_fail=${cac_fail_after:-n/a}"

    if [ "$cac_rc" -ne 0 ] || [ "$cac_status" != "PASS" ]; then
        test_result_record FAIL "Allocation from CMA heap $cac_heap failed, rc=$cac_rc report_status=$cac_status log=$cac_log"
        return 0
    fi
    test_result_record PASS "Allocated, mapped and released ${CMA_ACTIVE_BYTES} bytes from CMA heap $cac_heap"

    if is_unsigned_number "$cac_succ_before" && is_unsigned_number "$cac_succ_after"; then
        cac_delta=$((cac_succ_after - cac_succ_before))
        if [ "$cac_delta" -gt 0 ]; then
            test_result_record PASS "cma_alloc_success advanced by $cac_delta during the allocation"
        else
            log_warn "cma_alloc_success did not advance, the heap may not be backed by a CMA area or the counter is not collecting"
        fi
    fi
    if is_unsigned_number "$cac_fail_before" && is_unsigned_number "$cac_fail_after" &&
       [ "$cac_fail_after" -gt "$cac_fail_before" ]; then
        log_warn "cma_alloc_fail advanced by $((cac_fail_after - cac_fail_before)) during the allocation window, other CMA users may be active"
    fi
    if is_unsigned_number "$cac_free_after" &&
       [ $((cac_free_after + CMA_TOLERANCE_MIN_KB)) -lt "$cac_free_before" ]; then
        log_warn "CmaFree fell from $cac_free_before kB to $cac_free_after kB after the buffers were released, another CMA user may be active (informational)"
    fi
    return 0
}

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"

# Never install packages on the target; skip when a base utility is missing.
if ! CHECK_DEPS_RECOVER=0 CHECK_DEPS_NO_EXIT=1 check_dependencies grep awk sed cat tr od wc id; then
    test_result_finish "SKIP" "$TESTNAME SKIP: required base utilities are unavailable"
fi

case "$CMA_ACTIVE_CHECK" in
    auto|0)
        ;;
    *)
        test_result_finish "FAIL" "$TESTNAME FAIL: CMA_ACTIVE_CHECK must be auto or 0, got '$CMA_ACTIVE_CHECK'"
        ;;
esac

if ! mkdir -p "$OUT_DIR"; then
    test_result_finish "FAIL" "$TESTNAME FAIL: cannot create $OUT_DIR"
fi
# shellcheck disable=SC2034 # consumed by test_result_finalize
TEST_RESULT_CLEANUP=cma_cleanup

# ---------------------------------------------------------------------------
log_info "=== CMA kernel configuration ==="
CFG_SEL_MBYTES=""
CFG_SIZE_MBYTES=""
if [ -z "$(kernel_config_source 2>/dev/null)" ]; then
    test_result_record SKIP "Kernel configuration is unreadable (no /proc/config.gz or config file), configuration checks skipped"
else
    if check_kernel_config "CONFIG_CMA"; then
        test_result_record PASS "CONFIG_CMA is enabled"
    else
        test_result_record FAIL "CONFIG_CMA is not enabled, the kernel has no CMA support"
        test_result_finish
    fi
    if check_kernel_config "CONFIG_DMA_CMA"; then
        test_result_record PASS "CONFIG_DMA_CMA is enabled"
    else
        test_result_record FAIL "CONFIG_DMA_CMA is not enabled, the DMA API cannot allocate from CMA"
    fi
    for cfg in CONFIG_CMA_DEBUG CONFIG_CMA_SIZE_MBYTES CONFIG_CMA_SIZE_SEL_MBYTES CONFIG_CMA_AREAS CONFIG_DMABUF_HEAPS_CMA; do
        cfg_state=$(kernel_config_state "$cfg" 2>/dev/null || true)
        log_info "Optional $cfg=${cfg_state:-unset}"
        case "$cfg" in
            CONFIG_CMA_SIZE_MBYTES)
                CFG_SIZE_MBYTES="$cfg_state"
                ;;
            CONFIG_CMA_SIZE_SEL_MBYTES)
                CFG_SEL_MBYTES="$cfg_state"
                ;;
        esac
    done
fi

# ---------------------------------------------------------------------------
log_info "=== CMA memory statistics ==="
CMA_TOTAL_KB=$(cma_meminfo_kb CmaTotal)
CMA_FREE_KB=$(cma_meminfo_kb CmaFree)
if ! is_unsigned_number "$CMA_TOTAL_KB" || ! is_unsigned_number "$CMA_FREE_KB"; then
    test_result_record FAIL "CmaTotal/CmaFree are missing from /proc/meminfo, the kernel exposes no CMA accounting"
    CMA_TOTAL_KB=""
elif [ "$CMA_FREE_KB" -gt "$CMA_TOTAL_KB" ]; then
    test_result_record FAIL "CmaFree ($CMA_FREE_KB kB) exceeds CmaTotal ($CMA_TOTAL_KB kB)"
else
    log_info "CmaTotal=${CMA_TOTAL_KB} kB CmaFree=${CMA_FREE_KB} kB CmaUsed=$((CMA_TOTAL_KB - CMA_FREE_KB)) kB"
fi

# ---------------------------------------------------------------------------
log_info "=== CMA command line and device-tree configuration ==="
cma_parse_cmdline
if [ -n "$CMDLINE_CMA_RAW" ]; then
    log_info "Command line cma=$CMDLINE_CMA_RAW (parsed size: ${CMDLINE_CMA_KB:-unparsable} kB)"
    if [ -z "$CMDLINE_CMA_KB" ]; then
        test_result_record FAIL "Command line cma=$CMDLINE_CMA_RAW cannot be parsed as a size"
    fi
else
    log_info "No cma= override on the kernel command line"
fi

DT_ROOT=$(dt_runtime_root || true)
DT_CMA_POOLS=0
DT_CMA_SUM_KB=0
DT_CMA_BAD=0
if [ -z "$DT_ROOT" ]; then
    test_result_record SKIP "No device tree is exposed (neither /sys/firmware/devicetree/base nor /proc/device-tree), reserved-memory parsing skipped"
elif ! check_dt_nodes "$DT_ROOT/reserved-memory"; then
    test_result_record SKIP "No /reserved-memory node in the device tree (the check_dt_nodes message above is informational), CMA can only come from cma= or the kernel default size"
elif ! cma_parse_dt; then
    test_result_record SKIP "reserved-memory has no enabled child nodes, CMA can only come from cma= or the kernel default size"
else
    log_info "Device-tree CMA pools (reusable shared-dma-pool): $DT_CMA_POOLS, linux,cma-default: $DT_CMA_DEFAULT, known size sum: ${DT_CMA_SUM_KB} kB, pools without size: $DT_CMA_UNSIZED"
    if [ "$DT_CMA_BAD" -gt 0 ]; then
        test_result_record FAIL "$DT_CMA_BAD linux,cma-default node(s) are not reusable or are no-map, the kernel cannot use them as CMA"
    elif [ "$DT_CMA_POOLS" -gt 0 ]; then
        test_result_record PASS "Device tree describes $DT_CMA_POOLS CMA pool(s)"
    else
        log_info "Device tree has no reusable shared-dma-pool or linux,cma-default node"
    fi
fi

if [ -z "$CMDLINE_CMA_RAW" ] && [ "$DT_CMA_POOLS" -eq 0 ]; then
    log_warn "No cma= override and no DT-backed CMA pool, any CMA area comes from the kernel built-in default (CONFIG_CMA_SIZE_MBYTES=${CFG_SIZE_MBYTES:-unknown})"
fi

# Expected CmaTotal is a lower bound: other pools (per-NUMA, other DT pools)
# only add to it. Precedence mirrors the kernel: cma= beats the DT default
# size, which beats the built-in size.
EXPECTED_KB=""
EXPECTED_SRC=""
if [ -n "$CMDLINE_CMA_KB" ] && [ "$CMDLINE_CMA_KB" -gt 0 ]; then
    EXPECTED_KB="$CMDLINE_CMA_KB"
    EXPECTED_SRC="cma=$CMDLINE_CMA_RAW on the kernel command line"
elif [ -n "$CMDLINE_CMA_KB" ] && [ "$CMDLINE_CMA_KB" -eq 0 ]; then
    log_info "cma=0 disables the default CMA area, no size expectation"
elif [ "$DT_CMA_SUM_KB" -gt 0 ]; then
    EXPECTED_KB="$DT_CMA_SUM_KB"
    EXPECTED_SRC="device-tree CMA pool sizes"
elif [ "$CFG_SEL_MBYTES" = "y" ] && is_unsigned_number "$CFG_SIZE_MBYTES" && [ "$CFG_SIZE_MBYTES" -gt 0 ]; then
    EXPECTED_KB=$((CFG_SIZE_MBYTES * 1024))
    EXPECTED_SRC="CONFIG_CMA_SIZE_MBYTES=$CFG_SIZE_MBYTES"
fi

if [ -n "$CMA_TOTAL_KB" ]; then
    if [ "$CMA_TOTAL_KB" -eq 0 ] && [ "$CMDLINE_CMA_KB" = "0" ]; then
        test_result_record SKIP "CmaTotal is 0 because cma=0 disables the default CMA area"
    elif [ "$CMA_TOTAL_KB" -eq 0 ]; then
        test_result_record FAIL "CmaTotal is 0, no CMA area was reserved (check the cma= option, reserved-memory pools and the CMA reservation messages in the kernel log)"
    elif [ -n "$EXPECTED_KB" ]; then
        TOL_KB=$(cma_tolerance_kb "$EXPECTED_KB")
        log_info "Expected CmaTotal >= ${EXPECTED_KB} kB from $EXPECTED_SRC, tolerance ${TOL_KB} kB"
        if [ $((CMA_TOTAL_KB + TOL_KB)) -ge "$EXPECTED_KB" ]; then
            test_result_record PASS "CmaTotal ${CMA_TOTAL_KB} kB satisfies $EXPECTED_SRC (${EXPECTED_KB} kB)"
            if [ "$CMA_TOTAL_KB" -gt $((EXPECTED_KB + TOL_KB)) ]; then
                log_info "CmaTotal exceeds the expectation by more than the tolerance, additional CMA areas (other DT pools or per-NUMA CMA) are present"
            fi
        else
            test_result_record FAIL "CmaTotal ${CMA_TOTAL_KB} kB is below $EXPECTED_SRC (${EXPECTED_KB} kB) by more than ${TOL_KB} kB, the reservation was reduced or failed"
        fi
    else
        test_result_record PASS "CmaTotal is ${CMA_TOTAL_KB} kB (no configured size to compare against)"
    fi
fi

# ---------------------------------------------------------------------------
log_info "=== CMA kernel log ==="
scan_dmesg_errors "$OUT_DIR/kernel" "$CMA_DMESG_MODULES"
cma_dmesg_rc=$?
if [ "${DMESG_ACCESS_STATUS:-unavailable}" != "available" ]; then
    test_result_record SKIP "Kernel log is unavailable (status=${DMESG_ACCESS_STATUS:-unknown} rc=${DMESG_ACCESS_RC:-unknown}), CMA reservation and error checks skipped, see $OUT_DIR/kernel/dmesg_access.log"
else
    CMA_INIT_LOG="$OUT_DIR/cma_init_messages.log"
    CMA_FAIL_LOG="$OUT_DIR/cma_alloc_failures.log"
    grep -iE "$CMA_INIT_PATTERN" "$DMESG_SNAPSHOT" >"$CMA_INIT_LOG" 2>/dev/null
    grep -iE "$CMA_ALLOC_FAIL_PATTERN" "$DMESG_SNAPSHOT" >"$CMA_FAIL_LOG" 2>/dev/null

    if [ -s "$CMA_INIT_LOG" ]; then
        log_file_with_label "CMA-INIT" "$CMA_INIT_LOG" 5
        test_result_record PASS "CMA reservation messages found in the kernel log"
    elif [ -n "$CMA_TOTAL_KB" ] && [ "$CMA_TOTAL_KB" -gt 0 ]; then
        test_result_record SKIP "No CMA reservation message in the kernel log (the ring buffer may have wrapped), CmaTotal=${CMA_TOTAL_KB} kB shows the reservation happened"
    else
        test_result_record FAIL "No CMA reservation message in the kernel log and CmaTotal shows no CMA area"
    fi

    if [ "$cma_dmesg_rc" -eq 0 ] || [ -s "$CMA_FAIL_LOG" ]; then
        log_file_with_label "CMA-ERRORS" "$CMA_FAIL_LOG" 10
        test_result_record FAIL "CMA errors or allocation failures in the kernel log, see $DMESG_ERRORS and $CMA_FAIL_LOG"
    else
        test_result_record PASS "No CMA errors or allocation failures in the kernel log"
    fi
fi

# ---------------------------------------------------------------------------
log_info "=== CMA debugfs areas ==="
if cma_debugfs_dir; then
    cma_dump_areas "$CMA_DEBUGFS_DIR"
    if [ "$CMA_AREAS" -eq 0 ]; then
        test_result_record FAIL "$CMA_DEBUGFS_DIR lists no CMA area"
    elif [ "$CMA_AREA_BAD" -gt 0 ]; then
        test_result_record FAIL "$CMA_AREA_BAD inconsistent CMA area statistic(s) in $CMA_DEBUGFS_DIR"
    else
        test_result_record PASS "$CMA_AREAS CMA area(s) with consistent count/used/maxchunk in $CMA_DEBUGFS_DIR"
    fi
    cma_page_size=$(getconf PAGESIZE 2>/dev/null || true)
    if [ "$CMA_AREAS" -gt 0 ] && is_unsigned_number "$cma_page_size" && [ -n "$CMA_TOTAL_KB" ]; then
        cma_area_kb=$((CMA_AREA_PAGES * cma_page_size / 1024))
        if [ "$cma_area_kb" -ne "$CMA_TOTAL_KB" ]; then
            log_warn "Sum of debugfs area counts (${cma_area_kb} kB) differs from CmaTotal (${CMA_TOTAL_KB} kB)"
        fi
    fi
else
    log_warn "CMA debugfs is unavailable: $CMA_DEBUGFS_REASON"
    test_result_record SKIP "Per-area CMA statistics skipped, $CMA_DEBUGFS_REASON"
fi

# ---------------------------------------------------------------------------
log_info "=== CMA counters in /proc/vmstat ==="
VM_SUCCESS=$(cma_vmstat cma_alloc_success)
VM_FAIL=$(cma_vmstat cma_alloc_fail)
VM_OTHER="$OUT_DIR/vmstat_cma.log"
grep -E '^(nr_free_cma|cma_)' /proc/vmstat >"$VM_OTHER" 2>/dev/null
log_file_with_label "CMA-VMSTAT" "$VM_OTHER"
if is_unsigned_number "$VM_SUCCESS" && is_unsigned_number "$VM_FAIL"; then
    log_info "cma_alloc_success=$VM_SUCCESS cma_alloc_fail=$VM_FAIL"
    if [ "$VM_FAIL" -gt 0 ]; then
        log_warn "cma_alloc_fail is $VM_FAIL since boot, a failed CMA allocation was counted (informational, early boot retries can count)"
    fi
    test_result_record PASS "cma_alloc_success=$VM_SUCCESS cma_alloc_fail=$VM_FAIL reported by /proc/vmstat"
else
    test_result_record SKIP "cma_alloc_success/cma_alloc_fail are not in /proc/vmstat (kernel without CMA event counters)"
fi

# ---------------------------------------------------------------------------
log_info "=== Active CMA allocation ==="
cma_active_check

test_result_finish
