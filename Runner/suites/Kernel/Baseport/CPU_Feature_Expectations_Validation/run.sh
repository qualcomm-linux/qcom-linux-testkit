#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Decode the AArch64 ID registers into Arm FEAT_* names and check them
# against the kernel and against the board's lists. idregs-arm64 gives two
# views: MRS from EL0 (the sanitised value, user-visible fields only) and
# KVM_GET_ONE_REG of a fresh vCPU (hidden fields too, minus what KVM keeps
# from guests), with ID_AA64MMFR2_EL1.NV probed through KVM. A feature is
# present when either view shows it, absent when every view that can show
# its fields shows none, unknown otherwise.
# Checks: every capability the kernel logged as "CPU features: detected" is
# not absent; a KVM vCPU with nested virtualization can be created exactly
# when KVM offers KVM_CAP_ARM_EL2; every FEAT in --expected is present (a
# feature the silicon has but the firmware hides fails); none in --absent is.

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

TESTNAME="CPU_Feature_Expectations_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

BINARY=""
BINARY_DIR=""
TIMEOUT=120
EXPECTED=""
ABSENT=""

usage() {
    cat <<USAGE
Usage: $0 [options]

  --expected "FEAT ..."  FEAT_* names that must be present (default none)
  --absent "FEAT ..."    FEAT_* names that must not be present (default none)
  --binary PATH          idregs-arm64 to use (default: the installed one, then --binary-dir)
  --binary-dir DIR       Directory holding a staged idregs-arm64, used when none is installed
  --timeout S            Limit for the idregs-arm64 run (default $TIMEOUT)

FEAT_* names are those of lib_cpu_idregs.sh cpu_idregs_feature_table.
USAGE
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --binary|--binary-dir|--timeout|--expected|--absent)
                [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
                case "$1" in
                    --binary) BINARY=$2 ;;
                    --binary-dir) BINARY_DIR=$2 ;;
                    --timeout) TIMEOUT=$2 ;;
                    --expected) EXPECTED=$2 ;;
                    --absent) ABSENT=$2 ;;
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
# Names must exist in the table before anything runs.
unknown_names=""
for f in $EXPECTED $ABSENT; do
    cpu_idregs_feature_table | awk -v f="$f" '$1 == f { found = 1 } END { exit !found }' ||
        unknown_names="$unknown_names $f"
done
[ -z "$unknown_names" ] ||
    test_result_finish FAIL "Unknown FEAT_* names in --expected/--absent:$unknown_names, use the names of cpu_idregs_feature_table in Runner/utils/lib_cpu_idregs.sh"
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed head tr cat uname; then
    test_result_finish SKIP "Image-provided utilities for CPU feature validation are unavailable (awk grep sed head tr cat uname)"
fi
[ "$(uname -m)" = aarch64 ] ||
    test_result_finish SKIP "AArch64 ID registers exist only on arm64 kernels, this machine is $(uname -m)"
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "Kernel: $(uname -r), expected: ${EXPECTED:-none}, absent: ${ABSENT:-none}"
ensure_reasonable_clock || log_warn "System clock is still before 2020, log timestamps are not wall-clock time"
wait_for_time_sync || log_info "System clock is not synchronized, log timestamps may step later"
tool_status=0
cpu_idregs_select_tool "$BINARY" "$BINARY_DIR" || tool_status=$?
case "$tool_status" in
    0) ;;
    1) test_result_finish SKIP "$CPU_IDREGS_REASON" ;;
    *) test_result_finish FAIL "$CPU_IDREGS_REASON" ;;
esac

# KVM gives the view with the fields hidden from EL0. Without /dev/kvm (a
# Gunyah boot without EL2 for Linux, or CONFIG_KVM off) those stay unknown.
kvm_status=0
kvm_check_host_ready "$OUT_DIR" || kvm_status=$?
case "$kvm_status" in
    0) log_info "KVM view: available" ;;
    1) log_warn "KVM view: not usable ($KVM_HOST_REASON), the KVM suites judge this; features with fields hidden from EL0 are unknown" ;;
    *) log_info "KVM view: not available ($KVM_HOST_REASON), features with fields hidden from EL0 are unknown" ;;
esac

# shellcheck disable=SC2034 # Shared finish invokes the owned-child cleanup.
TEST_RESULT_CLEANUP=bounded_timeout_cancel
REGS="$OUT_DIR/idregs.txt"
run_status=0
cpu_idregs_run "$CPU_IDREGS_TOOL" - "$REGS" "$TIMEOUT" || run_status=$?
log_file_with_label idregs "$REGS"
if [ "$run_status" -ne 0 ]; then
    test_result_finish FAIL "idregs-arm64 failed (status $run_status, 124 is a timeout, 3 an unknown output format), see the idregs lines above"
fi
kvm_lines=$(awk '$1 == "kvm" && $3 ~ /^0x/ { n++ } END { print n + 0 }' "$REGS")
if [ "$kvm_status" -eq 0 ] && [ "$kvm_lines" -eq 0 ]; then
    test_result_record FAIL "/dev/kvm is usable but idregs-arm64 read no register from a vCPU: $(grep -E '^kvm (unavailable|vcpu-failed)' "$REGS" | tr '\n' ';')"
fi

FEATS="$OUT_DIR/features.txt"
cpu_idregs_decode "$REGS" "$FEATS"
log_file_with_label feature "$FEATS"
log_info "Features present: $(awk '$1 == "present" { printf "%s ", $2 }' "$FEATS")"
log_info "Features unknown: $(awk '$1 == "unknown" { printf "%s ", $2 }' "$FEATS")"

