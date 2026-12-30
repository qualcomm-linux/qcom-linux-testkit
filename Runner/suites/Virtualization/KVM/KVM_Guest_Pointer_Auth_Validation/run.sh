#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Pointer authentication inside KVM guests (idregs-arm64 pac). A minimal
# guest runs at EL1 with the MMU off, programs its own keys, signs a pointer
# with APIA, APIB, APDA and APDB, authenticates it back and with a wrong
# modifier, and runs PACGA, reporting through MMIO stores.
# A vCPU created with KVM_ARM_VCPU_PTRAUTH_ADDRESS and _GENERIC must sign,
# authenticate back, not authenticate the wrong modifier (or take an FPAC
# fault), and give a nonzero PACGA. A vCPU without them must take UNDEFs and
# sign nothing: KVM keeps the keys and PAC instructions from that guest.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_cpu_idregs.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kvm.sh"

TESTNAME="KVM_Guest_Pointer_Auth_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

BINARY=""
BINARY_DIR=""
TIMEOUT=120

usage() {
    cat <<USAGE
Usage: $0 [options]

  --binary PATH      idregs-arm64 to use (default: the installed one, then --binary-dir)
  --binary-dir DIR   Directory holding a staged idregs-arm64, used when none is installed
  --timeout S        Limit for each idregs-arm64 run (default $TIMEOUT)
USAGE
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --binary|--binary-dir|--timeout)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --binary) BINARY=$2 ;;
                    --binary-dir) BINARY_DIR=$2 ;;
                    --timeout) TIMEOUT=$2 ;;
                esac
                shift 2
                ;;
            --help|-h)
                usage
                exit 0
                ;;
            *)
                test_result_finish FAIL "Unsupported option: $1, see --help"
                ;;
        esac
    done
}

parse_args "$@"
case "$TIMEOUT" in
    ''|*[!0-9]*|0) test_result_finish FAIL "--timeout must be a positive number of seconds, got '$TIMEOUT'" ;;
esac
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed head tr cat uname; then
    test_result_finish SKIP "Image-provided utilities for KVM pointer authentication validation are unavailable (awk grep sed head tr cat uname)"
fi
[ "$(uname -m)" = aarch64 ] ||
    test_result_finish SKIP "Pointer authentication is an arm64 feature, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Kernel: $(uname -r)"
ensure_reasonable_clock || log_warn "System clock is still before 2020, log timestamps are not wall-clock time"
wait_for_time_sync || log_info "System clock is not synchronized, log timestamps may step later"
kvm_status=0
kvm_check_host_ready "$OUT_DIR" || kvm_status=$?
case "$kvm_status" in
    0) ;;
    1) test_result_finish FAIL "$KVM_HOST_REASON" ;;
    *) test_result_finish SKIP "$KVM_HOST_REASON" ;;
esac
tool_status=0
cpu_idregs_select_tool "$BINARY" "$BINARY_DIR" || tool_status=$?
case "$tool_status" in
    0) ;;
    1) test_result_finish SKIP "$CPU_IDREGS_REASON" ;;
    *) test_result_finish FAIL "$CPU_IDREGS_REASON" ;;
esac

# shellcheck disable=SC2034 # Shared finish invokes the owned-child cleanup.
TEST_RESULT_CLEANUP=bounded_timeout_cancel
REGS="$OUT_DIR/idregs-el0.txt"
run_status=0
cpu_idregs_run "$CPU_IDREGS_TOOL" el0 "$REGS" "$TIMEOUT" || run_status=$?
if [ "$run_status" -ne 0 ]; then
    log_file_with_label idregs "$REGS"
    test_result_finish FAIL "idregs-arm64 el0 failed (status $run_status, 124 is a timeout, 3 an unknown output format)"
