#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Check that the KVM state the kernel reports matches the exception level
# the boot firmware handed the CPUs over at and the kvm-arm.mode request:
#   EL1 entry                 KVM reports "HYP mode not available", no init
#                             line, no /dev/kvm (also with kvm-arm.mode=none:
#                             kvm_arm_init() checks the HYP mode first)
#   EL2, kvm-arm.mode=none    "KVM disabled from command line", no /dev/kvm
#   EL2 entry                 one "... mode initialized successfully" line in
#                             the mode the command line asks for (protected ->
#                             Protected, nvhe -> Hyp nVHE/hVHE, nested -> VHE,
#                             arm64_sw.hvhe=1 -> Hyp hVHE, default -> VHE, or
#                             Hyp nVHE on a CPU without VHE), no KVM error
#                             line from the init task (errors from other pids
#                             are a warning), and a usable /dev/kvm
# --expected-mode turns the accepted EL2 mode into an exact contract;
# vhe-nv2 also requires the "+NV2" (nested virtualisation) suffix.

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
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kvm.sh"

TESTNAME="KVM_Hyp_Mode_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

EXPECTED=""

usage() {
    cat <<EOF
Usage: $0 [--expected-mode vhe|vhe-nv2|nvhe|hvhe|protected|unavailable] [--help]

  --expected-mode M  Exact contract for the job's firmware and command line
                     (default: derived from the boot exception level and
                     kvm-arm.mode). unavailable expects no KVM (EL1 entry or
                     kvm-arm.mode=none). vhe-nv2 expects VHE with nested
                     virtualisation ("VHE+NV2 mode initialized
                     successfully", kvm-arm.mode=nested on a FEAT_NV2 CPU).

Run as root or as a member of the group that owns /dev/kvm: at EL2 entry the
suite opens /dev/kvm read/write.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --expected-mode)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            EXPECTED=$2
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
case "$EXPECTED" in
    ''|vhe|vhe-nv2|nvhe|hvhe|protected|unavailable) ;;
    *) test_result_finish FAIL "--expected-mode must be vhe, vhe-nv2, nvhe, hvhe, protected or unavailable, got '$EXPECTED'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed head tail wc tr cat; then
    test_result_finish SKIP "Image-provided text utilities are unavailable (awk grep sed head tail wc tr cat)"
fi
# No interval is measured; the seeded clock only keeps the evidence and log
# timestamps meaningful on boards that boot at 1970.
ensure_reasonable_clock || log_warn "System clock is not reasonable, log timestamps may be wrong"
wait_for_time_sync || true
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
[ "$(uname -m)" = aarch64 ] || test_result_finish SKIP "Not an arm64 kernel ($(uname -m)): the EL2 handoff and kvm-arm.mode are arm64 only"

LOG="$OUT_DIR/kernel-boot.log"
if ! kernel_boot_log_capture "$LOG"; then
    test_result_finish FAIL "The kernel log of this boot does not reach the boot banner (source ${KERNEL_BOOT_LOG_SOURCE:-none}), the KVM init and CPU entry lines cannot be read"
fi
log_info "Kernel: $(uname -r), boot log from $KERNEL_BOOT_LOG_SOURCE"

# arch/arm64/kernel/smp.c (hyp_mode_check) prints the entry mode once.
grep -E 'CPU: (All CPU\(s\) started at EL[12]|CPUs started in inconsistent modes)' "$LOG" >"$OUT_DIR/entry.log"
log_file_with_label_escaped entry-mode "$OUT_DIR/entry.log" 5
if grep -q 'CPUs started in inconsistent modes' "$OUT_DIR/entry.log"; then
    test_result_finish FAIL "The firmware started the CPUs in inconsistent exception levels: $(grep -m 1 'inconsistent' "$OUT_DIR/entry.log")"
fi
EL=$(sed -n 's/.*CPU: All CPU(s) started at \(EL[12]\).*/\1/p' "$OUT_DIR/entry.log" | tail -n 1)
[ -n "$EL" ] || test_result_finish FAIL "No 'CPU: All CPU(s) started at EL1/EL2' line in the boot log, the entry exception level is unknown"

