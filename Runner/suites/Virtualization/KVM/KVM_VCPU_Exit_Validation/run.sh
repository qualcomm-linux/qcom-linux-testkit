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
# shellcheck disable=SC1091
. "$TOOLS/lib_pkg_provider.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kvm.sh"
TESTNAME="KVM_VCPU_Exit_Validation"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

TIMEOUT="30"

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Run a tiny AArch64 guest on one KVM vCPU and verify its MMIO and PSCI SYSTEM_OFF exits.
  --timeout <value>  Seconds allowed for the guest to reach its final exit
EOF
}

# parse_args <arguments>...
# Parse explicit values before accessing runtime evidence.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            test_result_finish SKIP "Help requested, no test executed"
        fi
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            test_result_finish FAIL "Missing value for $1"
        fi
        case "$2" in
            --*)
                test_result_finish FAIL "Missing value for $1 before option=$2"
                ;;
        esac
        case "$1" in
            --timeout)
                TIMEOUT="$2"
                ;;
            *)
                test_result_finish FAIL "Unknown option=$1"
                ;;
        esac
        shift 2
    done
}

parse_args "$@"

pkg_apply_runtime_dependency_policy
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat awk grep sed tr uname mkdir date; then
    test_result_finish SKIP "Required shell tools remain unavailable after permitted dependency recovery"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create retained evidence under CWD=$PWD"

if ! printf '%s\n' "$TIMEOUT" | grep -Eq '^[1-9][0-9]{0,3}$' || [ "$TIMEOUT" -gt 3600 ]; then
    test_result_finish FAIL "--timeout must be a decimal number of seconds from 1 to 3600"
fi
case "$(uname -m)" in
    aarch64|arm64)
        ;;
    *)
        test_result_finish SKIP "The bundled guest code is AArch64, run this test on an Arm64 KVM host"
        ;;
esac
kvm_check_host_ready "$OUT_DIR/before"
host_status=$?
case "$host_status" in
    0)
        ;;
    2)
        test_result_finish SKIP "$KVM_HOST_REASON"
        ;;
    *)
        test_result_finish FAIL "$KVM_HOST_REASON"
        ;;
esac
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies python3 || [ ! -r "$TOOLS/kvm_vcpu_exit.py" ]; then
    test_result_finish SKIP "The KVM vCPU run needs image-provided python3 and the bundled $TOOLS/kvm_vcpu_exit.py"
fi
if ! log_mark=$(kernel_log_mark); then
    test_result_finish SKIP "KVM host-health validation needs a readable kernel log (dmesg) around the guest run"
fi
# shellcheck disable=SC2034 # Shared finish invokes the owned-child cleanup.
TEST_RESULT_CLEANUP=bounded_timeout_cancel
trap 'test_result_finish FAIL "KVM vCPU exit validation interrupted"' HUP INT TERM
run_with_bounded_timeout $((TIMEOUT + 10)) python3 "$TOOLS/kvm_vcpu_exit.py" --timeout "$TIMEOUT" \
    >"$OUT_DIR/vcpu-run.log" 2>&1
client_status=$?
log_file_with_label KVM-vCPU "$OUT_DIR/vcpu-run.log"
if ! kernel_log_since "$log_mark" "$OUT_DIR/kernel-window.log"; then
    test_result_record FAIL "Kernel log became unavailable after the guest run, host health is unverified"
else
    kvm_kernel_log_faults "$OUT_DIR/kernel-window.log" >"$OUT_DIR/kvm-faults.log"
    if [ -s "$OUT_DIR/kvm-faults.log" ]; then
        log_file_with_label KVM-faults "$OUT_DIR/kvm-faults.log"
        test_result_record FAIL "The guest run logged KVM kernel faults, inspect $OUT_DIR/kvm-faults.log"
    fi
fi
if [ "$client_status" -eq 2 ]; then
    reason=$(sed -n 's/^kvm-vcpu-exit: SKIP //p' "$OUT_DIR/vcpu-run.log" | head -n 1)
    test_result_finish SKIP "KVM vCPU run prerequisite unavailable: ${reason:-see $OUT_DIR/vcpu-run.log}"
fi
if [ "$client_status" -ne 0 ]; then
    reason=$(sed -n 's/^kvm-vcpu-exit: FAIL //p' "$OUT_DIR/vcpu-run.log" | head -n 1)
    test_result_finish FAIL "KVM vCPU run exited status=$client_status: ${reason:-inspect $OUT_DIR/vcpu-run.log}"
fi
# The client checks each exit, cross-check that all four were reported once.
if ! awk '
    /^exit 1 MMIO write addr=0x10000000 len=4 data=0x5a5ac0de$/ {e1++}
    /^exit 2 MMIO read addr=0x10000004 len=4 data=-$/ {e2++}
    /^exit 3 MMIO write addr=0x10000008 len=4 data=0x13579bdf$/ {e3++}
    /^exit 4 SYSTEM_EVENT type=1$/ {e4++}
    /^kvm-vcpu-exit: PASS$/ {pass++}
    /^kvm-vcpu-exit: (FAIL|SKIP)/ {bad=1}
    END {exit (bad || e1 != 1 || e2 != 1 || e3 != 1 || e4 != 1 || pass != 1)}
' "$OUT_DIR/vcpu-run.log"; then
    test_result_finish FAIL "The vCPU run did not report each expected exit exactly once, inspect $OUT_DIR/vcpu-run.log"
fi
test_result_record PASS "One vCPU ran guest code to MMIO write, MMIO read and PSCI SYSTEM_OFF exits with the expected addresses, data, loaded register and final PC"

test_result_finish
