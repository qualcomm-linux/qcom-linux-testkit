#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Shared evidence helpers for arm64 kernel hardening suites: boot-time CPU
# capability detection, /proc/cpuinfo hwcaps, kernel configuration states and
# opt-in LKDTM fault provocation.
#
# Capability names come from arch/arm64/kernel/cpufeature.c, which logs
# "CPU features: detected: <description>" once a system capability is enabled.
# LKDTM crash types and their expected kernel messages come from
# drivers/misc/lkdtm and tools/testing/selftests/lkdtm/tests.txt.

# shellcheck disable=SC2034 # HARDENING_* and LKDTM_* results are read by sourcing runners.
HARDENING_REASON=""
LKDTM_TRIGGER=""
LKDTM_MODULE_LOADED=0
LKDTM_CRASH_RAN=0

# hardening_capture_boot_log <output-file>
# Save the kernel log of the current boot. Prefers journalctl -k -b because the
# dmesg ring buffer can lose the early capability lines on long-running systems.
# Returns: 0 when the saved log starts at boot (it contains the "Linux version"
# banner), 2 when the log is unavailable or no longer covers early boot.
hardening_capture_boot_log() {
    : >"$1" 2>/dev/null || return 2
    if command -v journalctl >/dev/null 2>&1; then
        journalctl -k -b --no-pager >"$1" 2>/dev/null || : >"$1"
    fi
    if ! grep -q 'Linux version' "$1" 2>/dev/null && command -v dmesg >/dev/null 2>&1; then
        dmesg >"$1" 2>/dev/null || : >"$1"
    fi
    grep -q 'Linux version' "$1" 2>/dev/null || return 2
    return 0
}

# hardening_cpu_feature_detected <boot-log> <description-ERE>
# Return 0 when the boot log reports "CPU features: detected: <description>",
# 1 otherwise. The ERE is anchored at the start of the description.
hardening_cpu_feature_detected() {
    grep -Eq "CPU features: detected: ($2)" "$1" 2>/dev/null
}

# hardening_cpu_feature_lines <boot-log> <description-ERE>
# Print the matching capability lines without timestamps, for evidence.
hardening_cpu_feature_lines() {
    grep -E "CPU features: detected: ($2)" "$1" 2>/dev/null |
        sed 's/^.*CPU features: /CPU features: /' | sort -u
}

# hardening_cpuinfo_flag_count <flag>
# Print "<cpus-with-flag> <cpus-with-features-line>" from /proc/cpuinfo.
# arm64 reports system-wide sanitized hwcaps, so a flag is normally present on
# every CPU or none.
hardening_cpuinfo_flag_count() {
    awk -v want="$1" '
        /^Features[[:space:]]*:/ {
            total++
            for (i = 3; i <= NF; i++) {
                if ($i == want) {
                    with++
                    break
                }
            }
        }
        END {
            printf "%d %d\n", with, total
        }
    ' /proc/cpuinfo 2>/dev/null
}

# hardening_config_state <CONFIG_NAME>
# Print y, m, n or another configured value; "absent" when the readable
# configuration does not mention the symbol (it does not exist in this kernel);
# "unavailable" when no kernel configuration can be read.
hardening_config_state() {
    if ! kernel_config_source >/dev/null 2>&1; then
        printf '%s\n' unavailable
        return 0
    fi
    if hcs_line=$(kernel_config_value "$1" 2>/dev/null); then
        printf '%s\n' "${hcs_line#*=}"
    else
        printf '%s\n' absent
    fi
}

# hardening_require_config <CONFIG_NAME> <fragment-hint>
# Record PASS when the option is y, FAIL when it is disabled or absent, and log
# when the configuration is unreadable. The hint names where to enable it.
# Returns 0 for y, 1 for disabled or absent, 2 for unreadable configuration.
hardening_require_config() {
    hrc_state=$(hardening_config_state "$1")
    case "$hrc_state" in
        y)
            test_result_record PASS "$1=y"
            return 0
            ;;
        unavailable)
            log_warn "$1 could not be checked: the running kernel configuration is unreadable (enable CONFIG_IKCONFIG_PROC or install /boot/config-$(uname -r))"
            return 2
            ;;
        absent)
            test_result_record FAIL "$1 is not set in the running kernel configuration, $2"
            return 1
            ;;
        *)
            test_result_record FAIL "$1=$hrc_state, $2"
            return 1
            ;;
    esac
}

