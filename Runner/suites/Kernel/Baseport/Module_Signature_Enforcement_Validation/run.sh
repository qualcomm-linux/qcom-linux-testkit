#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate kernel module signature enforcement: Kconfig and sig_enforce
# agree, the kernel carries no unsigned-module taint (bit 13, E), installed
# modules are signed when CONFIG_MODULE_SIG_ALL=y, and unsigned or damaged
# copies of an unused module are handled as the enforcement state requires.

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
. "$TOOLS/lib_kernel_hardening.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_module_sig.sh"

TESTNAME="Module_Signature_Enforcement_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

REQUIRE_ENFORCEMENT=0
ALLOW_TAINT=1
SAMPLE=20
WORK_DIR=""

usage() {
    cat <<USAGE
Usage: $0 [--require-enforcement 0|1] [--allow-taint 0|1] [--sample N] [--help]

  --require-enforcement 1  FAIL when signature enforcement is not active
                           (default 0: an unenforced image is exercised
                           against its own policy)
  --allow-taint 1          when enforcement is off, load one unsigned library
                           module to prove the E taint (default 1, taints the
                           kernel until reboot); 0 skips that case
  --sample N               installed modules checked for a signature (20)
USAGE
}

cleanup() {
    if [ -n "$MSIG_CAND_NAME" ] && [ "${LOADED_AT_START:-1}" -eq 0 ] &&
       msig_is_loaded "$MSIG_CAND_NAME"; then
        msig_py unload "$MSIG_CAND_NAME" >/dev/null 2>&1 || true
    fi
    if [ -n "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
    return 0
}
# shellcheck disable=SC2034 # Consumed by test_result_finalize.
TEST_RESULT_CLEANUP=cleanup
trap 'test_result_finish FAIL "$TESTNAME interrupted by signal"' HUP INT TERM

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h)
            usage
            exit 0
            ;;
        --require-enforcement)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--require-enforcement needs 0 or 1"
            REQUIRE_ENFORCEMENT="$2"
            shift 2
            ;;
        --allow-taint)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--allow-taint needs 0 or 1"
            ALLOW_TAINT="$2"
            shift 2
            ;;
        --sample)
            [ "$#" -ge 2 ] || test_result_finish FAIL "--sample needs a number"
            SAMPLE="$2"
            shift 2
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
case "$REQUIRE_ENFORCEMENT" in 0|1) ;; *) test_result_finish FAIL "--require-enforcement must be 0 or 1, got '$REQUIRE_ENFORCEMENT'" ;; esac
case "$ALLOW_TAINT" in 0|1) ;; *) test_result_finish FAIL "--allow-taint must be 0 or 1, got '$ALLOW_TAINT'" ;; esac
case "$SAMPLE" in ''|*[!0-9]*) test_result_finish FAIL "--sample must be a number, got '$SAMPLE'" ;; esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed tr uname cat; then
    test_result_finish SKIP "Image-provided utilities are unavailable (awk grep sed tr uname cat)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
WORK_DIR="$OUT_DIR/work"
mkdir -p "$WORK_DIR" || test_result_finish FAIL "Cannot create $WORK_DIR"
log_info "Evidence: $OUT_DIR kernel=$(uname -r) machine=$(uname -m)"
log_info "Options: require-enforcement=$REQUIRE_ENFORCEMENT allow-taint=$ALLOW_TAINT sample=$SAMPLE"

# ---- configuration and enforcement state
cfg_modules=$(hardening_config_state CONFIG_MODULES)
cfg_sig=$(hardening_config_state CONFIG_MODULE_SIG)
cfg_force=$(hardening_config_state CONFIG_MODULE_SIG_FORCE)
cfg_all=$(hardening_config_state CONFIG_MODULE_SIG_ALL)
log_info "CONFIG_MODULES=$cfg_modules CONFIG_MODULE_SIG=$cfg_sig CONFIG_MODULE_SIG_FORCE=$cfg_force CONFIG_MODULE_SIG_ALL=$cfg_all"
if [ "$cfg_modules" = n ] || [ "$cfg_modules" = absent ]; then
    test_result_finish SKIP "CONFIG_MODULES=$cfg_modules: the kernel cannot load modules, signature enforcement does not apply"
