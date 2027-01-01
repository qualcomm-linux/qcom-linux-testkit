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
HARDENING_FEATURE_STATE=""
HARDENING_FEATURE_SOURCE=""
LKDTM_TRIGGER=""
LKDTM_MODULE_LOADED=0
LKDTM_CRASH_RAN=0

# hardening_cpu_feature_detected <boot-log> <description-ERE>
# The boot log is saved by kernel_boot_log_capture (functestlib.sh).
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

# hardening_cpu_feature_state <boot-log|""> <description-ERE> <hwcap>
# Decide whether the CPUs implement a feature from the boot capability line,
# or from the /proc/cpuinfo hwcap once the boot messages have left the kernel
# log. Pass "" when no boot log could be captured. Sets
# HARDENING_FEATURE_STATE to 1, 0 or unknown (no Features lines) and
# HARDENING_FEATURE_SOURCE to the evidence used.
hardening_cpu_feature_state() {
    if [ -n "$1" ] && hardening_cpu_feature_detected "$1" "$2"; then
        HARDENING_FEATURE_STATE=1
        HARDENING_FEATURE_SOURCE="boot capability '$2'"
        return 0
    fi
    hcfs_count=$(hardening_cpuinfo_flag_count "$3")
    case "$hcfs_count" in
        0\ [1-9]*) HARDENING_FEATURE_STATE=0 ;;
        [1-9]*\ [1-9]*) HARDENING_FEATURE_STATE=1 ;;
        *) HARDENING_FEATURE_STATE=unknown ;;
    esac
    HARDENING_FEATURE_SOURCE="$3 hwcap on ${hcfs_count%% *} of ${hcfs_count##* } CPUs"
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

# ---------------------------------------------------------------------------
# User-space concurrency, stability and KPI support. The bundled client
# arm64_hardening_client.py runs AArch64 atomics, pointer authentication and
# BTI routines through python3 ctypes, because the images ship no compiler.

# shellcheck disable=SC2034 # Read by sourcing runners.
HARDENING_PROBE=""
HARDENING_WORKER_PIDS=""
HARDENING_WORKER_LOGS=""
HARDENING_LOAD_PID=""

# hardening_native <command> [args...]
# Run the bundled native client, see its --help.
hardening_native() {
    python3 "$TOOLS/arm64_hardening_client.py" "$@"
}

# hardening_kv <text> <key>
# Print the value of the first "<key>=<value>" word of <text>.
hardening_kv() {
    printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -n 1
}

# hardening_native_ready <work-dir>
# Check that the bundled client can map and run its routines from a file in
# <work-dir>. Sets HARDENING_PROBE to its hwcap line, for example
# "hwcap atomics=1 paca=1 pacg=1 bti=1 cpuid=1 pauth_level=3
# pauth_field=ID_AA64ISAR1_EL1.APA", and
# HARDENING_REASON. Returns 0 ready, 2 when python3, its ctypes module or an
# executable file mapping in <work-dir> is unavailable.
hardening_native_ready() {
    HARDENING_PROBE=""
    if ! command -v python3 >/dev/null 2>&1; then
        HARDENING_REASON="python3 is not installed, the bundled client $TOOLS/arm64_hardening_client.py needs python3 with the ctypes module"
        return 2
    fi
    if ! hnr_out=$(hardening_native probe --workdir "$1" 2>&1) ||
       ! printf '%s\n' "$hnr_out" | grep -q '^native ok$'; then
        HARDENING_REASON="The bundled client $TOOLS/arm64_hardening_client.py cannot run its routines from $1 ($(printf '%s\n' "$hnr_out" | tail -n 1)), it needs python3 with the ctypes module and a working directory that allows executable file mappings"
        return 2
    fi
    HARDENING_PROBE=$(printf '%s\n' "$hnr_out" | grep '^hwcap ')
    return 0
}

