#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Shared helpers of the Module_Signature_* suites: enforcement state, taint
# readback, candidate module selection and a signature-variant load check.
# The caller sources functestlib.sh and lib_kernel_hardening.sh first.

MSIG_PY=""
MSIG_ENFORCED=2
# 1 when the running kernel verifies module signatures (CONFIG_MODULE_SIG=y or
# sig_enforce present); callers set 0 otherwise. Without it the kernel never
# sets TAINT_UNSIGNED_MODULE (the taint is set only from the CONFIG_MODULE_SIG
# signature check in kernel/module), so an accepted load is not expected to show E.
# msig_detect_sig_support sets it from the running kernel.
MSIG_SIG_ACTIVE=${MSIG_SIG_ACTIVE:-1}
MSIG_SIG_WHY=""
MSIG_ENFORCE_WHY=""
MSIG_LAST_RC=""
MSIG_LAST_ERR=""
MSIG_LAST_NS=0
MSIG_CAND=""
# shellcheck disable=SC2034 # Read by the suites.
MSIG_CAND_SIGNED=0
MSIG_CAND_NAME=""

# msig_find_python <utils-dir>
# Set MSIG_PY to the helper command line. Return 1 without python3.
msig_find_python() {
    command -v python3 >/dev/null 2>&1 || return 1
    [ -r "$1/modsig_client.py" ] || return 1
    MSIG_PY="$1/modsig_client.py"
    return 0
}

# msig_py <args...>: run the helper under python3.
msig_py() {
    python3 "$MSIG_PY" "$@"
}

# msig_taint_value: print /proc/sys/kernel/tainted, or "unreadable".
msig_taint_value() {
    if [ -r /proc/sys/kernel/tainted ]; then
        mtv_val=$(cat /proc/sys/kernel/tainted 2>/dev/null)
        case "$mtv_val" in
            ''|*[!0-9]*) printf '%s\n' unreadable ;;
            *) printf '%s\n' "$mtv_val" ;;
        esac
    else
        printf '%s\n' unreadable
    fi
}

# msig_taint_bit <value> <bit>: print 0 or 1.
msig_taint_bit() {
    printf '%s\n' $(( ($1 >> $2) & 1 ))
}

# msig_unsigned_taint <tainted-value>: print bit 13 (E) as 0 or 1, or
# "unknown" for an unreadable value. Other taint bits are not this suite's.
msig_unsigned_taint() {
    case "$1" in
        ''|*[!0-9]*) printf '%s\n' unknown ;;
        *) msig_taint_bit "$1" 13 ;;
    esac
}

# msig_unsigned_taint_source: print the kernel log line that names the module
# which set TAINT_UNSIGNED_MODULE (module_augment_kernel_taints() logs it once
# per boot), or nothing when the log does not hold it.
msig_unsigned_taint_source() {
    get_kernel_log 2>/dev/null |
        grep -m 1 'module verification failed: signature and/or required key missing' || true
}

# msig_taint_source_module: print the module name of the
# msig_unsigned_taint_source line ("<name>: module verification failed: ..."),
# or nothing. The line may start with the name (dmesg without timestamps) or
# follow a "[ts] " or "host kernel: " prefix.
msig_taint_source_module() {
    msig_unsigned_taint_source |
        sed -n -e 's/^\([[:alnum:]_-]*\): module verification failed.*/\1/p' \
               -e 's/.*[[:space:]]\([[:alnum:]_-]*\): module verification failed.*/\1/p'
}

# msig_taint_from_pool <name> [modules.dep]: return 0 when module <name> is not
# loaded now and belongs to the "safe" pool (msig_dep_free_modules), the only
# modules the Module_Signature suites load unsigned (--allow-taint 1). Then an
# earlier run of these suites in the same boot explains the sticky bit 13.
# One awk pass over modules.dep (default: the running kernel's).
msig_taint_from_pool() {
    [ -n "$1" ] || return 1
    if msig_is_loaded "$1"; then
        return 1
    fi
    mtp_dep=${2:-/lib/modules/$(uname -r)/modules.dep}
    [ -r "$mtp_dep" ] || return 1
    msig_dep_free_modules "$mtp_dep" safe |
        awk -v n="$1" '{ b = $0; sub(/.*\//, "", b); sub(/\.ko.*$/, "", b); gsub(/-/, "_", b)
                         if (b == n) { f = 1; exit } }
                       END { exit f ? 0 : 1 }'
}

