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

# Without init_env no shared helper exists, so write the verdict by hand and
# still exit zero, the LAVA publisher reads the result file.
if [ -z "$INIT_ENV" ]; then
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    echo "DMABUF_Validation FAIL" >"$SCRIPT_DIR/DMABUF_Validation.res"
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

TESTNAME="DMABUF_Validation"
RES_FILE="./$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# Kernel configuration split, mirrors the DMABUF_Heap_Kselftest suite.
MANDATORY_CONFIGS="CONFIG_DMA_SHARED_BUFFER CONFIG_DMABUF_HEAPS CONFIG_DMABUF_HEAPS_SYSTEM"
OPTIONAL_CONFIGS="CONFIG_DMA_HEAP CONFIG_DMA_CMA CONFIG_DRM_VGEM CONFIG_TEE_DMABUF_HEAPS CONFIG_HAS_DMA"

HEAP_DIR="/dev/dma_heap"
DEBUGFS_DIR="/sys/kernel/debug"
BUFINFO="$DEBUGFS_DIR/dma_buf/bufinfo"
DEBUGFS_MOUNTED_BY_TEST=0

# dmabuf_cleanup
# Unmount debugfs only when this test mounted it.
dmabuf_cleanup() {
    if [ "$DEBUGFS_MOUNTED_BY_TEST" -eq 1 ]; then
        DEBUGFS_MOUNTED_BY_TEST=0
        umount "$DEBUGFS_DIR" >/dev/null 2>&1 || {
            log_warn "Could not unmount debugfs from $DEBUGFS_DIR"
            return 0
        }
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=dmabuf_cleanup

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"

# Never install packages on the target. Every tool used below is listed here.
if ! CHECK_DEPS_RECOVER=0 CHECK_DEPS_NO_EXIT=1 check_dependencies grep awk basename; then
    test_result_finish "SKIP" "$TESTNAME SKIP: required base utilities are unavailable"
fi

# ---------- Kernel configuration ----------
log_info "=== Kernel configuration ==="
if [ -z "$(kernel_config_source 2>/dev/null)" ]; then
    log_warn "No readable kernel configuration found, config checks are informational only"
    log_warn "Enable CONFIG_IKCONFIG and CONFIG_IKCONFIG_PROC to expose /proc/config.gz"
else
    for cfg in $MANDATORY_CONFIGS; do
        if kernel_config_is_enabled "$cfg"; then
            test_result_record PASS "Mandatory kernel config $cfg is enabled"
        else
            test_result_record FAIL "Mandatory kernel config $cfg is missing or not enabled"
        fi
    done

    # Optional symbols differ between kernel trees. They are reported as
    # warnings and never change the verdict.
    log_info "Checking optional DMA-BUF configurations (warning only)"
    for cfg in $OPTIONAL_CONFIGS; do
        if kernel_config_is_enabled "$cfg"; then
            log_info "Optional kernel config $cfg is enabled"
        else
            log_warn "Optional kernel config $cfg is missing or not enabled"
        fi
    done
    log_info "Optional DMA-BUF config check completed"
fi

# ---------- Device tree (informational) ----------
# Generic DMA controller nodes do not prove DMA-BUF heap support, so nothing
# here affects the verdict. Only enabled reserved-memory regions are listed.
log_info "=== Device tree reserved-memory regions (informational) ==="
if dt_root=$(dt_runtime_root); then
    dt_listed=0
    dt_nodes=$(dt_list_enabled_reserved_memory_nodes "$dt_root" 2>/dev/null || true)
    for node in $dt_nodes; do
        dt_compat=$(dt_property_text "$node" compatible 2>/dev/null || true)
        log_info "  reserved-memory region: $(basename "$node") compatible='${dt_compat}'"
        dt_listed=$((dt_listed + 1))
    done
    if [ "$dt_listed" -eq 0 ]; then
        log_info "No enabled reserved-memory regions found in the device tree"
    fi
else
    log_info "No runtime device tree found"
fi

# ---------- DMA heap devices (functional requirement) ----------
log_info "=== DMA heap devices ==="
heap_count=0
if [ -d "$HEAP_DIR" ]; then
    for heap in "$HEAP_DIR"/*; do
        if [ -c "$heap" ]; then
            log_info "  Available heap: $(basename "$heap")"
            heap_count=$((heap_count + 1))
        fi
    done
fi

if [ "$heap_count" -gt 0 ]; then
    test_result_record PASS "Found $heap_count DMA heap device(s) under $HEAP_DIR"
else
    test_result_record FAIL "No DMA heap character devices found under $HEAP_DIR"
fi

# ---------- DMA-BUF buffer information (optional) ----------
# bufinfo lives in debugfs. Mount it best-effort, and log clearly that this
# section is conditional on debugfs being available.
log_info "=== DMA-BUF buffer information (optional, requires debugfs) ==="
if ! grep -q " $DEBUGFS_DIR debugfs " /proc/mounts 2>/dev/null; then
    if mount -t debugfs debugfs "$DEBUGFS_DIR" >/dev/null 2>&1; then
        DEBUGFS_MOUNTED_BY_TEST=1
        log_info "Mounted debugfs at $DEBUGFS_DIR for this run"
    else
        log_info "Could not mount debugfs at $DEBUGFS_DIR (not root or CONFIG_DEBUG_FS off)"
    fi
fi

if [ -r "$BUFINFO" ]; then
    total_bufs=$(grep -c "^Dma-buf" "$BUFINFO" 2>/dev/null)
    total_bufs=${total_bufs:-0}
    log_info "  Total DMA-BUF buffers: $total_bufs"
    total_size=$(awk '/size:/ { sum += $2 } END { print sum + 0 }' "$BUFINFO" 2>/dev/null)
    total_size=${total_size:-0}
    log_info "  Total DMA-BUF memory: $((total_size / 1024 / 1024)) MB"
else
    log_warn "$BUFINFO is not available, buffer statistics were skipped (debugfs-conditional)"
fi

log_info "For functional heap coverage run the DMABUF_Heap_Kselftest suite"
test_result_finish