# hardening_toolchain_excludes <kcfi|bti-kernel>
# Print why the compiler the kernel was built with cannot provide the feature
# and return 0 when Kconfig hid the option because of that compiler. Return 1
# when the option is present (y or n) or its absence has another cause, so a
# disabled option stays a configuration gap.
hardening_toolchain_excludes() {
    hte_cc=$(hardening_config_state CONFIG_CC_VERSION_TEXT)
    case "$1" in
        kcfi)
            # arch/Kconfig: CFI depends on ARCH_SUPPORTS_CFI and
            # $(cc-option,-fsanitize=kcfi). Older kernels name it CFI_CLANG and
            # gate it on ARCH_SUPPORTS_CFI_CLANG and CC_IS_CLANG.
            [ "$(hardening_config_state CONFIG_CFI)" = "absent" ] || return 1
            [ "$(hardening_config_state CONFIG_CFI_CLANG)" = "y" ] && return 1
            if [ "$(hardening_config_state CONFIG_ARCH_SUPPORTS_CFI)" = "y" ]; then
                printf '%s\n' "the kernel was built with $hte_cc, which does not accept -fsanitize=kcfi, so Kconfig hides CONFIG_CFI"
                return 0
            fi
            if [ "$(hardening_config_state CONFIG_ARCH_SUPPORTS_CFI_CLANG)" = "y" ] &&
                [ "$(hardening_config_state CONFIG_CC_IS_CLANG)" != "y" ]; then
                printf '%s\n' "the kernel was built with $hte_cc and this kernel offers CONFIG_CFI_CLANG only for Clang"
                return 0
            fi
            return 1
            ;;
        bti-kernel)
            # arch/arm64/Kconfig: ARM64_BTI_KERNEL depends on !CC_IS_GCC
            # (GCC bug 106671) and on Clang older than 21 (llvm-project 215547).
            [ "$(hardening_config_state CONFIG_ARM64_BTI_KERNEL)" = "absent" ] || return 1
            if [ "$(hardening_config_state CONFIG_CC_IS_GCC)" = "y" ]; then
                printf '%s\n' "the kernel was built with $hte_cc and arch/arm64/Kconfig excludes GCC from kernel BTI (GCC bug 106671)"
                return 0
            fi
            hte_clang=$(hardening_config_state CONFIG_CLANG_VERSION)
            case "$hte_clang" in
                ''|*[!0-9]*) return 1 ;;
            esac
            if [ "$(hardening_config_state CONFIG_CC_IS_CLANG)" = "y" ] && [ "$hte_clang" -ge 210000 ]; then
                printf '%s\n' "the kernel was built with $hte_cc and arch/arm64/Kconfig excludes Clang 21 and later from kernel BTI (llvm-project issue 215547)"
                return 0
            fi
            return 1
            ;;
    esac
    return 1
}

# hardening_bti_guarded_paths <smaps-file>
# Print the unique backing paths of mappings whose VmFlags contain "bt",
# which the kernel sets for PROT_BTI mappings of BTI-marked ELF objects.
hardening_bti_guarded_paths() {
    awk '
        /^[0-9a-f]+-[0-9a-f]+ / {
            path = (NF >= 6) ? $6 : "[anon]"
            next
        }
        /^VmFlags:/ {
            for (i = 2; i <= NF; i++) {
                if ($i == "bt" && !(path in seen)) {
                    seen[path] = 1
                    print path
                }
            }
        }
    ' "$1" 2>/dev/null
}