fi
FEATS="$OUT_DIR/features.txt"
cpu_idregs_decode "$REGS" "$FEATS"
pauth=$(cpu_idregs_feature_state "$FEATS" FEAT_PAuth)
generic=$(cpu_idregs_feature_state "$FEATS" FEAT_PAuth_Generic)
pairs=$(cpu_idregs_ptrauth_pairs "$REGS")
log_info "Host EL0 ID view: FEAT_PAuth $pauth, FEAT_PAuth_Generic $generic, algorithm fields $pairs"
# kvm_has_full_ptr_auth (arch/arm64/kvm/arm.c): exactly one address algorithm
# and the generic authentication of that same algorithm.
full_pair=no
case " $pairs " in
    *" apa=1 gpa=1 api=0 gpi=0 apa3=0 gpa3=0 "* | \
    *" apa=0 gpa=0 api=1 gpi=1 apa3=0 gpa3=0 "* | \
    *" apa=0 gpa=0 api=0 gpi=0 apa3=1 gpa3=1 "*) full_pair=yes ;;
esac

PAC="$OUT_DIR/pac.txt"
run_status=0
cpu_idregs_run "$CPU_IDREGS_TOOL" pac "$PAC" "$TIMEOUT" || run_status=$?
grep '^pac kvm' "$PAC" >"$OUT_DIR/pac-kvm.txt"
log_file_with_label idregs "$OUT_DIR/pac-kvm.txt"
if [ "$run_status" -ne 0 ]; then
    log_file_with_label idregs "$PAC"
    test_result_finish FAIL "idregs-arm64 pac failed (status $run_status, 124 is a timeout, 3 an unknown output format)"
fi
if grep -q '^pac kvm unavailable' "$PAC"; then
    test_result_finish FAIL "/dev/kvm is usable but idregs-arm64 could not open it: $(grep '^pac kvm unavailable' "$PAC")"
fi
cap_addr=$(awk '$1 == "pac" && $2 == "kvm-cap" { print $4 }' "$PAC")
cap_gen=$(awk '$1 == "pac" && $2 == "kvm-cap" { print $6 }' "$PAC")
log_info "KVM_CAP_ARM_PTRAUTH_ADDRESS=${cap_addr:-none} KVM_CAP_ARM_PTRAUTH_GENERIC=${cap_gen:-none}"

# Without the ptrauth vCPU features the guest must not get pointer
# authentication, on any host.
problems=$(cpu_idregs_pac_guest_problems "$PAC" noptrauth | tr '\n' ';')
if [ -n "$problems" ]; then
    test_result_record FAIL "A vCPU without the ptrauth features was not kept from pointer authentication: $problems"
else
    test_result_record PASS "A vCPU without the ptrauth features takes UNDEF for the key and PAC instructions and signs nothing"
fi

if [ "${cap_addr:-0}" -gt 0 ] 2>/dev/null && [ "${cap_gen:-0}" -gt 0 ] 2>/dev/null; then
    problems=$(cpu_idregs_pac_guest_problems "$PAC" ptrauth | tr '\n' ';')
    if [ -n "$problems" ]; then
        test_result_record FAIL "A vCPU with the ptrauth features does not authenticate with its own keys: $problems"
    else
        test_result_record PASS "A vCPU with the ptrauth features programs its own keys, signs and authenticates with APIA, APIB, APDA, APDB and APGA, and rejects a wrong modifier"
    fi
elif [ "$pauth" = present ] && [ "$generic" = present ] && [ "$full_pair" = yes ]; then
    test_result_record FAIL "The host has address and generic authentication of one algorithm ($pairs) but KVM does not offer ptrauth to guests (KVM_CAP_ARM_PTRAUTH_ADDRESS=${cap_addr:-none} GENERIC=${cap_gen:-none})"
else
    log_info "KVM offers no ptrauth vCPU by design (FEAT_PAuth $pauth, FEAT_PAuth_Generic $generic, pairs $pairs: KVM needs exactly one address algorithm with the generic authentication of the same algorithm), only the vCPU without ptrauth is checked"
fi
test_result_finish