# msig_taint_e_modules: print the names of loaded modules whose taint file
# contains E (TAINT_UNSIGNED_MODULE).
msig_taint_e_modules() {
    for mte_f in /sys/module/*/taint; do
        [ -f "$mte_f" ] || continue
        mte_t=$(cat "$mte_f" 2>/dev/null)
        case "$mte_t" in
            *E*)
                mte_n=${mte_f#/sys/module/}
                printf '%s\n' "${mte_n%/taint}"
                ;;
        esac
    done
}

# msig_decide_enforcement
# Set MSIG_ENFORCED (1 enforced, 0 not enforced) and MSIG_ENFORCE_WHY from
# the sig_enforce parameter, module.sig_enforce on the command line and the
# lockdown level. is_module_sig_enforced() reads only sig_enforce; lockdown
# integrity or confidentiality refuses a module that fails verification
# through security_locked_down(LOCKDOWN_MODULE_SIGNATURE) in module_sig_check(),
# with EPERM, so it counts as enforcement here.
msig_decide_enforcement() {
    MSIG_ENFORCED=0
    MSIG_ENFORCE_WHY="sig_enforce=N"
    mde_p=/sys/module/module/parameters/sig_enforce
    if [ -r "$mde_p" ]; then
        mde_v=$(cat "$mde_p" 2>/dev/null)
        MSIG_ENFORCE_WHY="sig_enforce=$mde_v"
        case "$mde_v" in Y|y|1) MSIG_ENFORCED=1 ;; esac
    else
        MSIG_ENFORCE_WHY="no $mde_p (CONFIG_MODULE_SIG disabled)"
    fi
    if [ -r /proc/cmdline ] && grep -q 'module.sig_enforce=\(1\|y\|Y\)' /proc/cmdline 2>/dev/null; then
        MSIG_ENFORCED=1
        MSIG_ENFORCE_WHY="$MSIG_ENFORCE_WHY, cmdline module.sig_enforce"
    fi
    if [ -r /sys/kernel/security/lockdown ] &&
       grep -q '\[\(integrity\|confidentiality\)\]' /sys/kernel/security/lockdown 2>/dev/null; then
        MSIG_ENFORCED=1
        MSIG_ENFORCE_WHY="$MSIG_ENFORCE_WHY, lockdown $(cat /sys/kernel/security/lockdown 2>/dev/null)"
    fi
}

# msig_detect_sig_support
# Set MSIG_SIG_ACTIVE to 1 when the running kernel verifies module signatures
# (CONFIG_MODULE_SIG=y or the sig_enforce parameter exists), else 0, and set
# MSIG_SIG_WHY to the evidence. Needs hardening_config_state.
msig_detect_sig_support() {
    mds_cfg=$(hardening_config_state CONFIG_MODULE_SIG)
    MSIG_SIG_ACTIVE=0
    MSIG_SIG_WHY="CONFIG_MODULE_SIG=$mds_cfg, no /sys/module/module/parameters/sig_enforce"
    if [ "$mds_cfg" = y ] || [ -r /sys/module/module/parameters/sig_enforce ]; then
        MSIG_SIG_ACTIVE=1
        MSIG_SIG_WHY="CONFIG_MODULE_SIG=$mds_cfg, sig_enforce parameter present"
        [ -r /sys/module/module/parameters/sig_enforce ] ||
            MSIG_SIG_WHY="CONFIG_MODULE_SIG=$mds_cfg, sig_enforce parameter missing"
    fi
    export MSIG_SIG_ACTIVE MSIG_SIG_WHY
}

# msig_module_name <file>: print the module name a file would register.
msig_module_name() {
    mmn_b=${1##*/}
    mmn_b=${mmn_b%%.ko*}
    printf '%s\n' "$mmn_b" | tr '-' '_'
}

# msig_is_loaded <name>: return 0 when /proc/modules lists it.
msig_is_loaded() {
    awk -v n="$1" '$1 == n { f = 1 } END { exit f ? 0 : 1 }' /proc/modules 2>/dev/null
}

# msig_module_list_changes <before> <after>: compare two saved copies of
# /proc/modules by module name and print "+name" for each module only in
# <after> and "-name" for each module only in <before>, one per line.
msig_module_list_changes() {
    awk 'FNR == NR { b[$1] = 1; next }
         { a[$1] = 1; if (!($1 in b)) print "+" $1 }
         END { for (n in b) if (!(n in a)) print "-" n }' "$1" "$2" 2>/dev/null
}