# The kernel treats '-' and '_' in parameter names alike (parameq(), and
# arch/arm64/kernel/pi/idreg-override.c), so read both spellings.
CMODE=""
cm_rc=0
CMODE=$(kernel_cmdline_param kvm-arm.mode) || cm_rc=$?
if [ "$cm_rc" -ne 0 ]; then
    cm_rc=0
    CMODE=$(kernel_cmdline_param kvm_arm.mode) || cm_rc=$?
fi
[ "$cm_rc" -eq 0 ] || CMODE=""
# arm64_sw.hvhe=1 (with VHE masked, id_aa64mmfr1.vh=0) selects hVHE without
# any kvm-arm.mode value.
HVHE=$(kernel_cmdline_param arm64_sw.hvhe 2>/dev/null) || HVHE=""
CFG=$(kernel_config_state CONFIG_KVM 2>/dev/null || printf 'unknown\n')

# arch/arm64/kvm/arm.c kvm_arm_init() and init_hyp_mode() messages.
grep -E 'kvm \[[0-9]+\]: ' "$LOG" >"$OUT_DIR/kvm.log"
log_file_with_label_escaped kvm-boot "$OUT_DIR/kvm.log" 200
INIT=$(grep -E 'mode initialized successfully' "$OUT_DIR/kvm.log")
init_count=$(printf '%s' "$INIT" | grep -c . )
DEV=$(kvm_device_state /dev/kvm)
log_info "Entry: $EL, kvm-arm.mode=${CMODE:-<unset>}, arm64_sw.hvhe=${HVHE:-<unset>}, CONFIG_KVM=$CFG, init lines: $init_count, /dev/kvm: $DEV, expected mode: ${EXPECTED:-derived}"

if [ "$CFG" = n ] && [ ! -s "$OUT_DIR/kvm.log" ]; then
    test_result_finish SKIP "The running kernel is built without KVM (CONFIG_KVM=n), no KVM state to check"
fi

# unavailable_expected <reason-regex> <what>
# KVM must not have initialised and /dev/kvm must be absent.
unavailable_expected() {
    if grep -Eq "$1" "$OUT_DIR/kvm.log"; then
        test_result_record PASS "KVM reports '$(grep -Em 1 "$1" "$OUT_DIR/kvm.log" | sed 's/.*kvm \[[0-9]*\]: //')' for $2"
    else
        test_result_record FAIL "$2, but the kernel does not log the matching KVM line ('$1'): KVM lines: $(head -n 3 "$OUT_DIR/kvm.log" | tr '\n' ' ')"
    fi
    if [ "$init_count" -ne 0 ]; then
        test_result_record FAIL "$2, but KVM logged '$INIT'"
    fi
    if [ "$DEV" = absent ]; then
        test_result_record PASS "/dev/kvm is absent, as expected for $2"
    else
        test_result_record FAIL "/dev/kvm is $DEV although $2"
    fi
}

# kvm_arm_init() (arch/arm64/kvm/arm.c) tests is_hyp_mode_available() before
# kvm-arm.mode=none, so at EL1 entry the HYP line is logged in both cases.
if [ "$EL" = EL1 ]; then
    [ -z "$EXPECTED" ] || [ "$EXPECTED" = unavailable ] ||
        test_result_record FAIL "--expected-mode $EXPECTED, but the firmware entered Linux at EL1, which leaves no hypervisor mode to KVM"
    unavailable_expected 'HYP mode not available' "the CPUs entered Linux at EL1${CMODE:+ (kvm-arm.mode=$CMODE)}"
    test_result_finish
fi
if [ "$CMODE" = none ]; then
    [ -z "$EXPECTED" ] || [ "$EXPECTED" = unavailable ] ||
        test_result_record FAIL "--expected-mode $EXPECTED, but the command line has kvm-arm.mode=none"
    unavailable_expected 'KVM disabled from command line' "kvm-arm.mode=none on the command line at EL2 entry"
    test_result_finish
fi