# lkdtm_exercise_gate
# Check that provoking a kernel oops or warning cannot panic the system. A
# permissive kCFI violation, for example, is reported as a WARN.
# Sets HARDENING_REASON. Returns 0 when panic_on_oops and panic_on_warn are 0,
# 2 otherwise.
lkdtm_exercise_gate() {
    leg_poo=$(cat /proc/sys/kernel/panic_on_oops 2>/dev/null || printf 'unreadable\n')
    if [ "$leg_poo" != "0" ]; then
        HARDENING_REASON="kernel.panic_on_oops=$leg_poo, an LKDTM oops would panic the system; set it to 0 to run the exercise"
        return 2
    fi
    leg_pow=$(cat /proc/sys/kernel/panic_on_warn 2>/dev/null || printf 'unreadable\n')
    if [ "$leg_pow" != "0" ]; then
        HARDENING_REASON="kernel.panic_on_warn=$leg_pow, an LKDTM warning would panic the system; set it to 0 to run the exercise"
        return 2
    fi
    return 0
}

# lkdtm_prepare
# Locate the LKDTM DIRECT trigger, loading a modular lkdtm when needed.
# Sets LKDTM_TRIGGER, LKDTM_MODULE_LOADED and HARDENING_REASON.
# Returns: 0 ready, 2 LKDTM or debugfs unavailable.
lkdtm_prepare() {
    LKDTM_TRIGGER=""
    lp_root=$(socinfra_debugfs_root 2>/dev/null || true)
    if [ -z "$lp_root" ]; then
        HARDENING_REASON="debugfs is not mounted, mount it with 'mount -t debugfs none /sys/kernel/debug' to use LKDTM"
        return 2
    fi
    if [ ! -e "$lp_root/provoke-crash/DIRECT" ]; then
        if [ "$(hardening_config_state CONFIG_LKDTM)" = "m" ] &&
           command -v modprobe >/dev/null 2>&1 &&
           modprobe lkdtm >/dev/null 2>&1; then
            LKDTM_MODULE_LOADED=1
            log_info "Loaded the lkdtm module for this test"
        fi
    fi
    if [ ! -w "$lp_root/provoke-crash/DIRECT" ]; then
        HARDENING_REASON="LKDTM is unavailable ($lp_root/provoke-crash/DIRECT missing or not writable, CONFIG_LKDTM=$(hardening_config_state CONFIG_LKDTM)), build the kernel with CONFIG_LKDTM to run fault provocation"
        return 2
    fi
    LKDTM_TRIGGER="$lp_root/provoke-crash/DIRECT"
    return 0
}

# lkdtm_supports <crash-type>
# Return 0 when the DIRECT trigger lists the crash type.
lkdtm_supports() {
    [ -n "$LKDTM_TRIGGER" ] || return 1
    grep -qx "$1" "$LKDTM_TRIGGER" 2>/dev/null
}

# lkdtm_trigger <crash-type> <kernel-log-output> [repeat]
# Provoke a crash type from a child process, which the kernel kills when the
# provocation oopses, and save the kernel log lines logged meanwhile. The log
# window starts at a /dev/kmsg marker, so trap evidence of earlier exercises
# is never counted. Sets HARDENING_REASON and LKDTM_CRASH_RAN.
# Returns: 0 evidence saved, 1 the kernel log could not be read afterwards,
# 2 no exact log window is available (nothing was provoked), 3 the kernel
# refused the trigger write (nothing was provoked).
lkdtm_trigger() {
    lt_count=${3:-1}
    lt_err="$2.write-err"
    if ! lt_mark=$(kernel_log_mark); then
        HARDENING_REASON="dmesg is unavailable or unreadable, LKDTM results could not be judged"
        return 2
    fi
    case "$lt_mark" in
        ''|*[!0-9]*) ;;
        *)
            HARDENING_REASON="/dev/kmsg is not writable, so the kernel log window around LKDTM $1 cannot be delimited exactly; run as root with a writable /dev/kmsg"
            return 2
            ;;
    esac
    # Only the stack canary report returns normally. Any other type can oops
    # inside the debugfs write, and unloading lkdtm afterwards can block.
    [ "$1" = "REPORT_STACK_CANARY" ] || LKDTM_CRASH_RAN=1
    lt_i=0
    while [ "$lt_i" -lt "$lt_count" ]; do
        # A separate cat process writes, so an oops kills it and not this shell.
        lt_rc=0
        { printf '%s\n' "$1" | cat >"$LKDTM_TRIGGER"; } 2>"$lt_err" || lt_rc=$?
        if [ "$lt_rc" -ne 0 ] && [ "$lt_rc" -le 128 ] &&
           grep -Eqi 'not permitted|permission denied' "$lt_err" 2>/dev/null; then
            HARDENING_REASON="The kernel refused the LKDTM $1 trigger write ($(head -n 1 "$lt_err")), kernel lockdown or a security module blocks debugfs writes; boot without lockdown to run the exercise"
            return 3
        fi
        lt_i=$((lt_i + 1))
    done
    if ! kernel_log_since "$lt_mark" "$2" ||
       ! dmesg 2>/dev/null | grep -qF "$lt_mark"; then
        HARDENING_REASON="The kernel log around LKDTM $1 could not be read, or its start marker left the ring buffer"
        return 1
    fi
    return 0
}