# hardening_cpu_midr_summary
# Print the distinct MIDR_EL1 values of the CPUs with their counts, such as
# "0x410fd4b2 x4, 0x412fd050 x4", from sysfs or else the implementer and part
# in /proc/cpuinfo. A capability is system-wide only when every core type has
# it.
hardening_cpu_midr_summary() {
    hcms_list=""
    for hcms_file in /sys/devices/system/cpu/cpu[0-9]*/regs/identification/midr_el1; do
        [ -r "$hcms_file" ] || continue
        hcms_list="$hcms_list$(read_first_line "$hcms_file" | sed 's/^0x0*/0x/')
"
    done
    if [ -z "$hcms_list" ]; then
        hcms_list=$(awk -F: '
            /^CPU implementer/ { gsub(/[ \t]/, "", $2); impl = $2 }
            /^CPU part/ { gsub(/[ \t]/, "", $2); print "implementer " impl " part " $2 }
        ' /proc/cpuinfo 2>/dev/null)
    fi
    printf '%s\n' "$hcms_list" | sed '/^$/d' | sort | uniq -c |
        awk '{ c = $1; $1 = ""; sub(/^ /, ""); printf "%s%s x%s", (NR > 1 ? ", " : ""), $0, c }'
}

# hardening_feature_absence <lse|pauth|bti>
# Explain why user space lacks the hwcap of the feature in HARDENING_REASON:
# a kernel command line override, a disabled kernel option, or no
# system-wide support on these CPUs, followed by the CPU MIDRs. Returns 0 when
# the CPUs or the command line leave the feature unavailable, 1 when the
# kernel configuration disables it, a platform configuration gap.
hardening_feature_absence() {
    case "$1" in
        pauth)
            hfa_config=CONFIG_ARM64_PTR_AUTH
            hfa_ere='arm64\.nopauth|id_aa64isar[12]\.(apa|api|apa3|gpa|gpi|gpa3)=.*'
            ;;
        bti)
            hfa_config=CONFIG_ARM64_BTI
            hfa_ere='arm64\.nobti|id_aa64pfr1\.bt=.*'
            ;;
        *)
            hfa_config=CONFIG_ARM64_LSE_ATOMICS
            hfa_ere=""
            ;;
    esac
    hfa_cpus=$(hardening_cpu_midr_summary)
    hfa_cpus="CPU MIDRs: ${hfa_cpus:-unreadable}"
    hfa_tokens=""
    if [ -n "$hfa_ere" ]; then
        hfa_tokens=$(tr ' ' '\n' </proc/cmdline 2>/dev/null | grep -E "^($hfa_ere)\$" | tr '\n' ' ' | sed 's/ $//')
    fi
    hfa_state=$(hardening_config_state "$hfa_config")
    if [ -n "$hfa_tokens" ]; then
        HARDENING_REASON="the kernel command line disables it ($hfa_tokens), $hfa_cpus"
        return 0
    fi
    case "$hfa_state" in
        n | absent)
            # Recent kernels always build LSE atomics and dropped the option.
            if [ "$1" != lse ] || [ "$hfa_state" = n ]; then
                HARDENING_REASON="$hfa_config is $hfa_state in the running kernel, so CPU support is hidden from user space (platform configuration gap), $hfa_cpus"
                return 1
            fi
            ;;
    esac
    HARDENING_REASON="the kernel found no system-wide support on these CPUs ($hfa_config=$hfa_state), $hfa_cpus"
    return 0
}

# hardening_online_cpus
# Print the online CPUs as a comma-separated list of indices.
hardening_online_cpus() {
    expand_cpu_list "$(read_first_line /sys/devices/system/cpu/online)" | tr '\n' ',' | sed 's/,$//'
}

# hardening_hotplug_candidate
# Print the highest-numbered online CPU other than CPU0 whose online control
# is writable. Returns 1 when no CPU can be taken offline.
hardening_hotplug_candidate() {
    hhc_cpu=$(expand_cpu_list "$(read_first_line /sys/devices/system/cpu/online)" |
        while IFS= read -r hhc_i; do
            if [ "$hhc_i" -ne 0 ] && [ -w "$(cpu_hotplug_control_file "$hhc_i")" ]; then
                printf '%s\n' "$hhc_i"
            fi
        done | tail -n 1)
    [ -n "$hhc_cpu" ] || return 1
    printf '%s\n' "$hhc_cpu"
}

# hardening_cpu_set_online <cpu> <0|1> <evidence-dir>
# Take a CPU offline (registering it for cpu_hotplug_cleanup_registered) or
# bring it back online, then wait up to 10 s for the online mask to follow.
# Sets HARDENING_REASON. Returns 0 when the CPU reached the state, 1 otherwise.
hardening_cpu_set_online() {
    if [ "$2" -eq 0 ]; then
        # The error file of the first attempt: when it cannot be created the
        # request is not made and no .err file names the reason.
        if ! hcso_err=$(file_create_error "$3/hotplug_cpu$1_offline_attempt1.err"); then
            HARDENING_REASON="CPU$1 offline request not made: the evidence directory $3 is not writable (${hcso_err:-unknown error})"
            return 1
        fi
        cpu_hotplug_record_offlined_cpu "$1"
        if ! cpu_hotplug_try_offline_with_retry "$1" 3 1 "$3"; then
            HARDENING_REASON="CPU$1 could not be taken offline, see $3/hotplug_cpu$1_*.err"
            return 1
        fi
    else
        hcso_err=$(cpu_hotplug_write_state "$1" 1 online "$3" 2>&1)
        case $? in
            0) ;;
            2)
                HARDENING_REASON="CPU$1 online request not made: $hcso_err"
                return 1
                ;;
            *)
                HARDENING_REASON="CPU$1 could not be brought back online: ${hcso_err:-write to $(cpu_hotplug_control_file "$1") failed}"
                return 1
                ;;
        esac
    fi
    hcso_deadline=$(($(get_monotonic_seconds) + 10))
    while :; do
        if cpu_hotplug_in_online_mask "$1"; then
            [ "$2" -eq 1 ] && return 0
        else
            [ "$2" -eq 0 ] && return 0
        fi
        if [ "$(get_monotonic_seconds)" -ge "$hcso_deadline" ]; then
            HARDENING_REASON="CPU$1 did not reach online=$2 in /sys/devices/system/cpu/online within 10 s"
            return 1
        fi
        sleep 0.1 2>/dev/null || sleep 1
    done
}

