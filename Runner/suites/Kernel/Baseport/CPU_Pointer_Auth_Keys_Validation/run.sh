#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Use pointer authentication from user space with all five keys, not only
# read it from the ID registers (idregs-arm64 pac). With FEAT_PAuth in the
# EL0 ID view, on every online CPU: APIA, APIB, APDA and APDB sign a pointer
# and authenticate it back, APGA gives a nonzero PACGA, an authentication
# with a wrong modifier faults (SIGILL with FEAT_FPAC, SIGSEGV on the
# poisoned pointer without), and every CPU gives the same PACs. Then
# PR_PAC_RESET_KEYS must change every key, which needs EL1 key register
# writes that EL3 does not trap, and the paca and pacg hwcaps must be set.
# Without FEAT_PAuth no hwcap may be set and no CPU may sign.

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

TESTNAME="CPU_Pointer_Auth_Keys_Validation"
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
    test_result_finish SKIP "Image-provided utilities for pointer authentication validation are unavailable (awk grep sed head tr cat uname)"
fi
[ "$(uname -m)" = aarch64 ] ||
    test_result_finish SKIP "Pointer authentication is an arm64 feature, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Kernel: $(uname -r)"
ensure_reasonable_clock || log_warn "System clock is still before 2020, log timestamps are not wall-clock time"
wait_for_time_sync || log_info "System clock is not synchronized, log timestamps may step later"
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
grep -E ' FEAT_(PAuth|PAuth_Generic|EPAC|PAuth2|FPAC|FPACCOMBINE|PACQARMA5|PACQARMA3|PACIMP) ' "$FEATS" >"$OUT_DIR/pauth-features.txt"
log_file_with_label feature "$OUT_DIR/pauth-features.txt"
pauth=$(cpu_idregs_feature_state "$FEATS" FEAT_PAuth)
generic=$(cpu_idregs_feature_state "$FEATS" FEAT_PAuth_Generic)
log_info "EL0 ID view: FEAT_PAuth $pauth, FEAT_PAuth_Generic $generic"
log_info "hwcaps: $(cpu_cpuinfo_hwcaps | head -n 1)"

PAC="$OUT_DIR/pac.txt"
run_status=0
cpu_idregs_run "$CPU_IDREGS_TOOL" pac "$PAC" "$TIMEOUT" || run_status=$?
log_file_with_label idregs "$PAC"
if [ "$run_status" -ne 0 ]; then
    test_result_finish FAIL "idregs-arm64 pac failed (status $run_status, 124 is a timeout, 3 an unknown output format), see the idregs lines above"
fi

if [ "$pauth" = present ]; then
    if [ "$generic" != present ]; then
        test_result_record FAIL "FEAT_PAuth is present without generic authentication (FEAT_PAuth_Generic $generic), Linux exposes both or neither"
    fi
    cpu_idregs_pac_el0_problems "$PAC" >"$OUT_DIR/problems.txt"
    for check in roundtrip fault cpus reset hwcap; do
        lines=$(grep "^$check: " "$OUT_DIR/problems.txt" | sed "s/^$check: //" | tr '\n' ';')
        case "$check" in
            roundtrip) what="APIA, APIB, APDA and APDB sign and authenticate back and APGA gives a PAC on every CPU" ;;
            fault) what="An authentication with a wrong modifier faults for every key on every CPU" ;;
            cpus) what="Every CPU gives the same PAC for each key" ;;
            reset) what="PR_PAC_RESET_KEYS changes all five keys" ;;
            hwcap) what="The paca and pacg hwcaps are set" ;;
        esac
        if [ -n "$lines" ]; then
            test_result_record FAIL "Not true: $what: $lines"
        else
            test_result_record PASS "$what"
        fi
    done
else
    cpu_idregs_pac_not_exposed_problems "$PAC" >"$OUT_DIR/problems.txt"
    if [ -s "$OUT_DIR/problems.txt" ]; then
        test_result_record FAIL "Pointer authentication is not in the EL0 ID view ($pauth) but is in use: $(tr '\n' ';' <"$OUT_DIR/problems.txt")"
    else
        test_result_record PASS "FEAT_PAuth is $pauth in the EL0 ID view and consistently not exposed: no paca/pacg hwcap and no CPU signs"
    fi
fi
test_result_finish