# The kernel's own capability detection reads the same sanitised registers.
BOOT_LOG="$OUT_DIR/boot.log"
boot_status=0
kernel_boot_log_capture "$BOOT_LOG" || boot_status=$?
grep 'CPU features: ' "$BOOT_LOG" 2>/dev/null | sed 's/^.*CPU features: /CPU features: /' | sort -u >"$OUT_DIR/cpucaps.txt"
log_file_with_label cpucaps "$OUT_DIR/cpucaps.txt"
if [ "$boot_status" -ne 0 ]; then
    log_warn "The kernel log no longer reaches the boot banner (source ${KERNEL_BOOT_LOG_SOURCE:-none}), detected capabilities may be incomplete"
fi
# An erratum that clears a field from the EL0 view only leaves that feature
# unjudgeable without the KVM view.
hidden_by=$(cpu_idregs_erratum_hidden "$OUT_DIR/cpucaps.txt" "$REGS" "$FEATS")
if [ -n "$hidden_by" ]; then
    log_info "Not judged from the EL0 view (kernel erratum, no KVM view): $(printf '%s\n' "$hidden_by" | tr '\n' ';')"
fi
contradict=""
detected=0
while IFS= read -r row; do
    feat=${row%%|*}
    ere=${row#*|}
    line=$(grep -E "CPU features: detected: ($ere)" "$OUT_DIR/cpucaps.txt" | head -n 1)
    [ -n "$line" ] || continue
    case "$line" in
        *" on CPU"[0-9]*)
            log_info "Kernel detected '$line': a per-CPU capability, not judged against the system-wide field"
            continue
            ;;
    esac
    detected=$((detected + 1))
    state=$(cpu_idregs_feature_state "$FEATS" "$feat")
    log_info "Kernel detected '$ere': $feat is $state"
    [ "$state" = absent ] && contradict="$contradict $feat"
done <<EOF2
$(cpu_idregs_cpucap_table)
EOF2
if [ -n "$contradict" ]; then
    test_result_record FAIL "The kernel detected capabilities whose ID register fields decode as absent:$contradict"
elif [ "$detected" -gt 0 ]; then
    test_result_record PASS "None of the $detected capabilities the kernel detected decodes as absent"
fi

# Nested virtualization: KVM_CAP_ARM_EL2 and a vCPU with KVM_ARM_VCPU_HAS_EL2.
if [ "$kvm_lines" -gt 0 ]; then
    cap_el2=$(awk '$1 == "kvm-cap" && $2 == "ARM_EL2" { print $3 }' "$REGS")
    vcpu_el2=$(awk '$1 == "kvm-vcpu-el2" { print $2 }' "$REGS")
    nv=$(awk '$1 == "kvm-mmfr2-nv" { print $2 }' "$REGS")
    log_info "Nested virtualization: KVM_CAP_ARM_EL2=${cap_el2:-none} vCPU with HAS_EL2=${vcpu_el2:-none} host MMFR2.NV=${nv:-none}"
    if [ "${cap_el2:-0}" -gt 0 ] 2>/dev/null && [ "$vcpu_el2" != ok ]; then
        test_result_record FAIL "KVM offers KVM_CAP_ARM_EL2 but a vCPU with KVM_ARM_VCPU_HAS_EL2 cannot be created ($vcpu_el2)"
    elif [ "$vcpu_el2" = ok ] && ! [ "${cap_el2:-0}" -gt 0 ] 2>/dev/null; then
        test_result_record FAIL "A vCPU with KVM_ARM_VCPU_HAS_EL2 was created although KVM does not offer KVM_CAP_ARM_EL2 (${cap_el2:-none})"
    else
        test_result_record PASS "Nested virtualization is consistent: KVM_CAP_ARM_EL2=${cap_el2:-none}, vCPU with HAS_EL2 ${vcpu_el2:-none}"
    fi
fi

unverified=""
for f in $EXPECTED; do
    state=$(cpu_idregs_feature_state "$FEATS" "$f")
    case "$state" in
        present) test_result_record PASS "Expected $f is present: $(awk -v f="$f" '$2 == f' "$FEATS")" ;;
        absent) test_result_record FAIL "Expected $f is absent: $(awk -v f="$f" '$2 == f' "$FEATS")" ;;
        hidden) unverified="$unverified $f(hidden from EL0 by a kernel erratum)" ;;
        *) unverified="$unverified $f(no view can show it)" ;;
    esac
done
for f in $ABSENT; do
    state=$(cpu_idregs_feature_state "$FEATS" "$f")
    case "$state" in
        present) test_result_record FAIL "$f must be absent but is present: $(awk -v f="$f" '$2 == f' "$FEATS")" ;;
        absent) test_result_record PASS "$f is absent as expected" ;;
        hidden) unverified="$unverified $f(hidden from EL0 by a kernel erratum)" ;;
        *) unverified="$unverified $f(no view can show it)" ;;
    esac
done
if [ -n "$unverified" ]; then
    test_result_finish_skip_unless_failed "Requested features cannot be judged without the KVM view:$unverified; boot with EL2 for Linux (the el2kvm DTB) or drop them from the lists"
fi
if [ "$((TEST_RESULT_PASS_COUNT + TEST_RESULT_FAIL_COUNT))" -eq 0 ]; then
    if [ "$boot_status" -ne 0 ]; then
        test_result_finish FAIL "Nothing could be judged: the kernel log no longer holds the boot capability lines (source ${KERNEL_BOOT_LOG_SOURCE:-none}) and no KVM view or list was given, keep the boot log (journald or a larger log buffer)"
    fi
    test_result_finish FAIL "The boot log holds no 'CPU features: detected' line the decode table maps, see the cpucaps lines above"
fi
test_result_finish