# hardening_worker_start <log> <client-command> [args...]
# Start one bundled-client worker in the background with its output in <log>,
# adding its pid to HARDENING_WORKER_PIDS and the log to HARDENING_WORKER_LOGS.
hardening_worker_start() {
    hws_log=$1
    shift
    hardening_native "$@" >"$hws_log" 2>&1 &
    HARDENING_WORKER_PIDS="$HARDENING_WORKER_PIDS $!"
    HARDENING_WORKER_LOGS="$HARDENING_WORKER_LOGS $hws_log"
}

# hardening_workers_release <go-file> <timeout-seconds>
# Wait until every started worker printed "ready", then create <go-file> so
# that they start their measured work together. The file is created in every
# case, so that waiting workers finish. Sets HARDENING_REASON. Returns 1 when
# a worker reported an error or exited first, or the timeout passed.
hardening_workers_release() {
    hwr_deadline=$(($(get_monotonic_seconds) + $2))
    hwr_rc=0
    while :; do
        hwr_pending=""
        for hwr_log in $HARDENING_WORKER_LOGS; do
            if grep -q '^arm64_hardening_client: ' "$hwr_log" 2>/dev/null; then
                HARDENING_REASON="worker $hwr_log failed before the start: $(grep '^arm64_hardening_client: ' "$hwr_log" | head -n 1)"
                hwr_rc=1
                break 2
            fi
            grep -q '^ready$' "$hwr_log" 2>/dev/null || hwr_pending="$hwr_pending $hwr_log"
        done
        [ -z "$hwr_pending" ] && break
        if [ "$(get_monotonic_seconds)" -ge "$hwr_deadline" ]; then
            HARDENING_REASON="workers were not ready within $2 s:$hwr_pending"
            hwr_rc=1
            break
        fi
        sleep 0.1 2>/dev/null || sleep 1
    done
    : >"$1"
    return "$hwr_rc"
}

# hardening_workers_stop
# Stop the workers that are still running and forget them, for cleanup.
hardening_workers_stop() {
    for hwst_pid in $HARDENING_WORKER_PIDS; do
        kill -TERM "$hwst_pid" 2>/dev/null || true
    done
    HARDENING_WORKER_PIDS=""
    HARDENING_WORKER_LOGS=""
}

# hardening_workers_overlap_ms <log>...
# Print, in milliseconds, how long every worker of the logs was running its
# measured work at the same time: the earliest "end_ns=" minus the latest
# "start_ns=" of the client output. A value of 0 or less means that some
# workers did not overlap. Prints nothing when a log has no span.
hardening_workers_overlap_ms() {
    awk '
        FNR == 1 { files++ }
        {
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^start_ns=/) { v = substr($i, 10) + 0; if (!seen_s[FILENAME]++ && (ns == 0 || v > ls)) ls = v; ns++ }
                if ($i ~ /^end_ns=/) { v = substr($i, 8) + 0; if (!seen_e[FILENAME]++ && (ne == 0 || v < fe)) fe = v; ne++ }
            }
        }
        END {
            if (files > 0 && ns == files && ne == files) printf "%.1f\n", (fe - ls) / 1e6
        }
    ' "$@"
}

# hardening_overlap_covers <overlap-ms> <busy-seconds>
# Return 0 when the workers overlapped: for more than 0 ms, or for at least
# 80 % of <busy-seconds> when they were asked to keep working that long. Sets
# HARDENING_OVERLAP_MIN_MS to the required overlap.
hardening_overlap_covers() {
    HARDENING_OVERLAP_MIN_MS=$(awk -v s="${2:-0}" 'BEGIN { printf "%.1f\n", s * 800 }')
    awk -v o="${1:-0}" -v m="$HARDENING_OVERLAP_MIN_MS" 'BEGIN { exit !(o > 0 && o >= m) }'
}