# EL2 entry.
if [ "$EXPECTED" = unavailable ]; then
    test_result_record FAIL "--expected-mode unavailable, but the CPUs entered Linux at EL2 without kvm-arm.mode=none"
fi
if [ "$init_count" -ne 1 ]; then
    test_result_record FAIL "The CPUs entered at EL2 but KVM logged $init_count 'mode initialized successfully' lines (CONFIG_KVM=$CFG), see the kvm-boot lines above"
    test_result_finish
fi
MODE=$(kvm_boot_init_mode "$INIT") ||
    test_result_finish FAIL "Unrecognised KVM init line (expected Protected/Hyp nVHE/Hyp hVHE/VHE ... mode initialized successfully): $INIT"
# kvm_arm_init() appends "+NV2" when ARM64_HAS_NESTED_VIRT is set.
NV2=no
case "$INIT" in
    *"+NV2 mode initialized"*) NV2=yes ;;
esac
case "$CMODE" in
    protected) accept=protected ;;
    nvhe) accept="nvhe hvhe" ;;
    # early_kvm_mode_cfg() accepts nested only with the kernel in VHE.
    nested) accept=vhe ;;
    *) accept="vhe nvhe" ;;
esac
[ -n "$CMODE" ] || [ "$HVHE" != 1 ] || accept="$accept hvhe"
case "$EXPECTED" in
    '') ;;
    vhe-nv2)
        accept=vhe
        [ "$NV2" = yes ] ||
            test_result_record FAIL "--expected-mode vhe-nv2, but the KVM init line has no +NV2 (nested virtualisation not enabled, kvm-arm.mode=${CMODE:-<unset>}): $INIT"
        ;;
    *) accept=$EXPECTED ;;
esac
case " $accept " in
    *" $MODE "*)
        test_result_record PASS "KVM initialised in $MODE mode at EL2 entry (+NV2: $NV2, kvm-arm.mode=${CMODE:-<unset>}, accepted: $accept): $(printf '%s' "$INIT" | sed 's/.*kvm \[[0-9]*\]: //')"
        ;;
    *)
        test_result_record FAIL "KVM initialised in $MODE mode, but kvm-arm.mode=${CMODE:-<unset>}${EXPECTED:+ and --expected-mode $EXPECTED} accept only: $accept ($INIT)"
        ;;
esac
if [ "$MODE" = nvhe ] && [ -z "$CMODE" ] && [ -z "$EXPECTED" ]; then
    log_warn "Default mode at EL2 entry came up as nVHE: expected on a CPU without VHE (FEAT_VHE), otherwise VHE"
fi
# Only errors logged by the init task count against the handover; later
# "kvm [PID]:" errors come from guests (a VMM pid) of other suites run in the
# same boot and are reported, not judged here.
INIT_PID=$(printf '%s\n' "$INIT" | sed -n 's/.*kvm \[\([0-9][0-9]*\)\]: .*/\1/p')
if ! kvm_log_error_split "$OUT_DIR/kvm.log" "$INIT_PID" "$OUT_DIR/kvm-errors.log" "$OUT_DIR/kvm-other-errors.log"; then
    test_result_record FAIL "Cannot scan the KVM boot lines for init errors: $OUT_DIR/kvm.log"
fi
if [ -s "$OUT_DIR/kvm-other-errors.log" ]; then
    log_warn "KVM errors logged after init by other tasks (guest runs, not the handover): $(head -n 1 "$OUT_DIR/kvm-other-errors.log")"
fi
if [ -s "$OUT_DIR/kvm-errors.log" ]; then
    test_result_record FAIL "KVM logged errors during init (pid $INIT_PID): $(head -n 1 "$OUT_DIR/kvm-errors.log")"
fi
case "$DEV" in
    usable) test_result_record PASS "/dev/kvm is a character device that opens read/write" ;;
    present) test_result_record FAIL "/dev/kvm exists but does not open read/write as uid $(id -u) ($(ls -l /dev/kvm 2>&1)), run as root or in the /dev/kvm group" ;;
    *) test_result_record FAIL "KVM initialised but /dev/kvm is absent" ;;
esac
test_result_finish