# msig_dep_free_modules <modules.dep> <safe|any>
# Print the dependency-free module paths listed in <modules.dep>, relative to
# its directory. "safe" keeps kernel/lib, crypto, fs and net and leaves out
# self-test and benchmark modules (tcrypt, test_x, test-x, x_test, x-test,
# kunit, selftest, *bench*), whose init may fail by design (find_bit_benchmark
# returns -EINVAL so it can be run again).
msig_dep_free_modules() {
    awk -v mode="$2" '
        NF != 1 { next }
        { p = $1; sub(/:$/, "", p) }
        mode == "safe" {
            if (p !~ /^kernel\/(lib|crypto|fs|net)\//) next
            b = p; sub(/.*\//, "", b)
            if (b ~ /^tcrypt\.ko/ || b ~ /^test[-_]/ || b ~ /[-_]test\.ko/ || b ~ /kunit/ || b ~ /selftest/ || b ~ /bench/) next
        }
        { print p }' "$1"
}

# msig_list_candidates <safe|any> <max>
# Print up to <max> installed, unloaded, dependency-free module files. "safe"
# keeps to library, crypto, filesystem and network code that never probes
# hardware, which is what may be loaded when enforcement is off. Self-test
# and benchmark modules are left out there (see msig_dep_free_modules).
msig_list_candidates() {
    mlc_dir="/lib/modules/$(uname -r)"
    [ -r "$mlc_dir/modules.dep" ] || return 1
    mlc_n=0
    msig_dep_free_modules "$mlc_dir/modules.dep" "$1" |
    while IFS= read -r mlc_rel; do
        mlc_f="$mlc_dir/$mlc_rel"
        [ -f "$mlc_f" ] || continue
        mlc_name=$(msig_module_name "$mlc_f")
        if msig_is_loaded "$mlc_name"; then
            continue
        fi
        printf '%s\n' "$mlc_f"
        mlc_n=$((mlc_n + 1))
        [ "$mlc_n" -lt "$2" ] || break
    done
}

# msig_pick_candidate <safe|any> <list-file>
# Choose the first signed candidate, else the first one the helper can read.
# Set MSIG_CAND, MSIG_CAND_NAME and MSIG_CAND_SIGNED. Return 1 when no module
# is listed, 2 when none is readable (MSIG_PICK_WHY holds the first helper
# error, for example a .ko.zst without zstd).
msig_pick_candidate() {
    MSIG_CAND=""
    MSIG_CAND_SIGNED=0
    MSIG_PICK_WHY=""
    msig_list_candidates "$1" 30 >"$2" 2>/dev/null || true
    [ -s "$2" ] || return 1
    while IFS= read -r mpc_f; do
        if ! mpc_i=$(msig_py info "$mpc_f" 2>&1); then
            [ -n "$MSIG_PICK_WHY" ] || MSIG_PICK_WHY="${mpc_f##*/}: $(printf '%s' "$mpc_i" | tail -n 1)"
            continue
        fi
        [ -n "$MSIG_CAND" ] || MSIG_CAND="$mpc_f"
        case "$mpc_i" in
            *elf=1\ signed=1*)
                MSIG_CAND="$mpc_f"
                # shellcheck disable=SC2034 # Read by the suites.
                MSIG_CAND_SIGNED=1
                break
                ;;
        esac
    done <"$2"
    [ -n "$MSIG_CAND" ] || return 2
    MSIG_CAND_NAME=$(msig_module_name "$MSIG_CAND")
    return 0
}

# msig_expect <variant> <enforced 0|1>
# Print the accepted outcomes: errno names, or LOAD for a successful load.
msig_expect() {
    case "$1:$2" in
        strip:1|garbage:1) printf '%s\n' "EKEYREJECTED EPERM" ;;
        strip:0) printf '%s\n' "LOAD" ;;
        garbage:0) printf '%s\n' "ENOEXEC" ;;
        tamper:1) printf '%s\n' "EKEYREJECTED EBADMSG EPERM" ;;
        tamper:0) printf '%s\n' "EKEYREJECTED EBADMSG LOAD" ;;
        badlen:*|marker-only:*) printf '%s\n' "EBADMSG" ;;
        *) printf '%s\n' "" ;;
    esac
}