# hardening_atomic_round <dir> <cpus> <workers-per-cpu> <operations> <iterations> <futex-iterations> <timeout-seconds> [busy-seconds]
# Run one round of bundled-client atomic workers on a shared counter in
# <dir>: <workers-per-cpu> workers pinned to each CPU of the comma-separated
# <cpus>, worker N using entry N modulo the space-separated <operations>
# (ldadd, cas, llsc or futex) for batches of <iterations> increments,
# <futex-iterations> for futex, repeated until every worker has started so
# that all of them increment at the same time however fast the CPUs are, and
# for at least [busy-seconds] (default 0) after the start. The workers are
# released together and waited for at most <timeout-seconds>. The round then
# needs the exact total of the increments the workers report (modulo 2^32 with
# futex workers, whose FUTEX_WAKE_OP adds to the low 32-bit word), workers
# overlapping as hardening_overlap_covers requires and, without futex workers,
# every increment reading a distinct previous value. Sets
# HARDENING_ROUND_SUMMARY on success, HARDENING_REASON otherwise. Returns 0
# when the round passed, 1 when it failed.
hardening_atomic_round() {
    har_dir=$1
    har_cpus=$2
    har_per=$3
    har_oplist=$4
    har_iterations=$5
    har_futex_iterations=$6
    har_timeout=$7
    har_busy=${8:-0}
    har_counter="$1/counter"
    HARDENING_ROUND_SUMMARY=""
    mkdir -p "$har_dir" || {
        HARDENING_REASON="cannot create $har_dir"
        return 1
    }
    if ! hardening_native atomic-init "$har_counter" 2>"$har_dir/init.err"; then
        HARDENING_REASON="the shared counter could not be created: $(head -n 1 "$har_dir/init.err")"
        return 1
    fi
    HARDENING_WORKER_PIDS=""
    HARDENING_WORKER_LOGS=""
    har_count=$(($(printf '%s\n' "$har_cpus" | tr ',' '\n' | grep -c .) * har_per))
    har_w=0
    for har_cpu in $(printf '%s\n' "$har_cpus" | tr ',' ' '); do
        har_k=0
        while [ "$har_k" -lt "$har_per" ]; do
            # shellcheck disable=SC2086 # The operation list is split on purpose.
            set -- $har_oplist
            shift $((har_w % $#))
            har_n=$har_iterations
            [ "$1" = futex ] && har_n=$har_futex_iterations
            hardening_worker_start "$har_dir/worker-$har_w.log" atomic-worker --workdir "$har_dir" \
                --counter "$har_counter" --op "$1" --iterations "$har_n" --workers "$har_count" \
                --seconds "$har_busy" --cpu "$har_cpu" --go "$har_dir/go"
            har_w=$((har_w + 1))
            har_k=$((har_k + 1))
        done
    done
    if ! hardening_workers_release "$har_dir/go" 60; then
        har_reason=$HARDENING_REASON
        # shellcheck disable=SC2086 # The pid list is split on purpose.
        wait_pids_bounded 30 "$har_dir/status.txt" $HARDENING_WORKER_PIDS
        HARDENING_WORKER_PIDS=""
        HARDENING_REASON=$har_reason
        return 1
    fi
    # shellcheck disable=SC2086 # The pid list is split on purpose.
    wait_pids_bounded "$har_timeout" "$har_dir/status.txt" $HARDENING_WORKER_PIDS
    HARDENING_WORKER_PIDS=""
    har_failed=$(awk '$2 != 0' "$har_dir/status.txt" | wc -l | tr -d ' ')
    if [ "$har_failed" -ne 0 ]; then
        # shellcheck disable=SC2086 # The log list is split on purpose.
        har_detail=$(grep -h '^FAIL\|^arm64_hardening_client' $HARDENING_WORKER_LOGS | head -n 1)
        HARDENING_REASON="$har_failed of $har_w workers failed (pid and status $(awk '$2 != 0 { print $1 " " $2; exit }' "$har_dir/status.txt"), 124 means the $har_timeout s limit)${har_detail:+: $har_detail}"
        return 1
    fi
    # shellcheck disable=SC2086 # The log list is split on purpose.
    if ! hardening_native atomic-verify --counter "$har_counter" $HARDENING_WORKER_LOGS >"$har_dir/verify.log" 2>&1; then
        HARDENING_REASON=$(grep -m 1 '^FAIL\|^arm64_hardening_client' "$har_dir/verify.log" || tail -n 1 "$har_dir/verify.log")
        return 1
    fi
    # shellcheck disable=SC2086 # The log list is split on purpose.
    har_overlap=$(hardening_workers_overlap_ms $HARDENING_WORKER_LOGS)
    if ! hardening_overlap_covers "$har_overlap" "$har_busy"; then
        HARDENING_REASON="the counter is exact but the workers did not run at the same time long enough (overlap ${har_overlap:-unknown} ms, required more than 0 and at least $HARDENING_OVERLAP_MIN_MS ms)"
        return 1
    fi
    har_total=$(sed -n 's/^counter observed=\([0-9]*\) .*/\1/p' "$har_dir/verify.log")
    # shellcheck disable=SC2086 # The log list is split on purpose.
    har_ops=$(sed -n 's/^worker op=\([a-z]*\) .*/\1/p' $HARDENING_WORKER_LOGS | sort | uniq -c |
        awk '{ printf "%s%s x%s", (NR > 1 ? ", " : ""), $2, $1 }')
    HARDENING_ROUND_SUMMARY="$har_w workers ($har_ops) overlapped for $har_overlap ms, the shared counter reached exactly $har_total"
    if grep -q '^counter exact modulo' "$har_dir/verify.log"; then
        HARDENING_ROUND_SUMMARY="$HARDENING_ROUND_SUMMARY modulo 2^32"
    fi
    if grep -q '^fetched values distinct' "$har_dir/verify.log"; then
        HARDENING_ROUND_SUMMARY="$HARDENING_ROUND_SUMMARY and every increment read a distinct previous value"
    fi
    return 0
}

# hardening_worker_round <dir> <cpus> <workers-per-cpu> <timeout-seconds> <client-command> [args...]
# Run one round of bundled-client workers such as pac-worker or bti-worker:
# <workers-per-cpu> workers homed on each CPU of the comma-separated <cpus>,
# each started with "--cpu <home> --go <dir>/go" and the args, released
# together and waited for at most <timeout-seconds>. Every worker must exit 0
# with a "result ok" line, and all of them must overlap as
# hardening_overlap_covers requires, for "--seconds S" among the args at
# least 80 % of S. Leaves the logs in HARDENING_WORKER_LOGS. Sets
# HARDENING_ROUND_SUMMARY on success, HARDENING_REASON with the first worker
# failure otherwise. Returns 0 when the round passed, 1 when it failed.
hardening_worker_round() {
    hwrd_dir=$1
    hwrd_cpus=$2
    hwrd_per=$3
    hwrd_timeout=$4
    shift 4
    hwrd_busy=0
    hwrd_prev=""
    for hwrd_arg in "$@"; do
        [ "$hwrd_prev" = "--seconds" ] && hwrd_busy=$hwrd_arg
        hwrd_prev=$hwrd_arg
    done
    HARDENING_ROUND_SUMMARY=""
    mkdir -p "$hwrd_dir" || {
        HARDENING_REASON="cannot create $hwrd_dir"
        return 1
    }
    HARDENING_WORKER_PIDS=""
    HARDENING_WORKER_LOGS=""
    hwrd_w=0
    for hwrd_cpu in $(printf '%s\n' "$hwrd_cpus" | tr ',' ' '); do
        hwrd_k=0
        while [ "$hwrd_k" -lt "$hwrd_per" ]; do
            hardening_worker_start "$hwrd_dir/worker-$hwrd_w.log" "$@" --workdir "$hwrd_dir" \
                --cpu "$hwrd_cpu" --go "$hwrd_dir/go"
            hwrd_w=$((hwrd_w + 1))
            hwrd_k=$((hwrd_k + 1))
        done
    done
    hwrd_rc=0
    hardening_workers_release "$hwrd_dir/go" 60 || hwrd_rc=1
    hwrd_reason=$HARDENING_REASON
    # shellcheck disable=SC2086 # The pid list is split on purpose.
    wait_pids_bounded "$hwrd_timeout" "$hwrd_dir/status.txt" $HARDENING_WORKER_PIDS
    HARDENING_WORKER_PIDS=""
    if [ "$hwrd_rc" -ne 0 ]; then
        HARDENING_REASON=$hwrd_reason
        return 1
    fi
    hwrd_failed=$(awk '$2 != 0' "$hwrd_dir/status.txt" | wc -l | tr -d ' ')
    # shellcheck disable=SC2086 # The log list is split on purpose.
    hwrd_ok=$(grep -l '^result ok' $HARDENING_WORKER_LOGS | wc -l | tr -d ' ')
    if [ "$hwrd_failed" -ne 0 ] || [ "$hwrd_ok" -ne "$hwrd_w" ]; then
        # shellcheck disable=SC2086 # The log list is split on purpose.
        hwrd_detail=$(grep -h '^FAIL\|^arm64_hardening_client' $HARDENING_WORKER_LOGS | head -n 1)
        HARDENING_REASON="$((hwrd_w - hwrd_ok)) of $hwrd_w workers failed (first pid and status $(awk '$2 != 0 { print $1 " " $2; exit }' "$hwrd_dir/status.txt"), 124 means the $hwrd_timeout s limit)${hwrd_detail:+: $hwrd_detail}"
        return 1
    fi
    # shellcheck disable=SC2086 # The log list is split on purpose.
    hwrd_overlap=$(hardening_workers_overlap_ms $HARDENING_WORKER_LOGS)
    if ! hardening_overlap_covers "$hwrd_overlap" "$hwrd_busy"; then
        HARDENING_REASON="every worker passed but they did not run at the same time long enough (overlap ${hwrd_overlap:-unknown} ms, required more than 0 and at least $HARDENING_OVERLAP_MIN_MS ms), raise the passes or the seconds so that they overlap"
        return 1
    fi
    HARDENING_ROUND_SUMMARY="$hwrd_w workers overlapped for $hwrd_overlap ms"
    return 0
}

# hardening_load_start <seconds> <workers> <log>
# Start a background load of <workers> shell loops that execute an image
# binary (cat) back to back, so new processes with their own pointer
# authentication keys keep switching on every CPU, plus stress-ng --switch
# with <workers> pairs when stress-ng is installed. Everything stops at the
# deadline. Sets HARDENING_LOAD_PID. The load exits 0 when every loop ran its
# command successfully.
hardening_load_start() {
    hls_seconds=$1
    hls_workers=$2
    (
        hls_end=$(($(get_monotonic_seconds) + hls_seconds))
        hls_pids=""
        hls_i=0
        while [ "$hls_i" -lt "$hls_workers" ]; do
            (
                hls_n=0
                while [ "$(get_monotonic_seconds)" -lt "$hls_end" ]; do
                    cat /proc/self/stat >/dev/null || exit 1
                    hls_n=$((hls_n + 1))
                done
                printf 'exec-loop %s execs\n' "$hls_n"
            ) &
            hls_pids="$hls_pids $!"
            hls_i=$((hls_i + 1))
        done
        if command -v stress-ng >/dev/null 2>&1; then
            stress-ng --switch "$hls_workers" --timeout "${hls_seconds}s" --metrics-brief &
            hls_pids="$hls_pids $!"
        fi
        hls_rc=0
        for hls_pid in $hls_pids; do
            wait "$hls_pid" || hls_rc=1
        done
        exit "$hls_rc"
    ) >"$3" 2>&1 &
    HARDENING_LOAD_PID=$!
}

# hardening_scan_kernel_faults <kernel-log> <output> [other-output]
# Save to <output> the kernel faults of a native-client run: fault blocks
# whose header or stack names the code under test, that is a BTI or FPAC
# kernel oops, the EL0 BTI and FPAC trap handlers, the signal generation and
# frame setup of a user fault (force_signal_inject, arm64_force_sig_*,
# force_sig_fault, setup_rt_frame, setup_return), the signal frame restore of
# rt_sigreturn, pointer authentication key handling, futex code, or CPU
# hotplug and feature code; unhandled user exceptions of python3 tasks, which
# run the client with their own trap handlers; and capability conflicts of a
# CPU brought online. Generic syscall entry (el0_svc) and the exit-to-user
# path (get_signal, arch_do_signal_or_restart, exit_to_user_mode_loop, or
# do_notify_resume and do_signal on older kernels), which end every splat
# raised from user space, do not attribute a fault. With [other-output], every
# fault block not attributed this way is written there, block by block
# (kernel_log_filter_faults OTHER_OUT), for the caller to report without
# counting. Returns 0 when something was found.
hardening_scan_kernel_faults() {
    [ -z "${3:-}" ] || : >"$3"
    {
        kernel_log_filter_faults "$1" 'Oops - (BTI|FPAC)|el[01]_bti|el[01]_fpac|force_signal_inject|arm64_force_sig|force_sig_fault|setup_rt_frame|setup_sigframe|setup_return|restore_sigframe|rt_sigreturn|ptrauth|pointer_auth|futex|cpufeature|cpuhp|_cpu_up|_cpu_down|secondary_start' "" "${3:-}" 2>/dev/null
        grep -E 'python3[.0-9]*\[[0-9]+\]: unhandled exception|CPU[0-9]+: (Detected conflict for capability|missing HWCAP)' "$1" 2>/dev/null
    } >"$2"
    [ -s "$2" ]
}

# hardening_cpu_cluster_leaders
# Print "<cpu> <part>" for the first online CPU of every cpufreq policy, or of
# every distinct "CPU implementer:CPU part" in /proc/cpuinfo without cpufreq,
# so a KPI is measured once per core type and cluster. Falls back to the first
# online CPU when neither source is available.
hardening_cpu_cluster_leaders() {
    hccl_online=$(expand_cpu_list "$(read_first_line /sys/devices/system/cpu/online)")
    hccl_parts=$(awk -F: '
        /^processor/ { gsub(/[ \t]/, "", $2); cpu = $2 }
        /^CPU implementer/ { gsub(/[ \t]/, "", $2); impl = $2 }
        /^CPU part/ { gsub(/[ \t]/, "", $2); print cpu, impl ":" $2 }
    ' /proc/cpuinfo 2>/dev/null)
    hccl_leaders=""
    for hccl_policy in /sys/devices/system/cpu/cpufreq/policy*; do
        [ -r "$hccl_policy/related_cpus" ] || continue
        for hccl_cpu in $(read_first_line "$hccl_policy/related_cpus"); do
            printf '%s\n' "$hccl_online" | grep -qx "$hccl_cpu" || continue
            hccl_leaders="$hccl_leaders$hccl_cpu $(printf '%s\n' "$hccl_parts" | awk -v c="$hccl_cpu" '$1 == c { print $2 }')
"
            break
        done
    done
    if [ -n "$hccl_leaders" ]; then
        printf '%s' "$hccl_leaders" | sort -n
        return 0
    fi
    for hccl_entry in $(printf '%s\n' "$hccl_parts" | awk '!seen[$2]++ { print $1 "=" $2 }'); do
        hccl_cpu=${hccl_entry%%=*}
        printf '%s\n' "$hccl_online" | grep -qx "$hccl_cpu" || continue
        hccl_leaders="$hccl_leaders$hccl_cpu ${hccl_entry#*=}
"
    done
    if [ -n "$hccl_leaders" ]; then
        printf '%s' "$hccl_leaders"
        return 0
    fi
    # No cpufreq policy and no CPU part in cpuinfo: measure on the first
    # online CPU only.
    hccl_cpu=$(printf '%s\n' "$hccl_online" | sed -n '1p')
    [ -n "$hccl_cpu" ] && printf '%s unknown\n' "$hccl_cpu"
}

# hardening_kpi_goal <label> <value> <goal> <unit>
# Record FAIL when the optional goal is set and the measured value exceeds it,
# log the comparison otherwise.
hardening_kpi_goal() {
    [ -n "$3" ] || return 0
    if awk -v v="$2" -v g="$3" 'BEGIN { exit !(v > g) }'; then
        test_result_record FAIL "$1: $2 $4 exceeds the goal of $3 $4"
    else
        log_info "$1: $2 $4 meets the goal of $3 $4"
    fi
}

# ---------- Arm64 CPU feature exposure helpers ----------
# Parsers for the per-CPU EL0 ID register, PAC and vector output of the
# bundled arm64_hardening_client.py cpu-features command and of an installed
# idregs-arm64, and for the /proc/cpuinfo Features lines.

# Each parser prints its first offending item on stderr as one
# "<what> <expected> <observed>" line, for the caller's FAIL or SKIP message.

# cpu_features_views <register-log> <online-cpu-list>
# Require a complete, identical system-wide EL0 view on every selected CPU.
cpu_features_views() {
    awk -v cpus="$2" '
        function fail(text) { if (!bad) reason = text; bad = 1 }
        BEGIN { total = split(cpus, list, /[[:space:]]+/); for (i = 1; i <= total; i++) if (list[i] != "") expected["cpu" list[i]] = 1 }
        $1 == "el0" && $2 in expected && $3 ~ /^ID_AA64/ && $4 ~ /^0x[0-9a-fA-F]+$/ {
            if (length($4) != 18) fail($2 " " $3 "=" $4 " is not a 64-bit hex value")
            key = $2 SUBSEP $3
            if (key in observed) fail($2 " " $3 " is reported twice")
            observed[key] = tolower($4)
            registers[$3] = 1
            if ($3 in value && value[$3] != tolower($4)) fail($3 " differs: " owner[$3] "=" value[$3] ", " $2 "=" tolower($4))
            if (!($3 in value)) owner[$3] = $2
            value[$3] = tolower($4)
            count++
        }
        END {
            if (!count) fail("no el0 ID_AA64 register line for CPUs " cpus)
            for (cpu in expected) for (reg in registers) if (!(cpu SUBSEP reg in observed)) fail(cpu " lacks " reg " (other CPUs report it)")
            if (bad) print "EL0 view: " reason > "/dev/stderr"
            exit bad
        }
    ' "$1"
}

# cpu_features_validate_pac <log> <online-cpu-list>
# Require all per-CPU keys, corrupt-modifier faults and key-reset evidence.
cpu_features_validate_pac() {
    awk -v cpus="$2" '
        function fail(text) { if (!bad) reason = text; bad = 1 }
        BEGIN { n = split(cpus, list, /[[:space:]]+/); for (i = 1; i <= n; i++) if (list[i] != "") expected["cpu" list[i]] = 1 }
        $2 in expected && $4 == "sign" {
            if ($8 !~ /^(ok|unsigned)$/) fail($2 " " $3 " sign result=" $8 ", expected ok or unsigned")
            if ($8 == "ok") signed_keys++
            keys[$2, $3]++
        }
        $2 in expected && $3 == "APGA" { if ($6 != "ok") fail($2 " APGA result=" $6 ", expected ok"); keys[$2, $3]++ }
        $2 in expected && $4 == "corrupt" {
            if ($5 != "signal" || ($6 != 4 && $6 != 11)) fail($2 " " $3 " corrupt modifier gave " $5 " " $6 ", expected signal 4 or 11")
            faults[$2, $3]++
        }
        $2 == "reset" && $3 ~ /^AP/ { if ($4 != "changed") fail("reset " $3 " " $4 ", expected changed"); resets[$3]++ }
        END {
            split("APIA APIB APDA APDB APGA", names, " ")
            for (key_index in names) {
                key = names[key_index]
                if (resets[key] != 1) fail("reset " key " reported " resets[key] + 0 " times, expected once")
                for (cpu in expected) {
                    if (keys[cpu, key] != 1) fail(cpu " " key " result reported " keys[cpu, key] + 0 " times, expected once")
                    if (key != "APGA" && faults[cpu, key] != 1) fail(cpu " " key " corrupt-modifier fault reported " faults[cpu, key] + 0 " times, expected once")
                }
            }
            if (!signed_keys) fail("no key signed with result ok")
            if (bad) print "PAC: " reason > "/dev/stderr"
            exit bad
        }
    ' "$1"
}

# cpu_features_validate_kvm_pac <pac-log>
# Require the idregs-arm64 "pac" KVM evidence: a PAC-enabled guest whose
# four keys authenticate their own signature and reject a wrong modifier,
# and a PAC-disabled guest whose four signing attempts leave the pointer
# unchanged and that exits through the expected trap.
cpu_features_validate_kvm_pac() {
    awk '
        function fail(text) { if (!bad) reason = text; bad = 1 }
        $2 == "kvm-ptrauth" && $4 == "auth" { if ($5 != "0x0000000080000000") fail("kvm-ptrauth " $3 " auth gave " $5 ", expected 0x0000000080000000"); auth++ }
        $2 == "kvm-ptrauth" && $4 == "wrong" { if ($5 == "0x0000000080000000") fail("kvm-ptrauth " $3 " authenticated a wrong modifier"); wrong++ }
        $2 == "kvm-ptrauth" && $3 == "done" { positive = $4 == 1; positive_line = $0 }
        $2 == "kvm-noptrauth" && $4 == "sign" { if ($5 != "0x0000000080000000") fail("kvm-noptrauth " $3 " sign changed the pointer to " $5); negative_keys++ }
        $2 == "kvm-noptrauth" && $3 == "done" { negative = $4 == 1 && $6 > 0 && $8 ~ /^0x2000000/; negative_line = $0 }
        END {
            if (!positive) fail("PAC-enabled guest done line is " (positive_line == "" ? "missing" : "\"" positive_line "\"") ", expected done 1")
            if (!negative) fail("PAC-disabled guest done line is " (negative_line == "" ? "missing" : "\"" negative_line "\"") ", expected done 1 with a trap exit 0x2000000...")
            if (auth != 4 || wrong != 4 || negative_keys != 4) fail("auth=" auth + 0 " wrong=" wrong + 0 " disabled-guest sign=" negative_keys + 0 ", expected 4 each")
            if (bad) print "KVM PAC: " reason > "/dev/stderr"
            exit bad
        }
    ' "$1"
}

# cpu_features_vector <vector-log> <feature> <instruction> <online-cpu-list> <decoded-features>
# Compare instruction availability, HWCAP, decoded registers and CPU flags.
# Returns 0 when they agree, 1 when they differ, 2 when the decoded register
# field is unknown.
cpu_features_vector() {
    local log="$1" feature="$2" instruction="$3" cpus="$4" decoded_features="$5" hw register_value flags
    hw=$(awk -v feature="$feature" '
        $1 == "vec" && $2 == "hwcap" { for (i = 3; i < NF; i += 2) if ($i == feature) print $(i + 1) }
    ' "$log")
    case "$hw" in
        0|1)
            ;;
        *)
            printf '%s: HWCAP value=%s in the vec hwcap line, expected 0 or 1\n' "$feature" "${hw:-missing}" >&2
            return 1
            ;;
    esac
    flags=$(awk -v feature="$feature" '
        /^Features[[:space:]]*:/ { count++; have = 0; for (i = 3; i <= NF; i++) if ($i == feature) have = 1; if (!have) absent++ }
        END { if (!count) print "unknown"; else if (absent == count) print 0; else if (!absent) print 1; else print "mixed" }
    ' /proc/cpuinfo)
    if [ "$flags" != "$hw" ]; then
        printf '%s: /proc/cpuinfo Features flag=%s, HWCAP=%s\n' "$feature" "$flags" "$hw" >&2
        return 1
    fi
    if [ -s "$decoded_features" ]; then
        register_value=$(awk -v feature="FEAT_$(printf '%s' "$feature" | tr '[:lower:]' '[:upper:]')" '$1 == feature {print $2}' "$decoded_features")
        case "$register_value:$hw" in
            present:1|absent:0)
                ;;
            unknown:*|'':*)
                printf '%s: decoded ID register field FEAT_%s is %s\n' "$feature" "$feature" "${register_value:-missing}" >&2
                return 2
                ;;
            *)
                printf '%s: decoded ID register field=%s, HWCAP=%s\n' "$feature" "$register_value" "$hw" >&2
                return 1
                ;;
        esac
    else
        printf '%s: no decoded ID register table %s\n' "$feature" "$decoded_features" >&2
        return 2
    fi
    [ -n "$instruction" ] || return 0
    awk -v cpus="$cpus" -v instruction="$instruction" -v present="$hw" -v feature="$feature" '
        function fail(text) { if (!bad) reason = text; bad = 1 }
        BEGIN { n = split(cpus, list, /[[:space:]]+/); for (i = 1; i <= n; i++) if (list[i] != "") expected["cpu" list[i]] = 1 }
        $2 in expected && $3 == instruction {
            seen[$2]++
            if (present && ($4 != "exit" || $5 != 0)) fail($2 " " instruction " gave " $4 " " $5 ", expected exit 0 with HWCAP=1")
            if (!present && ($4 != "signal" || $5 != 4)) fail($2 " " instruction " gave " $4 " " $5 ", expected signal 4 with HWCAP=0")
        }
        END {
            for (cpu in expected) if (seen[cpu] != 1) fail(cpu " " instruction " result reported " seen[cpu] + 0 " times, expected once")
            if (bad) print feature ": " reason > "/dev/stderr"
            exit bad
        }
    ' "$log"
}