# lkdtm_release
# Unload lkdtm when this test loaded it. After a crashing type the module is
# left loaded: an oops inside the debugfs write keeps the file in use, and
# removing it would wait forever for that user to drain.
lkdtm_release() {
    if [ "$LKDTM_MODULE_LOADED" -eq 1 ] && [ "$LKDTM_CRASH_RAN" -eq 1 ]; then
        log_warn "lkdtm stays loaded until reboot: a provoked crash can leave its debugfs file in use, and unloading it could block"
        LKDTM_MODULE_LOADED=0
        return 0
    fi
    if [ "$LKDTM_MODULE_LOADED" -eq 1 ]; then
        if modprobe -r lkdtm >/dev/null 2>&1; then
            LKDTM_MODULE_LOADED=0
        else
            log_warn "The lkdtm module loaded by this test could not be unloaded"
        fi
    fi
    return 0
}

# lkdtm_provoke <crash-type> <kernel-log-output> [repeat]
# Run lkdtm_trigger and record its failure: SKIP when nothing was provoked,
# FAIL when the evidence was lost. Returns 0 only when the evidence is saved.
lkdtm_provoke() {
    lkdtm_trigger "$@"
    case $? in
        0) return 0 ;;
        2|3) test_result_record SKIP "LKDTM $1 was not provoked: $HARDENING_REASON" ;;
        *) test_result_record FAIL "$HARDENING_REASON" ;;
    esac
    return 1
}

# lkdtm_expect_trap <crash-type> <survived-ERE> <evidence-dir>
# Run an LKDTM crash type that a working protection turns into a kernel trap.
# Records PASS when the kernel logged a call trace and not the survival
# message, FAIL when the provocation survived or no trap was logged, and SKIP
# when the crash type is not offered or LKDTM reported XFAIL.
lkdtm_expect_trap() {
    let_log="$3/lkdtm-$1.log"
    if ! lkdtm_supports "$1"; then
        test_result_record SKIP "LKDTM in this kernel does not offer $1"
        return 0
    fi
    lkdtm_provoke "$1" "$let_log" || return 0
    if grep -Eq "$2" "$let_log"; then
        test_result_record FAIL "LKDTM $1 was not stopped: $(grep -E "$2" "$let_log" | head -n 1 | sed 's/^.*\] //')"
    elif grep -Eqi 'call trace:|Internal error:' "$let_log"; then
        test_result_record PASS "LKDTM $1 was trapped by the kernel, see $let_log"
    elif grep -q 'XFAIL:' "$let_log"; then
        test_result_record SKIP "LKDTM $1 is not applicable: $(grep 'XFAIL:' "$let_log" | head -n 1 | sed 's/^.*\] //')"
    else
        test_result_record FAIL "LKDTM $1 logged neither a trap nor the survival message, see $let_log"
    fi
    return 0
}