# msig_load_once <file>: one finit_module attempt. Set MSIG_LAST_RC, _ERR, _NS.
msig_load_once() {
    mlo_out=$(msig_py load "$1" 1 2>&1)
    MSIG_LAST_RC=$(printf '%s\n' "$mlo_out" | sed -n 's/.*attempt=1 rc=\(-\{0,1\}[0-9]*\) .*/\1/p')
    MSIG_LAST_ERR=$(printf '%s\n' "$mlo_out" | sed -n 's/.* err=\([A-Z0-9_]*\) .*/\1/p')
    MSIG_LAST_NS=$(printf '%s\n' "$mlo_out" | sed -n 's/.* ns=\([0-9]*\).*/\1/p')
    [ -n "$MSIG_LAST_NS" ] || MSIG_LAST_NS=0
    if [ -z "$MSIG_LAST_RC" ]; then
        MSIG_LAST_RC=error
        MSIG_LAST_ERR="helper: $mlo_out"
        return 1
    fi
    return 0
}

# msig_outcome_ok <outcome-list> <rc> <err>: return 0 when the attempt matches.
msig_outcome_ok() {
    for moo_o in $1; do
        if [ "$moo_o" = LOAD ] && [ "$2" = 0 ]; then
            return 0
        fi
        if [ "$moo_o" = "$3" ] && [ "$2" != 0 ]; then
            return 0
        fi
    done
    return 1
}

# msig_check_variant <variant> <src> <workdir> <label>
# Build the variant, load it and compare the result with msig_expect. Rejected
# loads must leave no module and no taint change; accepted loads must show the
# E taint on the module and bit 13, and are unloaded again. Records PASS/FAIL.
# Returns 0 on PASS, 1 on FAIL, 3 when the variant does not apply (not recorded).
msig_check_variant() {
    mcv_var="$1"; mcv_src="$2"; mcv_wd="$3"; mcv_lbl="$4"
    mcv_f="$mcv_wd/$mcv_var-${mcv_src##*/}"
    mcv_f="${mcv_f%.gz}"; mcv_f="${mcv_f%.xz}"; mcv_f="${mcv_f%.zst}"
    mcv_mk=$(msig_py make "$mcv_var" "$mcv_src" "$mcv_f" 2>&1)
    mcv_rc=$?
    if [ "$mcv_rc" -eq 3 ]; then
        log_info "[$mcv_lbl] variant $mcv_var not applicable: $mcv_mk"
        return 3
    fi
    if [ "$mcv_rc" -ne 0 ]; then
        test_result_record FAIL "[$mcv_lbl] could not build variant $mcv_var from $mcv_src: $mcv_mk"
        return 1
    fi
    mcv_exp=$(msig_expect "$mcv_var" "$MSIG_ENFORCED")
    mcv_t0=$(msig_taint_value)
    mcv_b0=$(msig_unsigned_taint "$mcv_t0")
    mcv_name=$MSIG_CAND_NAME
    msig_load_once "$mcv_f" || true
    log_info "[$mcv_lbl] variant=$mcv_var enforced=$MSIG_ENFORCED expect='$mcv_exp' rc=$MSIG_LAST_RC err=$MSIG_LAST_ERR ns=$MSIG_LAST_NS taint_before=$mcv_t0"
    mcv_ret=0
    if ! msig_outcome_ok "$mcv_exp" "$MSIG_LAST_RC" "$MSIG_LAST_ERR"; then
        test_result_record FAIL "[$mcv_lbl] $mcv_var variant of $mcv_name gave rc=$MSIG_LAST_RC $MSIG_LAST_ERR, expected $mcv_exp with enforcement=$MSIG_ENFORCED ($MSIG_ENFORCE_WHY)"
        mcv_ret=1
    fi
    if [ "$MSIG_LAST_RC" = 0 ]; then
        mcv_mt=$(cat "/sys/module/$mcv_name/taint" 2>/dev/null)
        mcv_t1=$(msig_taint_value)
        log_info "[$mcv_lbl] loaded $mcv_name: module taint='$mcv_mt' tainted=$mcv_t1"
        if [ "$mcv_ret" -eq 0 ] && [ "$MSIG_SIG_ACTIVE" -eq 0 ]; then
            log_info "[$mcv_lbl] kernel has no module signature support: E taint not asserted (module taint='$mcv_mt' tainted=$mcv_t1)"
        elif [ "$mcv_ret" -eq 0 ]; then
            case "$mcv_mt" in
                *E*) ;;
                *)
                    test_result_record FAIL "[$mcv_lbl] unsigned $mcv_name loaded but /sys/module/$mcv_name/taint is '$mcv_mt' without E"
                    mcv_ret=1
                    ;;
            esac
            if [ "$mcv_t1" != unreadable ] && [ "$(msig_taint_bit "$mcv_t1" 13)" != 1 ]; then
                test_result_record FAIL "[$mcv_lbl] unsigned $mcv_name loaded but tainted=$mcv_t1 has no bit 13 (E)"
                mcv_ret=1
            fi
        fi
        mcv_u=$(msig_py unload "$mcv_name" 2>&1) || true
        log_info "[$mcv_lbl] $mcv_u"
        if msig_is_loaded "$mcv_name"; then
            test_result_record FAIL "[$mcv_lbl] $mcv_name is still loaded after unload"
            mcv_ret=1
        fi
    else
        if msig_is_loaded "$mcv_name"; then
            test_result_record FAIL "[$mcv_lbl] load of $mcv_var was rejected ($MSIG_LAST_ERR) yet $mcv_name appears in /proc/modules"
            mcv_ret=1
        fi
        mcv_t2=$(msig_taint_value)
        mcv_b2=$(msig_unsigned_taint "$mcv_t2")
        log_info "[$mcv_lbl] rejected: tainted $mcv_t0 -> $mcv_t2 (bit13 $mcv_b0 -> $mcv_b2)"
        if [ "$mcv_b0" = 0 ] && [ "$mcv_b2" = 1 ]; then
            test_result_record FAIL "[$mcv_lbl] rejected load set the unsigned-module taint (bit 13): tainted $mcv_t0 -> $mcv_t2"
            mcv_ret=1
        fi
    fi
    rm -f "$mcv_f"
    if [ "$mcv_ret" -eq 0 ]; then
        test_result_record PASS "[$mcv_lbl] $mcv_var variant of $mcv_name: $MSIG_LAST_ERR as expected ($mcv_exp)"
    fi
    return "$mcv_ret"
}