# cpu_reporting_flags <cpuinfo-file> <online-cpu-list>
# Emit CPU/flag rows and verify complete, consistent Arm64 userspace exposure.
cpu_reporting_flags() {
    awk -F ':' -v online="$2" '
        function fail(text) { if (!bad) reason = text; bad = 1 }
        BEGIN {
            n = split(online, cpus, /[[:space:]]+/)
            for (i = 1; i <= n; i++) if (cpus[i] != "") { expected[cpus[i]] = 1; expected_count++ }
        }
        {
            key = $1
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
            if (key == "processor") {
                cpu = $2
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", cpu)
                if (cpu !~ /^[0-9]+$/) fail("processor entry \"" cpu "\" is not a CPU number")
                else if (seen[cpu]++) fail("processor " cpu " is listed twice")
            }
            if (key == "Features" && cpu in expected) {
                if (features[cpu]++) fail("CPU" cpu " has two Features lines")
                n = split($2, tokens, /[[:space:]]+/)
                for (i = 1; i <= n; i++) {
                    flag = tokens[i]
                    if (flag == "") continue
                    if (flag !~ /^[a-z][a-z0-9_]*$/) fail("CPU" cpu " Features flag \"" flag "\" is malformed")
                    else if (exposed[cpu, flag]++) fail("CPU" cpu " lists Features flag " flag " twice")
                    if (!(flag in flags)) first_cpu[flag] = cpu
                    flags[flag] = 1
                    count[cpu]++
                    print cpu "|" flag
                }
            }
        }
        END {
            if (!expected_count) fail("no online CPU was given")
            for (cpu in expected) {
                if (seen[cpu] != 1) fail("online CPU" cpu " has " seen[cpu] + 0 " processor entries, expected one")
                else if (features[cpu] != 1) fail("online CPU" cpu " has " features[cpu] + 0 " Features lines, expected one")
                else if (!count[cpu]) fail("online CPU" cpu " has an empty Features line")
                for (flag in flags) if (!exposed[cpu, flag]) fail("CPU" cpu " lacks Features flag " flag " that CPU" first_cpu[flag] " reports")
            }
            if (bad) print "cpuinfo: " reason > "/dev/stderr"
            exit bad
        }
    ' "$1"
}