fi
msig_decide_enforcement
log_info "Enforcement: enforced=$MSIG_ENFORCED ($MSIG_ENFORCE_WHY)"

if [ "$cfg_sig" = unavailable ]; then
    log_warn "Kernel configuration unreadable, configuration checks are not run"
elif [ "$cfg_sig" = y ]; then
    test_result_record PASS "CONFIG_MODULE_SIG=y"
elif [ "$REQUIRE_ENFORCEMENT" -eq 1 ]; then
    test_result_record FAIL "CONFIG_MODULE_SIG=$cfg_sig but signed modules are required (--require-enforcement 1)"
else
    log_info "CONFIG_MODULE_SIG=$cfg_sig: the kernel does not verify module signatures"
fi
if [ "$cfg_sig" = y ] && [ ! -r /sys/module/module/parameters/sig_enforce ]; then
    test_result_record FAIL "CONFIG_MODULE_SIG=y but /sys/module/module/parameters/sig_enforce is missing"
fi
if [ "$cfg_force" = y ]; then
    if [ "$MSIG_ENFORCED" -eq 1 ]; then
        test_result_record PASS "CONFIG_MODULE_SIG_FORCE=y and enforcement is active ($MSIG_ENFORCE_WHY)"
    else
        test_result_record FAIL "CONFIG_MODULE_SIG_FORCE=y but enforcement is not active ($MSIG_ENFORCE_WHY)"
    fi
fi
if [ "$MSIG_ENFORCED" -eq 1 ] && [ "$cfg_sig" != y ] && [ "$cfg_sig" != unavailable ]; then
    test_result_record FAIL "Enforcement reported ($MSIG_ENFORCE_WHY) with CONFIG_MODULE_SIG=$cfg_sig"
fi
if [ "$REQUIRE_ENFORCEMENT" -eq 1 ]; then
    if [ "$MSIG_ENFORCED" -eq 1 ]; then
        test_result_record PASS "Signature enforcement is active ($MSIG_ENFORCE_WHY)"
    else
        test_result_record FAIL "Signature enforcement is not active ($MSIG_ENFORCE_WHY) and --require-enforcement 1 was given"
    fi
fi

# ---- taint state
taint=$(msig_taint_value)
e_mods=$(msig_taint_e_modules)
log_info "tainted=$taint modules with E taint: ${e_mods:-none}"
if [ "$taint" = unreadable ]; then
    test_result_record FAIL "/proc/sys/kernel/tainted is unreadable, the unsigned-module taint cannot be checked"
elif [ "$(msig_taint_bit "$taint" 13)" -eq 1 ]; then
    test_result_record FAIL "tainted=$taint has bit 13 (E, unsigned module loaded) set before this suite loaded anything"
else
    test_result_record PASS "tainted=$taint: no unsigned-module taint (bit 13)"
fi
if [ -n "$e_mods" ]; then
    test_result_record FAIL "Loaded modules with the E taint: $(printf '%s' "$e_mods" | tr '\n' ' ')"
else
    test_result_record PASS "No loaded module carries the E taint in /sys/module/*/taint"
fi

# ---- installed module signatures and negative loads need the helper
if ! msig_find_python "$TOOLS"; then
    test_result_record SKIP "python3 or $TOOLS/modsig_client.py is unavailable: module signature inspection and the load cases cannot run"
    test_result_finish_skip_unless_failed "python3 is unavailable for the module signature cases"
fi