# msig_fault_regex <module-name>: print the symbols of the module load and
# signature check path that attribute a kernel fault block to this suite.
msig_fault_regex() {
    printf '%s\n' "(^|[^[:alnum:]_])(load_module|module_sig_check|mod_verify_sig|verify_pkcs7_signature|verify_pkcs7_message_sig|pkcs7_[a-z_]+|finit_module|init_module|__do_sys_finit_module|__arm64_sys_finit_module|${1:-no_such_module})([^[:alnum:]_]|$)"
}

# msig_fault_check <mark> <out-dir> <label> <module-name>
# Save the kernel log written after <mark> (kernel_log_mark), keep the fault
# blocks attributed to the module load and signature path and print them on
# the console. Blocks of other drivers are logged as a warning only.
# Return 0 clean, 1 attributed faults, 2 log unreadable (not checked).
msig_fault_check() {
    mfc_log="$2/kernel-$3.log"
    mfc_att="$2/kernel-faults-$3.log"
    if [ -z "$1" ] || ! kernel_log_since "$1" "$mfc_log" 2>/dev/null; then
        log_warn "[$3] kernel log unreadable: faults were not checked"
        return 2
    fi
    mfc_re=$(msig_fault_regex "$4")
    kernel_log_filter_faults "$mfc_log" "$mfc_re" >"$mfc_att" 2>/dev/null || true
    if [ -s "$mfc_att" ]; then
        log_file_with_label_escaped "$3 kernel fault" "$mfc_att" 40
        return 1
    fi
    if grep -Eq 'Oops|BUG:|WARNING:|Call trace:|Unable to handle' "$mfc_log" 2>/dev/null; then
        log_warn "[$3] kernel log has fault blocks not attributed to the module load path (see $mfc_log)"
        grep -E 'Oops|BUG:|WARNING:|Call trace:|Unable to handle' "$mfc_log" | head -n 3 | while IFS= read -r mfc_l; do
            log_warn "[$3] unrelated: $mfc_l"
        done
    fi
    return 0
}

# msig_meminfo_kb <Field>: print a /proc/meminfo value in kB.
msig_meminfo_kb() {
    awk -v k="$1:" '$1 == k { print $2; exit }' /proc/meminfo 2>/dev/null
}
