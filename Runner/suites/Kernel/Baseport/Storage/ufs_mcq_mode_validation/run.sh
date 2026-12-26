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
    exit 1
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

TESTNAME="ufs_mcq_mode_validation"
RES_FILE="./$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

if ! CHECK_DEPS_RECOVER=0 CHECK_DEPS_NO_EXIT=1 check_dependencies cat readlink; then
    test_result_finish SKIP "Image lacks utilities required to inspect UFS MCQ mode"
fi

# Applicability: a bound UFS host must exist. Runtime driver binding decides
# this, not the filesystem type that happens to hold the root partition.
log_info "Looking for a block device beneath a bound UFS host"
block_dev=$(detect_ufs_partition_block)
if [ -z "$block_dev" ]; then
    test_result_finish SKIP "No block device with a bound UFS host found in sysfs"
fi

if ! ufs_host=$(storage_ufs_host_node "/sys/class/block/${block_dev##*/}"); then
    test_result_finish FAIL "Cannot resolve the UFS host controller for $block_dev"
fi
log_info "UFS block device: $block_dev, host controller: $ufs_host"

# Multi-Circular Queue is defined from UFS 4.0 onwards.
if ! ufs_spec=$(storage_ufs_spec_version "$ufs_host"); then
    test_result_finish FAIL "Cannot read a valid UFS specification_version under $ufs_host"
fi
log_info "UFS specification version: $ufs_spec"

ufs_spec_major=${ufs_spec%%.*}
if [ "$ufs_spec_major" -lt 4 ]; then
    test_result_finish SKIP "UFS MCQ requires UFS 4.0 or later, device reports $ufs_spec"
fi

# use_mcq_mode is only a writable preference, so it is logged for diagnosis
for mcq_candidate in /sys/module/*/parameters/use_mcq_mode; do
    [ -r "$mcq_candidate" ] || continue
    case "${mcq_candidate#/sys/module/}" in
        ufs*)
            log_info "$mcq_candidate = '$(cat "$mcq_candidate" 2>/dev/null)'"
            break
            ;;
    esac
done

# The host's active mode is visible in the SCSI host: legacy single-doorbell
# mode exposes one hardware queue, MCQ exposes one per configured queue.
if ! nr_hw_queues=$(storage_ufs_nr_hw_queues "$ufs_host"); then
    test_result_finish FAIL "Cannot read a valid nr_hw_queues under $ufs_host"
fi
log_info "SCSI host nr_hw_queues = $nr_hw_queues"

if [ "$nr_hw_queues" -gt 1 ]; then
    test_result_record PASS "UFS host is using MCQ ($nr_hw_queues hardware queues)"
else
    test_result_record FAIL "UFS host is in legacy single-queue mode (nr_hw_queues=$nr_hw_queues)"
fi

test_result_finish