DMESG_MARK=$(kernel_log_mark 2>/dev/null || true)
if [ "$cfg_all" = y ]; then
    unsigned_list=""
    checked=0
    msig_list_candidates any "$SAMPLE" >"$OUT_DIR/sample.list" 2>/dev/null || true
    while IFS= read -r m; do
        [ -n "$m" ] || continue
        checked=$((checked + 1))
        info=$(msig_py info "$m" 2>&1)
        log_info "signature sample $checked: ${m##*/} $info"
        case "$info" in
            *signed=1*) ;;
            *) unsigned_list="$unsigned_list ${m##*/}" ;;
        esac
    done <"$OUT_DIR/sample.list"
    if [ "$checked" -eq 0 ]; then
        log_info "No installed module could be sampled for signatures"
    elif [ -n "$unsigned_list" ]; then
        test_result_record FAIL "CONFIG_MODULE_SIG_ALL=y but $checked sampled installed modules include unsigned ones:$unsigned_list"
    else
        test_result_record PASS "All $checked sampled installed modules carry a signature (CONFIG_MODULE_SIG_ALL=y)"
    fi
else
    log_info "CONFIG_MODULE_SIG_ALL=$cfg_all: installed-module signatures are not asserted"
fi

if [ "$MSIG_ENFORCED" -eq 1 ]; then
    pick_mode=any
else
    pick_mode=safe
fi
if [ "$(id -u)" -ne 0 ]; then
    test_result_record SKIP "Module load cases need root (uid $(id -u)): finit_module needs CAP_SYS_MODULE"
    test_result_finish_skip_unless_failed "Not running as root, module load cases cannot run"
fi
if ! msig_pick_candidate "$pick_mode" "$OUT_DIR/candidates.list"; then
    test_result_record SKIP "No installed, unloaded, dependency-free ($pick_mode) module found under /lib/modules/$(uname -r) to use for load cases"
    test_result_finish_skip_unless_failed "No loadable unused module on the image for the signature load cases"
fi
LOADED_AT_START=0
log_info "Candidate module: $MSIG_CAND (name $MSIG_CAND_NAME, signed=$MSIG_CAND_SIGNED, pick=$pick_mode)"

sig_active=0
if [ "$cfg_sig" = y ] || [ -r /sys/module/module/parameters/sig_enforce ]; then
    sig_active=1
fi
MSIG_SIG_ACTIVE=$sig_active
export MSIG_SIG_ACTIVE
# Rejected-regardless variants first; the one that may load (taint) last.
for variant in badlen marker-only tamper garbage strip; do
    if [ "$variant" = strip ] && [ "$MSIG_ENFORCED" -eq 0 ] && [ "$ALLOW_TAINT" -eq 0 ]; then
        test_result_record SKIP "Unsigned load case not run: enforcement is off and --allow-taint 0 forbids tainting the kernel"
        continue
    fi
    case "$variant" in
        badlen|marker-only|tamper)
            if [ "$sig_active" -eq 0 ]; then
                test_result_record SKIP "Variant $variant not run: the kernel has no module signature support (CONFIG_MODULE_SIG=$cfg_sig, no sig_enforce parameter), so it ignores the trailer"
                continue
            fi
            ;;
    esac
    rc=0
    msig_check_variant "$variant" "$MSIG_CAND" "$WORK_DIR" "$variant" || rc=$?
    if [ "$rc" -eq 3 ]; then
        test_result_record SKIP "Variant $variant needs a signed source module but $MSIG_CAND is unsigned"
    fi
done

fault_rc=0
msig_fault_check "$DMESG_MARK" "$OUT_DIR" load-cases "$MSIG_CAND_NAME" || fault_rc=$?
if [ "$fault_rc" -eq 1 ]; then
    test_result_record FAIL "Kernel log shows faults in the module load or signature path while loading signature variants (blocks above, saved in $OUT_DIR/kernel-faults-load-cases.log)"
elif [ "$fault_rc" -eq 0 ]; then
    log_info "No kernel faults attributed to the module load path (access: ${DMESG_ACCESS_STATUS:-not-scanned})"
fi

test_result_finish
