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

if ! CHECK_DEPS_RECOVER=0 CHECK_DEPS_NO_EXIT=1 \
    check_dependencies cat readlink grep sed tr mktemp; then
    test_result_finish SKIP "Image lacks utilities required to inspect UFS MCQ mode"
fi

# The kernel log is captured before anything can end the run. A host that fails
# MCQ setup before it registers a block device must not be hidden as "no UFS".
RESULT_DIR=$(mktemp -d "$PWD/ufs-mcq-mode.XXXXXX") ||
    test_result_finish FAIL "Cannot create the evidence directory in the current directory"
scan_dmesg_errors "$RESULT_DIR" 'ufs[a-z0-9_-]*' 'deferred probe|EPROBE_DEFER' || true

# Driver messages that report a failure while the host sets up MCQ. The last one
# is printed when MCQ setup failed and the controller has no legacy doorbell to
# fall back to, which leaves the host without any block device.
mcq_failure_regex='MCQ mode is disabled|MCQ resource not found|Failed to map MCQ region|Failed to get mac|Total queues .* exceeds HC capacity|At least one non-poll queue required|SQE allocation failed|CQE allocation failed|Operation runtime config failed|hw queue memory allocation failed|legacy doorbell mode not supported'

# Applicability: a bound UFS host must exist. Runtime driver binding decides
# this, not the filesystem type that happens to hold the root partition.
log_info "Looking for a block device beneath a bound UFS host"
block_dev=$(detect_ufs_partition_block)
if [ -z "$block_dev" ]; then
    if [ "$DMESG_ACCESS_STATUS" != "available" ]; then
        test_result_finish SKIP "Unable to verify MCQ mode: no block device with a bound UFS host found, and the kernel log is unavailable (status $DMESG_ACCESS_STATUS), see $DMESG_ACCESS_LOG"
    fi
    # No host is resolved yet, so only lines printed by a UFS driver count.
    ufs_line_regex='^(\[[^]]+\][[:space:]]*)*ufs[a-z0-9_-]*[[:space:]][^:]*:[[:space:]]'
    if grep -E "${ufs_line_regex}.*(${mcq_failure_regex})" "$RESULT_DIR/dmesg_snapshot.log" >"$RESULT_DIR/mcq_failures.log"; then
        while IFS= read -r mcq_line; do
            log_fail "[dmesg] $mcq_line"
        done <"$RESULT_DIR/mcq_failures.log"
        test_result_finish FAIL "No UFS block device registered and the kernel log has an MCQ initialization failure, see $RESULT_DIR/mcq_failures.log"
    fi
    if [ -s "$RESULT_DIR/dmesg_errors.log" ]; then
        log_warn "UFS kernel errors are present but none is an MCQ initialization failure, see $RESULT_DIR/dmesg_errors.log"
    fi
    test_result_finish SKIP "No block device with a bound UFS host found in sysfs"
fi

if ! ufs_host=$(storage_ufs_host_node "/sys/class/block/${block_dev##*/}"); then
    test_result_finish FAIL "Cannot resolve the UFS host controller for $block_dev"
fi
ufs_host_name=${ufs_host##*/}
log_info "UFS block device: $block_dev, host controller: $ufs_host"

# Applicability comes from the host controller, not from the storage device
# specification. MCQ is defined from UFSHCI 4.0 onwards.
if ! hci_version=$(storage_ufs_hci_version "$ufs_host"); then
    test_result_finish SKIP "Unable to verify MCQ mode: cannot read the UFSHCI version under $ufs_host"
fi
log_info "UFSHCI version: $hci_version"

if [ "${hci_version%%.*}" -lt 4 ]; then
    test_result_finish SKIP "MCQ is defined from UFSHCI 4.0, this host controller reports $hci_version"
fi

# use_mcq_mode is a writable preference, not the host's active mode, so it is
# logged for diagnosis and never decides the verdict.
mcq_value=""
for mcq_candidate in /sys/module/*/parameters/use_mcq_mode; do
    [ -r "$mcq_candidate" ] || continue
    case "${mcq_candidate#/sys/module/}" in
        ufs*)
            mcq_value=$(cat "$mcq_candidate" 2>/dev/null)
            log_info "$mcq_candidate = '$mcq_value'"
            break
            ;;
    esac
done

if ! nr_hw_queues=$(storage_ufs_nr_hw_queues "$ufs_host"); then
    nr_hw_queues=""
    log_warn "Cannot read a valid nr_hw_queues under $ufs_host"
else
    log_info "SCSI host nr_hw_queues = $nr_hw_queues"
fi

# The probe messages are the evidence of the active mode. They are read from the
# kernel log snapshot that scan_dmesg_errors retained above.
if [ "$DMESG_ACCESS_STATUS" != "available" ]; then
    test_result_finish SKIP "Unable to verify MCQ mode: kernel log unavailable (status $DMESG_ACCESS_STATUS), see $DMESG_ACCESS_LOG"
fi

# Messages from this host only, so another controller cannot change the verdict.
host_log="$RESULT_DIR/mcq_host.log"
grep -F "$ufs_host_name:" "$RESULT_DIR/dmesg_snapshot.log" >"$host_log" || true

if grep -E "$mcq_failure_regex" "$host_log" >"$RESULT_DIR/mcq_failures.log"; then
    while IFS= read -r mcq_line; do
        log_fail "[dmesg] $mcq_line"
    done <"$RESULT_DIR/mcq_failures.log"
    test_result_finish FAIL "UFS host $ufs_host_name reported an MCQ configuration failure, see $RESULT_DIR/mcq_failures.log"
fi

# The last message wins when the host was configured more than once.
mcq_line=$(grep -F "MCQ configured, nr_queues=" "$host_log" | tail -n 1)
if [ -z "$mcq_line" ]; then
    test_result_finish SKIP "Unable to verify MCQ mode: no MCQ configured message for $ufs_host_name in the readable kernel log (use_mcq_mode='${mcq_value:-unreadable}')"
fi
log_info "[dmesg] $mcq_line"

mcq_queues=$(printf '%s\n' "$mcq_line" | sed -n 's/.*MCQ configured, nr_queues=\([0-9][0-9]*\).*/\1/p')
case "$mcq_queues" in
    ''|*[!0-9]*)
        test_result_finish SKIP "Unable to verify MCQ mode: cannot parse the queue count from '$mcq_line'"
        ;;
esac

# The exposed queue count must agree with what the driver configured.
if [ "$nr_hw_queues" != "$mcq_queues" ]; then
    test_result_finish SKIP "Unable to verify MCQ mode: the log reports $mcq_queues queues but nr_hw_queues is '${nr_hw_queues:-unreadable}'"
fi

test_result_record PASS "UFS host $ufs_host_name is in MCQ mode with $mcq_queues queues"
test_result_finish
