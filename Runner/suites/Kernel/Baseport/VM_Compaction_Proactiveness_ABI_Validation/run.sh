#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Exercise the vm.compaction_proactiveness sysctl ABI: boundary writes 0 and
# 100 are accepted and read back, out-of-range or non-numeric writes are
# rejected and leave the value unchanged. The original value is restored.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1090,SC1091
. "$TOOLS/lib_vm_compaction.sh"

TESTNAME="VM_Compaction_Proactiveness_ABI_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

ORIG=""

usage() {
    cat <<USAGE
Usage: $0 [--help]

Writes 0, 20, 100 (accepted) and 101, -1, abc (rejected) to
compaction_proactiveness and restores the original value.
USAGE
}

restore_value() {
    if [ -n "$ORIG" ]; then
        if vmc_write_value "$ORIG"; then
            log_info "Restored compaction_proactiveness to $ORIG"
        else
            log_warn "Could not restore compaction_proactiveness to $ORIG"
        fi
        ORIG=""
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=restore_value
trap restore_value 0
trap 'test_result_finish FAIL "Compaction proactiveness ABI validation interrupted"' HUP INT TERM

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        *) test_result_finish FAIL "Unsupported option: $1, see --help" ;;
    esac
done

vmc_common_checks
case $? in
    0) ;;
    2) test_result_finish SKIP "$VMC_REASON" ;;
    *) test_result_finish FAIL "$VMC_REASON" ;;
esac
if [ ! -w "$VMC_SYSCTL_DIR/compaction_proactiveness" ]; then
    test_result_finish SKIP "$VMC_SYSCTL_DIR/compaction_proactiveness is not writable by uid $(id -u 2>/dev/null), run as root"
fi

ORIG=$(vmc_read_value)
log_info "Original value $ORIG"

for v in 0 20 100; do
    if vmc_write_value "$v"; then rc=0; else rc=$?; fi
    back=$(vmc_read_value)
    if [ "$rc" -eq 0 ] && [ "$back" = "$v" ]; then
        test_result_record PASS "write $v accepted, readback $back"
    else
        test_result_record FAIL "write $v rc=$rc readback '$back', expected accepted and $v (range 0..100)"
    fi
done

vmc_write_value 20 || true
for v in 101 -1 abc 1000; do
    if vmc_write_value "$v"; then rc=0; else rc=$?; fi
    back=$(vmc_read_value)
    if [ "$rc" -ne 0 ] && [ "$back" = "20" ]; then
        test_result_record PASS "write '$v' rejected (rc=$rc), value stays $back"
    else
        test_result_record FAIL "write '$v' rc=$rc readback '$back', expected rejection (EINVAL) with value unchanged at 20"
    fi
done

test_result_finish
