#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# SELinux helpers shared by the System/SELinux_* suites. Every suite is
# read-only: nothing here changes the SELinux mode, labels or policy.
#
# Two separate facts drive every verdict:
#   - the running state (sel_detect_mode): what the kernel reports now;
#   - the image declaration (sel_resolve_image): what the image says the mode
#     must be (/etc/selinux/config SELINUX=, the kernel command line selinux=,
#     enforcing= and lsm=, the installed policy store).
# A suite validates SELinux only where the image declares it. An image that
# neither enables nor declares SELinux SKIPs with the evidence; it never
# PASSes there.
#
# SELINUX_TEST_ROOT prefixes every proc/sys/etc path so the host tests can use
# fixtures; it is empty on a target. Requires functestlib.sh.

SEL_ROOT="${SELINUX_TEST_ROOT:-}"

# Where SELinux ships, from the packaging (repeated in every SKIP reason).
SEL_PACKAGING="SELinux ships only on the qcom-distro-selinux and qcom-distro-catchall builds (meta-qcom-distro conf/distro/include/qcom-distro-selinux.inc: DISTRO_FEATURES selinux, packagegroup-core-selinux, DEFAULT_ENFORCING=enforcing); the default qcom-distro build, Debian, Ubuntu (AppArmor) and the CentOS kiwi image (kernel without SELinux, no selinux-policy package) do not enable it"

# sel_valid_mode MODE: 0 for disabled|permissive|enforcing.
sel_valid_mode() {
    case "$1" in
        disabled|permissive|enforcing) return 0 ;;
    esac
    return 1
}

# sel_cmdline_value KEY: print the last KEY=value token of /proc/cmdline.
sel_cmdline_value() {
    [ -r "$SEL_ROOT/proc/cmdline" ] || return 0
    tr ' ' '\n' <"$SEL_ROOT/proc/cmdline" | grep "^$1=" | tail -n 1 | cut -d= -f2-
}

# sel_kconfig SYMBOL: print y|m|n|unknown. On a target (no SELINUX_TEST_ROOT)
# the shared kernel_config_value / kernel_config_source (functestlib.sh) read
# /proc/config.gz or /boot/config-$(uname -r); a fixture root reads its own
# proc/config.gz.
sel_kconfig() {
    if [ -z "$SEL_ROOT" ]; then
        if sk_line=$(kernel_config_value "$1" 2>/dev/null); then
            case "${sk_line#*=}" in
                y) echo y ;;
                m) echo m ;;
                *) echo n ;;
            esac
        elif [ -n "$(kernel_config_source 2>/dev/null)" ]; then
            echo n
        else
            echo unknown
        fi
        return 0
    fi
    sk_gz="$SEL_ROOT/proc/config.gz"
    if [ ! -r "$sk_gz" ]; then
        echo unknown
        return 0
    fi
    sk_txt=$(gzip -dc "$sk_gz" 2>/dev/null) || {
        echo unknown
        return 0
    }
    sk_line=$(printf '%s\n' "$sk_txt" | grep -E "^(# )?$1[= ]" | tail -n 1)
    case "$sk_line" in
        "$1=y") echo y ;;
        "$1=m") echo m ;;
        *) echo n ;;
    esac
}

# Deadline for every single SELinux tool run (getenforce, sestatus,
# matchpathcon, stat, ls, kernel log readers): each answers in milliseconds,
# so a run that needs longer hangs.
SEL_CMD_TIMEOUT_S=30

# sel_run_bounded OUTFILE COMMAND [ARG...]: run COMMAND with its stdout and
# stderr in OUTFILE, bounded by SEL_CMD_TIMEOUT_S (functestlib.sh
# run_with_bounded_timeout, polled every 20 ms so a quick tool is not held
# for a second; the runners install runner_install_bounded_timeout_cleanup).
# Returns the command status, 124 when the deadline expired.
sel_run_bounded() {
    srb_out=$1
    shift
    BOUNDED_TIMEOUT_POLL_INTERVAL=0.02 run_with_bounded_timeout "$SEL_CMD_TIMEOUT_S" "$@" >"$srb_out" 2>&1
}

# sel_scratch NAME: print a scratch file path in the suite's diagnostics
# directory (RUN_DIR), else the working directory.
sel_scratch() {
    printf '%s/%s\n' "${RUN_DIR:-$PWD}" "$1"
}

# sel_run_logged COMMAND [ARG...]: print the command line, run it bounded
# (sel_run_bounded), then print its exit status and every output line
# (stdout and stderr). Sets SEL_CMD_OUT and SEL_CMD_RC; returns SEL_CMD_RC
# (124 when the deadline expired). Call it directly, never in a command
# substitution, so the lines reach the console.
sel_run_logged() {
    log_info "Running: $* (timeout ${SEL_CMD_TIMEOUT_S}s)"
    srl_f=$(sel_scratch sel_cmd.out)
    SEL_CMD_RC=0
    sel_run_bounded "$srl_f" "$@" || SEL_CMD_RC=$?
    SEL_CMD_OUT=$(cat "$srl_f" 2>/dev/null)
    rm -f "$srl_f"
    if [ "$SEL_CMD_RC" -eq 124 ]; then
        log_warn "  '$*' did not finish within ${SEL_CMD_TIMEOUT_S}s"
    fi
    if [ -z "$SEL_CMD_OUT" ]; then
        log_info "  exit $SEL_CMD_RC, no output"
    else
        log_info "  exit $SEL_CMD_RC, output:"
        printf '%s\n' "$SEL_CMD_OUT" | while IFS= read -r srl_line; do
            log_info "  | $srl_line"
        done
    fi
    return "$SEL_CMD_RC"
}

# sel_getenforce_parse TEXT: print the mode the first line of TEXT names,
# lowercased, or nothing. Shell builtins only (no fork), so the loops can call
# it cheaply.
sel_getenforce_parse() {
    sgp_nl='
'
    sgp_m=${1%%"$sgp_nl"*}
    sgp_m=${sgp_m%"${sgp_m##*[![:space:]]}"}
    sgp_m=${sgp_m#"${sgp_m%%[![:space:]]*}"}
    case "$sgp_m" in
        [Ee][Nn][Ff][Oo][Rr][Cc][Ii][Nn][Gg]) echo enforcing ;;
        [Pp][Ee][Rr][Mm][Ii][Ss][Ss][Ii][Vv][Ee]) echo permissive ;;
        [Dd][Ii][Ss][Aa][Bb][Ll][Ee][Dd]) echo disabled ;;
    esac
    return 0
}

# sel_getenforce_read: run getenforce once, quiet and unbounded, for the
# repeated reads of the concurrency and stability loops (their callers print
# the command once before the loop, after the bounded run of
# sel_require_getenforce). Sets SEL_GE_OUT (stdout and stderr), SEL_GE_RC (127
# when getenforce is not in PATH) and SEL_GE_MODE (the parsed mode, empty when
# the output names none).
sel_getenforce_read() {
    SEL_GE_OUT=""
    SEL_GE_MODE=""
    SEL_GE_RC=127
    command -v getenforce >/dev/null 2>&1 || return 0
    SEL_GE_RC=0
    SEL_GE_OUT=$(getenforce 2>&1) || SEL_GE_RC=$?
    SEL_GE_MODE=$(sel_getenforce_parse "$SEL_GE_OUT")
    return 0
}

# sel_getenforce_read_desc: describe the last sel_getenforce_read for a FAIL
# reason: exit status and raw output.
sel_getenforce_read_desc() {
    if [ "$SEL_GE_RC" = 127 ] && [ -z "$SEL_GE_OUT" ]; then
        echo "getenforce not found in PATH"
    else
        printf "getenforce exit %s, output '%s'\n" "$SEL_GE_RC" "$(printf '%s' "$SEL_GE_OUT" | tr '\n' ' ')"
    fi
}

# sel_getenforce_mode: print disabled|permissive|enforcing, or nothing when
# getenforce is absent, fails or prints something unknown. Used only as the
# last fallback of sel_detect_mode.
sel_getenforce_mode() {
    sel_getenforce_read
    [ "$SEL_GE_RC" -eq 0 ] || return 0
    printf '%s\n' "$SEL_GE_MODE"
}

# sel_getenforce_logged: run getenforce once through sel_run_logged. Sets
# SEL_GETENFORCE (the parsed mode, empty when absent or unparsable),
# SEL_GETENFORCE_RAW (what it printed) and SEL_GETENFORCE_RC (127 when it is
# not in PATH).
sel_getenforce_logged() {
    SEL_GETENFORCE=""
    SEL_GETENFORCE_RAW=""
    SEL_GETENFORCE_RC=127
    if ! command -v getenforce >/dev/null 2>&1; then
        log_info "getenforce: not found in PATH"
        return 0
    fi
    sel_run_logged getenforce
    SEL_GETENFORCE_RAW=$SEL_CMD_OUT
    SEL_GETENFORCE_RC=$SEL_CMD_RC
    SEL_GETENFORCE=$(sel_getenforce_parse "$SEL_CMD_OUT")
    return 0
}

# sel_getenforce_desc: describe the last sel_getenforce_logged run for a
# FAIL reason.
sel_getenforce_desc() {
    if [ "$SEL_GETENFORCE_RC" = 127 ] && [ -z "$SEL_GETENFORCE_RAW" ]; then
        echo "getenforce not found in PATH"
    else
        printf "getenforce exit %s, output '%s'\n" "$SEL_GETENFORCE_RC" "$(printf '%s' "$SEL_GETENFORCE_RAW" | tr '\n' ' ')"
    fi
}

# sel_require_getenforce MODE: for the suites that compare getenforce with the
# kernel state in a loop. Uses the bounded getenforce run sel_log_evidence made
# (through sel_require_enabled); FAILs the suite when getenforce is not in PATH,
# exits non-zero or does not report MODE.
sel_require_getenforce() {
    if [ "$SEL_GETENFORCE_RC" = 127 ] && [ -z "$SEL_GETENFORCE_RAW" ]; then
        test_result_finish FAIL "getenforce not found on an image with SELinux $1 (libselinux-bin / libselinux-utils ships it)"
    fi
    if [ "$SEL_GETENFORCE_RC" != 0 ] || [ "$SEL_GETENFORCE" != "$1" ]; then
        test_result_finish FAIL "getenforce does not report the kernel state $1 ($(sel_getenforce_desc))"
    fi
    return 0
}

# sel_policyload: print the kernel's policy change sequence (the policyload
# field of struct selinux_kernel_status in /sys/fs/selinux/status: version,
# sequence, enforcing, policyload, deny_unknown, 32-bit each), or nothing when
# the file is unreadable. It grows at every policy load or boolean commit, and
# stays 0 until the first change after the status page was created (the first
# open of the file), so 0 with a policy loaded is normal.
# https://github.com/torvalds/linux/blob/master/security/selinux/include/security.h
# https://github.com/torvalds/linux/blob/master/security/selinux/status.c
sel_policyload() {
    [ -r "$SEL_ROOT/sys/fs/selinux/status" ] || return 0
    od -An -tu4 -j12 -N4 "$SEL_ROOT/sys/fs/selinux/status" 2>/dev/null | tr -d ' \n'
    echo
}

# sel_etc_value KEY: print the value of KEY= in /etc/selinux/config, lowercased
# for SELINUX, as is for the others.
sel_etc_value() {
    [ -r "$SEL_ROOT/etc/selinux/config" ] || return 0
    sev_val=$(grep -E "^[[:space:]]*$1=" "$SEL_ROOT/etc/selinux/config" | tail -n 1 | cut -d= -f2 | tr -d ' \r"')
    if [ "$1" = SELINUX ]; then
        sev_val=$(printf '%s' "$sev_val" | tr '[:upper:]' '[:lower:]')
    fi
    printf '%s\n' "$sev_val"
}

# sel_lsm_list: print the active LSM list, empty when unreadable.
sel_lsm_list() {
    [ -r "$SEL_ROOT/sys/kernel/security/lsm" ] || return 0
    cat "$SEL_ROOT/sys/kernel/security/lsm" 2>/dev/null
}

# sel_lsm_excludes_selinux LIST: true when a non-empty LSM list lacks selinux.
sel_lsm_excludes_selinux() {
    [ -n "$1" ] || return 1
    case ",$1," in
        *,selinux,*) return 1 ;;
    esac
    return 0
}

# sel_policy_loaded: true when selinuxfs shows a loaded policy. The kernel
# creates the class/ entries when a policy is loaded (security/selinux/
# selinuxfs.c sel_make_policy_nodes), so an empty class/ means no policy.
sel_policy_loaded() {
    for spl_c in "$SEL_ROOT/sys/fs/selinux/class"/*; do
        [ -e "$spl_c" ] && return 0
    done
    return 1
}

# sel_policy_store: print the newest policy.N file of the SELINUXTYPE store in
# /etc/selinux/config, empty when there is none.
sel_policy_store() {
    sps_type=$(sel_etc_value SELINUXTYPE)
    [ -n "$sps_type" ] || return 0
    sps_best=""
    for sps_f in "$SEL_ROOT/etc/selinux/$sps_type/policy"/policy.*; do
        [ -f "$sps_f" ] && sps_best=$sps_f
    done
    printf '%s\n' "$sps_best"
}

# sel_any_policy_store: print the first installed policy.N file under
# /etc/selinux/*/policy, empty when none (packaging evidence when the config
# file is missing).
sel_any_policy_store() {
    for sap_f in "$SEL_ROOT"/etc/selinux/*/policy/policy.*; do
        if [ -f "$sap_f" ]; then
            printf '%s\n' "$sap_f"
            return 0
        fi
    done
    return 0
}

# sel_detect_mode: set SEL_MODE and SEL_RUNTIME_WHY to the running state.
#   enforcing / permissive: selinuxfs mounted and a policy loaded;
#   nopolicy: selinuxfs mounted but no policy loaded (SELinux does nothing);
#   unmounted: the kernel runs SELinux but selinuxfs is not mounted;
#   disabled: the kernel does not run SELinux;
#   unknown: no readable evidence.
# Order: selinuxfs enforce file (the kernel's own state), the LSM list,
# /proc/filesystems (selinuxfs registers only when SELinux is enabled at
# boot), then getenforce.
sel_detect_mode() {
    SEL_MODE=unknown
    SEL_RUNTIME_WHY=""
    srm_enf="$SEL_ROOT/sys/fs/selinux/enforce"
    if [ -r "$srm_enf" ]; then
        srm_v=""
        { read -r srm_v <"$srm_enf"; } 2>/dev/null
        case "$srm_v" in
            1|0)
                if ! sel_policy_loaded; then
                    SEL_RUNTIME_WHY="selinuxfs enforce=$srm_v but no policy is loaded (/sys/fs/selinux/class is empty)"
                    SEL_MODE=nopolicy
                elif [ "$srm_v" = 1 ]; then
                    SEL_RUNTIME_WHY="selinuxfs enforce=1, policy loaded"
                    SEL_MODE=enforcing
                else
                    SEL_RUNTIME_WHY="selinuxfs enforce=0, policy loaded"
                    SEL_MODE=permissive
                fi
                return 0
                ;;
        esac
        SEL_RUNTIME_WHY="selinuxfs enforce has unexpected value '$srm_v'"
        return 0
    fi
    srm_lsm=$(sel_lsm_list)
    if [ -n "$srm_lsm" ]; then
        if sel_lsm_excludes_selinux "$srm_lsm"; then
            SEL_RUNTIME_WHY="lsm list '$srm_lsm' has no selinux"
            SEL_MODE=disabled
        else
            SEL_RUNTIME_WHY="lsm list '$srm_lsm' has selinux but $srm_enf is not readable"
            SEL_MODE=unmounted
        fi
        return 0
    fi
    if [ -r "$SEL_ROOT/proc/filesystems" ]; then
        if grep -qw selinuxfs "$SEL_ROOT/proc/filesystems"; then
            SEL_RUNTIME_WHY="selinuxfs registered in /proc/filesystems but not mounted"
            SEL_MODE=unmounted
        else
            SEL_RUNTIME_WHY="selinuxfs not registered in /proc/filesystems"
            SEL_MODE=disabled
        fi
        return 0
    fi
    srm_g=$(sel_getenforce_mode)
    if [ -n "$srm_g" ]; then
        SEL_RUNTIME_WHY="getenforce reports $srm_g"
        SEL_MODE=$srm_g
        return 0
    fi
    SEL_RUNTIME_WHY="no readable selinuxfs, lsm list, /proc/filesystems or getenforce"
}

# sel_runtime_mode: print the running mode (see sel_detect_mode).
sel_runtime_mode() {
    sel_detect_mode
    echo "$SEL_MODE"
}

# sel_mode_active MODE: true for enforcing|permissive (a policy is in force).
sel_mode_active() {
    case "$1" in
        enforcing|permissive) return 0 ;;
    esac
    return 1
}

# sel_selinuxfs_state: print how selinuxfs looks (mounted, registered, absent).
sel_selinuxfs_state() {
    if [ -r "$SEL_ROOT/sys/fs/selinux/enforce" ]; then
        echo "mounted"
    elif [ -r "$SEL_ROOT/proc/filesystems" ] && grep -qw selinuxfs "$SEL_ROOT/proc/filesystems"; then
        echo "registered, not mounted"
    elif [ -r "$SEL_ROOT/proc/filesystems" ]; then
        echo "absent from /proc/filesystems"
    else
        echo "unknown (/proc/filesystems unreadable)"
    fi
}

# sel_absent_evidence: print one line with the evidence that the image does
# not enable SELinux, ending with the packaging citation.
sel_absent_evidence() {
    if [ -r "$SEL_ROOT/etc/selinux/config" ]; then
        sae_cfg="present without a SELINUX= line"
    else
        sae_cfg="absent"
    fi
    printf "SELinux is not enabled on this image: lsm list '%s', selinuxfs %s, running state %s, /etc/selinux/config %s, no policy store under /etc/selinux, CONFIG_SECURITY_SELINUX=%s. %s\n" \
        "$(sel_lsm_list)" "$(sel_selinuxfs_state)" "$SEL_MODE" "$sae_cfg" \
        "$(sel_kconfig CONFIG_SECURITY_SELINUX)" "$SEL_PACKAGING"
}

# sel_resolve_image: read the running state and the image declaration.
# Sets SEL_MODE, SEL_RUNTIME_WHY (sel_detect_mode) and
#   SEL_IMAGE: enabled (declares enforcing or permissive), disabled (declares
#     SELinux and disables it), invalid (a declaration that is not a mode),
#     undeclared (a policy is loaded but nothing declares the mode),
#     absent (the image does not enable SELinux);
#   SEL_EXPECTED: the declared mode (enforcing|permissive|disabled) or empty;
#   SEL_IMAGE_WHY: the deciding evidence.
# Rules: /etc/selinux/config SELINUX= is the declaration libselinux
# selinux_init_load_policy applies at boot; enforcing=0|1 on the command line
# takes precedence over it there; selinux=0 disables SELinux only on a kernel
# built with CONFIG_SECURITY_SELINUX_BOOTPARAM (security/selinux/hooks.c
# selinux_enabled_setup); an lsm= list without selinux leaves SELinux out
# (security/security.c).
sel_resolve_image() {
    sel_detect_mode
    sri_etc=$(sel_etc_value SELINUX)
    sri_cl=$(sel_cmdline_value selinux)
    sri_enf=$(sel_cmdline_value enforcing)
    sri_lsm=$(sel_cmdline_value lsm)
    sri_cfg=$(sel_kconfig CONFIG_SECURITY_SELINUX)
    sri_boot=$(sel_kconfig CONFIG_SECURITY_SELINUX_BOOTPARAM)
    SEL_IMAGE=absent
    SEL_EXPECTED=""
    SEL_IMAGE_WHY=""
    if [ "$sri_cl" = 0 ] && [ "$sri_cfg" = y ] && [ "$sri_boot" = y ]; then
        SEL_IMAGE=disabled
        SEL_EXPECTED=disabled
        SEL_IMAGE_WHY="kernel command line selinux=0 on a kernel with CONFIG_SECURITY_SELINUX=y and CONFIG_SECURITY_SELINUX_BOOTPARAM=y"
        return 0
    fi
    case "$sri_etc" in
        disabled)
            SEL_IMAGE=disabled
            SEL_EXPECTED=disabled
            SEL_IMAGE_WHY="/etc/selinux/config SELINUX=disabled"
            return 0
            ;;
        enforcing|permissive)
            if [ "$sri_cfg" = y ] && sel_lsm_excludes_selinux "$sri_lsm"; then
                SEL_IMAGE=disabled
                SEL_EXPECTED=disabled
                SEL_IMAGE_WHY="/etc/selinux/config SELINUX=$sri_etc but the kernel command line lsm=$sri_lsm leaves SELinux out"
                return 0
            fi
            SEL_IMAGE=enabled
            SEL_EXPECTED=$sri_etc
            SEL_IMAGE_WHY="/etc/selinux/config SELINUX=$sri_etc"
            case "$sri_enf" in
                0)
                    SEL_EXPECTED=permissive
                    SEL_IMAGE_WHY="$SEL_IMAGE_WHY, overridden by kernel command line enforcing=0"
                    ;;
                1)
                    SEL_EXPECTED=enforcing
                    SEL_IMAGE_WHY="$SEL_IMAGE_WHY, overridden by kernel command line enforcing=1"
                    ;;
            esac
            return 0
            ;;
        "")
            ;;
        *)
            SEL_IMAGE=invalid
            SEL_IMAGE_WHY="/etc/selinux/config SELINUX='$sri_etc' is not disabled, permissive or enforcing"
            return 0
            ;;
    esac
    sri_store=$(sel_any_policy_store)
    if sel_mode_active "$SEL_MODE" || [ -n "$sri_store" ]; then
        SEL_IMAGE=undeclared
        SEL_IMAGE_WHY="running state $SEL_MODE, policy store '${sri_store:-none}', but /etc/selinux/config declares no SELINUX= mode"
        return 0
    fi
    SEL_IMAGE_WHY=$(sel_absent_evidence)
}

# sel_log_evidence: print every evidence source and its value on stdout.
sel_log_evidence() {
    log_info "SELinux evidence (root='${SEL_ROOT:-/}')"
    log_info "  cmdline selinux='$(sel_cmdline_value selinux)' enforcing='$(sel_cmdline_value enforcing)' lsm='$(sel_cmdline_value lsm)'"
    log_info "  CONFIG_SECURITY_SELINUX=$(sel_kconfig CONFIG_SECURITY_SELINUX) BOOTPARAM=$(sel_kconfig CONFIG_SECURITY_SELINUX_BOOTPARAM) DEVELOP=$(sel_kconfig CONFIG_SECURITY_SELINUX_DEVELOP)"
    if [ -r "$SEL_ROOT/sys/kernel/security/lsm" ]; then
        log_info "  lsm list: $(sel_lsm_list)"
    else
        log_info "  lsm list: unreadable"
    fi
    log_info "  selinuxfs: $(sel_selinuxfs_state)"
    if [ -r "$SEL_ROOT/sys/fs/selinux/enforce" ]; then
        log_info "  /sys/fs/selinux/enforce: $(cat "$SEL_ROOT/sys/fs/selinux/enforce" 2>/dev/null)"
        log_info "  /sys/fs/selinux/policyvers (kernel maximum policy version): $(cat "$SEL_ROOT/sys/fs/selinux/policyvers" 2>/dev/null)"
        log_info "  policy change sequence (/sys/fs/selinux/status policyload; grows at every policy load or boolean commit, 0 until the first change after the status page was created): $(sel_policyload)"
        if sel_policy_loaded; then
            log_info "  policy loaded: yes (/sys/fs/selinux/class populated)"
        else
            log_info "  policy loaded: no (/sys/fs/selinux/class empty)"
        fi
    fi
    if [ -r "$SEL_ROOT/proc/mounts" ]; then
        log_info "  selinuxfs mounts: $(grep -c selinuxfs "$SEL_ROOT/proc/mounts")"
    fi
    sel_getenforce_logged
    log_info "  getenforce: '$SEL_GETENFORCE' ($(sel_getenforce_desc))"
    if [ -r "$SEL_ROOT/etc/selinux/config" ]; then
        log_info "  /etc/selinux/config SELINUX='$(sel_etc_value SELINUX)' SELINUXTYPE='$(sel_etc_value SELINUXTYPE)'"
    else
        log_info "  /etc/selinux/config: absent"
    fi
    log_info "  policy store: '$(sel_any_policy_store)'"
}

# sel_kernel_log_provider: print the kernel log reader get_kernel_log
# (functestlib.sh) would use: journalctl, dmesg, kern.log, or none.
sel_kernel_log_provider() {
    if command -v journalctl >/dev/null 2>&1; then
        echo journalctl
    elif command -v dmesg >/dev/null 2>&1; then
        echo dmesg
    elif [ -r /var/log/kern.log ]; then
        echo kern.log
    else
        echo none
    fi
}

# Bound on the AVC lines printed by one scan.
SEL_AVC_PRINT_MAX=50

# sel_avc_scan SKIP: informational scan of the kernel log for SELinux AVC
# records. Prints the source, the pattern, the lines read, each counted line
# after the first SKIP matches (the lines new since an earlier scan that
# counted SKIP; at most SEL_AVC_PRINT_MAX), and a summary. Nothing is treated
# as benign and no verdict is taken from it. Sets SEL_AVC_COUNT to the
# number of matching lines, or n/a when no kernel log could be read.
sel_avc_scan() {
    sas_skip=${1:-0}
    case "$sas_skip" in
        ''|*[!0-9]*) sas_skip=0 ;;
    esac
    SEL_AVC_COUNT=n/a
    sas_pat='avc: '
    sas_src=$(sel_kernel_log_provider)
    log_info "AVC scan (informational, no verdict): source=$sas_src pattern='$sas_pat' benign rules=none skip_first=$sas_skip print_max=$SEL_AVC_PRINT_MAX"
    sas_f=$(sel_scratch sel_kernel_log.txt)
    sas_rc=0
    case "$sas_src" in
        journalctl) sel_run_bounded "$sas_f" journalctl -k -b --no-pager || sas_rc=$? ;;
        dmesg) sel_run_bounded "$sas_f" dmesg || sas_rc=$? ;;
        kern.log) sel_run_bounded "$sas_f" cat /var/log/kern.log || sas_rc=$? ;;
        *)
            log_info "AVC scan: no kernel log source (journalctl, dmesg, /var/log/kern.log); summary: collected=n/a benign=0 counted=n/a"
            return 0
            ;;
    esac
    sas_read=$(wc -l <"$sas_f" 2>/dev/null | tr -d ' ')
    if [ "$sas_rc" -ne 0 ] || [ "${sas_read:-0}" -eq 0 ]; then
        log_info "AVC scan: $sas_src exit $sas_rc, ${sas_read:-0} lines: $(head -n 3 "$sas_f" 2>/dev/null | tr '\n' ' '); summary: collected=n/a benign=0 counted=n/a"
        rm -f "$sas_f"
        return 0
    fi
    SEL_AVC_COUNT=$(grep -c -- "$sas_pat" "$sas_f")
    sas_new=$((SEL_AVC_COUNT - sas_skip))
    [ "$sas_new" -ge 0 ] || sas_new=$SEL_AVC_COUNT
    if [ "$sas_new" -lt "$SEL_AVC_COUNT" ]; then
        sas_from=$((sas_skip + 1))
    else
        sas_from=1
    fi
    grep -- "$sas_pat" "$sas_f" | sed -n "${sas_from},\$p" |
        head -n "$SEL_AVC_PRINT_MAX" | while IFS= read -r sas_line; do
            log_info "AVC counted (rule: line contains '$sas_pat'): $sas_line"
        done
    if [ "$sas_new" -gt "$SEL_AVC_PRINT_MAX" ]; then
        log_info "AVC scan: $((sas_new - SEL_AVC_PRINT_MAX)) more counted lines not printed"
    fi
    log_info "AVC scan summary: source=$sas_src lines_read=$sas_read collected=$SEL_AVC_COUNT benign=0 counted=$SEL_AVC_COUNT reported=$sas_new (after the first $((sas_from - 1)))"
    rm -f "$sas_f"
    return 0
}

# sel_expected_mode_valid VALUE: 0 for auto or a mode (CLI validation).
sel_expected_mode_valid() {
    [ "$1" = auto ] && return 0
    sel_valid_mode "$1"
}

# sel_log_image CLI_EXPECTED: print the image declaration and expected mode.
sel_log_image() {
    log_info "Running state: $SEL_MODE ($SEL_RUNTIME_WHY)"
    log_info "Image declaration: $SEL_IMAGE (${SEL_IMAGE_WHY}); declared mode '${SEL_EXPECTED}'; --expected-mode $1"
}

# sel_require_enabled CLI_EXPECTED: gate for the suites that measure a
# running SELinux (userspace, concurrency, stability, KPI). Resolves the image
# and finishes the test when there is nothing to measure:
#   absent: SKIP with the evidence (FAIL when --expected-mode names an active
#     mode, the caller asserted SELinux);
#   disabled: SKIP, the image declares SELinux off (Mode_Validation and
#     Config_Consistency check that declaration);
#   invalid: FAIL;
#   enabled/undeclared but not running with a policy, or not in the expected
#     mode: FAIL.
# On return SEL_EXPECTED is the mode the suite measures.
sel_require_enabled() {
    sre_cli="$1"
    sel_resolve_image
    sel_log_evidence
    sel_log_image "$sre_cli"
    case "$SEL_IMAGE" in
        absent)
            if sel_mode_active "$sre_cli"; then
                test_result_finish FAIL "--expected-mode $sre_cli but $SEL_IMAGE_WHY"
            fi
            test_result_finish SKIP "$SEL_IMAGE_WHY"
            ;;
        disabled)
            if sel_mode_active "$sre_cli"; then
                test_result_finish FAIL "--expected-mode $sre_cli but the image declares SELinux disabled: $SEL_IMAGE_WHY"
            fi
            if sel_mode_active "$SEL_MODE"; then
                test_result_finish FAIL "The image declares SELinux disabled ($SEL_IMAGE_WHY) but SELinux is $SEL_MODE with a policy loaded ($SEL_RUNTIME_WHY)"
            fi
            test_result_finish SKIP "The image declares SELinux disabled ($SEL_IMAGE_WHY; running state $SEL_MODE): there is no running SELinux to measure. SELinux_Mode_Validation and SELinux_Config_Consistency_Validation check this declaration"
            ;;
        invalid)
            test_result_finish FAIL "$SEL_IMAGE_WHY"
            ;;
        undeclared)
            if ! sel_mode_active "$SEL_MODE"; then
                test_result_finish FAIL "$SEL_IMAGE_WHY ($SEL_RUNTIME_WHY)"
            fi
            log_warn "$SEL_IMAGE_WHY; measuring the running state"
            SEL_EXPECTED=$SEL_MODE
            ;;
    esac
    if [ "$sre_cli" != auto ]; then
        SEL_EXPECTED=$sre_cli
    fi
    if [ "$SEL_EXPECTED" = disabled ]; then
        if sel_mode_active "$SEL_MODE"; then
            test_result_finish FAIL "--expected-mode disabled but SELinux is $SEL_MODE with a policy loaded ($SEL_RUNTIME_WHY)"
        fi
        test_result_finish SKIP "--expected-mode disabled: there is no running SELinux to measure ($SEL_IMAGE_WHY; running state $SEL_MODE)"
    fi
    if ! sel_mode_active "$SEL_MODE"; then
        test_result_finish FAIL "The image declares SELinux $SEL_EXPECTED ($SEL_IMAGE_WHY) but the running state is $SEL_MODE ($SEL_RUNTIME_WHY)"
    fi
    if [ "$SEL_MODE" != "$SEL_EXPECTED" ]; then
        test_result_finish FAIL "Expected SELinux mode $SEL_EXPECTED ($SEL_IMAGE_WHY) but the running mode is $SEL_MODE ($SEL_RUNTIME_WHY)"
    fi
    return 0
}

# sel_check_mode CLI_EXPECTED: the running mode equals the mode the image
# declares (or --expected-mode), and getenforce agrees. Records results.
sel_check_mode() {
    scm_cli="$1"
    sel_resolve_image
    sel_log_evidence
    sel_log_image "$scm_cli"
    case "$SEL_IMAGE" in
        absent)
            if sel_mode_active "$scm_cli"; then
                test_result_record FAIL "--expected-mode $scm_cli but $SEL_IMAGE_WHY"
            else
                test_result_record SKIP "$SEL_IMAGE_WHY"
            fi
            return 0
            ;;
        invalid)
            test_result_record FAIL "$SEL_IMAGE_WHY"
            return 0
            ;;
        undeclared)
            if [ "$scm_cli" = auto ]; then
                test_result_record FAIL "The expected mode cannot be resolved: $SEL_IMAGE_WHY"
                return 0
            fi
            ;;
    esac
    scm_exp=$SEL_EXPECTED
    scm_src="image: $SEL_IMAGE_WHY"
    if [ "$scm_cli" != auto ]; then
        scm_exp=$scm_cli
        scm_src="--expected-mode $scm_cli; $scm_src"
    fi
    log_info "Expected mode: $scm_exp ($scm_src)"
    # An image declaring nothing returned SKIP above; disabled here is the
    # declared state: SELINUX=disabled or selinux=0 with BOOTPARAM, https://man7.org/linux/man-pages/man5/selinux_config.5.html
    if [ "$scm_exp" = disabled ]; then
        case "$SEL_MODE" in
            disabled|nopolicy|unmounted)
                test_result_record PASS "SELinux is off as declared ($scm_src): running state $SEL_MODE ($SEL_RUNTIME_WHY)"
                ;;
            *)
                test_result_record FAIL "Declared disabled ($scm_src) but the running state is $SEL_MODE ($SEL_RUNTIME_WHY)"
                ;;
        esac
    elif [ "$SEL_MODE" = "$scm_exp" ]; then
        test_result_record PASS "Running SELinux mode is $SEL_MODE as declared ($scm_src; $SEL_RUNTIME_WHY)"
    else
        test_result_record FAIL "Expected SELinux mode $scm_exp ($scm_src) but the running state is $SEL_MODE ($SEL_RUNTIME_WHY)"
    fi
    sel_getenforce_logged
    scm_g=$SEL_GETENFORCE
    if [ -z "$scm_g" ]; then
        if sel_mode_active "$SEL_MODE"; then
            test_result_record FAIL "getenforce is absent or unparsable on an image with SELinux $SEL_MODE ($(sel_getenforce_desc); libselinux-bin / libselinux-utils ships it)"
        else
            log_info "getenforce absent or unparsable ($(sel_getenforce_desc)); cross-check not applicable with SELinux off"
        fi
    elif sel_mode_active "$SEL_MODE"; then
        if [ "$scm_g" = "$SEL_MODE" ]; then
            test_result_record PASS "getenforce ($scm_g) agrees with the kernel state ($SEL_MODE)"
        else
            test_result_record FAIL "getenforce reports $scm_g ($(sel_getenforce_desc)) but the kernel state is $SEL_MODE ($SEL_RUNTIME_WHY)"
        fi
    elif [ "$SEL_MODE" = disabled ] && [ "$scm_g" != disabled ]; then
        test_result_record FAIL "getenforce reports $scm_g ($(sel_getenforce_desc)) but the kernel does not run SELinux ($SEL_RUNTIME_WHY)"
    else
        # libselinux is_selinux_enabled() is true while selinuxfs is mounted
        # and the config file exists, so getenforce may print Permissive with
        # no policy loaded.
        log_info "getenforce reports $scm_g with running state $SEL_MODE (no policy in force)"
    fi
    sel_avc_scan 0
}

# sel_check_config_consistency: the build config, the kernel command line,
# /etc/selinux/config, the policy store and the running state agree. PASS
# needs at least one evaluated rule; none evaluated is a SKIP.
sel_check_config_consistency() {
    sel_resolve_image
    sel_log_evidence
    sel_log_image auto
    case "$SEL_IMAGE" in
        absent)
            test_result_record SKIP "$SEL_IMAGE_WHY"
            return 0
            ;;
        invalid)
            test_result_record FAIL "$SEL_IMAGE_WHY"
            return 0
            ;;
        undeclared)
            test_result_record FAIL "$SEL_IMAGE_WHY"
            return 0
            ;;
    esac
    scc_cfg=$(sel_kconfig CONFIG_SECURITY_SELINUX)
    scc_boot=$(sel_kconfig CONFIG_SECURITY_SELINUX_BOOTPARAM)
    scc_dev=$(sel_kconfig CONFIG_SECURITY_SELINUX_DEVELOP)
    scc_cl=$(sel_cmdline_value selinux)
    scc_cle=$(sel_cmdline_value enforcing)
    scc_etc=$(sel_etc_value SELINUX)
    scc_type=$(sel_etc_value SELINUXTYPE)
    scc_on=0
    sel_mode_active "$SEL_MODE" && scc_on=1

    # Rule 1: the kernel is built with SELinux for an image that enables it.
    if [ "$SEL_IMAGE" = enabled ]; then
        case "$scc_cfg" in
            y) test_result_record PASS "Rule 1: CONFIG_SECURITY_SELINUX=y for an image declaring $SEL_EXPECTED" ;;
            unknown) log_info "Rule 1 not evaluated: no readable kernel config (/proc/config.gz, /boot/config-$(uname -r))" ;;
            *) test_result_record FAIL "Rule 1: the image declares $SEL_EXPECTED ($SEL_IMAGE_WHY) but the kernel has CONFIG_SECURITY_SELINUX=$scc_cfg" ;;
        esac
    else
        log_info "Rule 1 not evaluated: the image declares SELinux disabled"
    fi

    # Rule 2: selinux= on the command line (honoured only with BOOTPARAM).
    if [ -n "$scc_cl" ] && [ "$scc_cfg" = y ] && [ "$scc_boot" = y ]; then
        if [ "$scc_cl" = 0 ] && [ "$scc_on" -eq 1 ]; then
            test_result_record FAIL "Rule 2: cmdline selinux=0 with BOOTPARAM=y but SELinux is $SEL_MODE ($SEL_RUNTIME_WHY)"
        elif [ "$scc_cl" = 0 ]; then
            test_result_record PASS "Rule 2: cmdline selinux=0 with BOOTPARAM=y and the kernel runs no policy ($SEL_MODE)"
        elif [ "$scc_cl" = 1 ] && [ "$SEL_MODE" = disabled ]; then
            test_result_record FAIL "Rule 2: cmdline selinux=1 with BOOTPARAM=y but the kernel does not run SELinux ($SEL_RUNTIME_WHY)"
        else
            test_result_record PASS "Rule 2: cmdline selinux=$scc_cl matches the running state $SEL_MODE"
        fi
    else
        log_info "Rule 2 not evaluated (selinux='$scc_cl' CONFIG=$scc_cfg BOOTPARAM=$scc_boot)"
    fi

    # Rule 3: /etc/selinux/config SELINUX= versus the running state.
    if [ -z "$scc_etc" ]; then
        log_info "Rule 3 not evaluated: /etc/selinux/config has no SELINUX= line"
    elif [ "$SEL_IMAGE" = disabled ]; then
        if [ "$scc_on" -eq 1 ]; then
            test_result_record FAIL "Rule 3: $SEL_IMAGE_WHY but SELinux is $SEL_MODE ($SEL_RUNTIME_WHY)"
        else
            test_result_record PASS "Rule 3: $SEL_IMAGE_WHY and the kernel runs no policy ($SEL_MODE: $SEL_RUNTIME_WHY)"
        fi
    elif [ "$SEL_MODE" = "$SEL_EXPECTED" ]; then
        test_result_record PASS "Rule 3: $SEL_IMAGE_WHY and the running mode is $SEL_MODE"
    else
        test_result_record FAIL "Rule 3: $SEL_IMAGE_WHY, expected $SEL_EXPECTED, but the running state is $SEL_MODE ($SEL_RUNTIME_WHY)"
    fi

    # Rule 4: the declared policy store is installed and loadable by the kernel.
    if [ "$SEL_IMAGE" = enabled ]; then
        scc_store=$(sel_policy_store)
        scc_pv=$(cat "$SEL_ROOT/sys/fs/selinux/policyvers" 2>/dev/null)
        if [ -z "$scc_type" ]; then
            test_result_record FAIL "Rule 4: /etc/selinux/config has no SELINUXTYPE= for SELINUX=$scc_etc"
        elif [ -z "$scc_store" ]; then
            test_result_record FAIL "Rule 4: SELINUXTYPE=$scc_type but /etc/selinux/$scc_type/policy has no policy.N file"
        else
            scc_ver=${scc_store##*.}
            case "$scc_ver:$scc_pv" in
                *[!0-9:]*|:*|*:)
                    test_result_record PASS "Rule 4: policy store $scc_store installed (kernel policyvers '$scc_pv' not comparable)"
                    ;;
                *)
                    if [ "$scc_ver" -le "$scc_pv" ]; then
                        test_result_record PASS "Rule 4: policy store $scc_store (version $scc_ver) is loadable by the kernel (policyvers $scc_pv)"
                    elif sel_policy_loaded; then
                        # libselinux selinux_mkload_policy (load_policy.c)
                        # downgrades a newer policy to the kernel version.
                        test_result_record PASS "Rule 4: policy store $scc_store (version $scc_ver) is newer than the kernel policyvers $scc_pv; libselinux downgraded it at load and a policy is loaded"
                    else
                        test_result_record FAIL "Rule 4: policy store $scc_store version $scc_ver is newer than the kernel policyvers $scc_pv and no policy is loaded"
                    fi
                    ;;
            esac
        fi
    else
        log_info "Rule 4 not evaluated: the image declares SELinux disabled"
    fi

    # Rule 5: sestatus reads the same config mode as the file.
    if [ -n "$scc_etc" ] && [ "$scc_on" -eq 1 ] && command -v sestatus >/dev/null 2>&1; then
        sel_run_logged sestatus
        scc_ss=$SEL_CMD_OUT
        scc_cm=$(printf '%s\n' "$scc_ss" | sed -n 's/^Mode from config file:[[:space:]]*//p' | head -n 1)
        if [ "$scc_cm" = "$scc_etc" ]; then
            test_result_record PASS "Rule 5: sestatus 'Mode from config file' is $scc_cm, as in /etc/selinux/config"
        else
            test_result_record FAIL "Rule 5: sestatus (exit $SEL_CMD_RC) 'Mode from config file' is '$scc_cm' but /etc/selinux/config SELINUX=$scc_etc"
        fi
    else
        log_info "Rule 5 not evaluated (config SELINUX='$scc_etc', running $SEL_MODE, sestatus '$(command -v sestatus 2>/dev/null)')"
    fi

    if [ -n "$scc_cle" ]; then
        log_info "cmdline enforcing=$scc_cle (CONFIG_SECURITY_SELINUX_DEVELOP=$scc_dev): libselinux applies it over /etc/selinux/config at policy load"
    fi
    if [ $((TEST_RESULT_PASS_COUNT + TEST_RESULT_FAIL_COUNT)) -eq 0 ]; then
        test_result_record SKIP "No consistency rule could be evaluated for the image declaration ($SEL_IMAGE_WHY): CONFIG_SECURITY_SELINUX=$scc_cfg, selinux='$scc_cl', /etc/selinux/config SELINUX='$scc_etc'"
    fi
}

# sel_file_context PATH: set SEL_FILE_CTX to the SELinux context of PATH
# (stat -c %C, then ls -Zd), empty when no tool prints one. Each command is
# printed with its output (sel_run_logged).
sel_file_context() {
    SEL_FILE_CTX=""
    sel_run_logged stat -c %C "$1"
    case "$SEL_CMD_OUT" in
        *:*:*)
            SEL_FILE_CTX=$(printf '%s\n' "$SEL_CMD_OUT" | head -n 1)
            return 0
            ;;
    esac
    sel_run_logged ls -Zd "$1"
    sfc_ctx=$(printf '%s\n' "$SEL_CMD_OUT" | head -n 1 | awk '{print $1}')
    case "$sfc_ctx" in
        *:*:*) SEL_FILE_CTX=$sfc_ctx ;;
    esac
    return 0
}

# sel_ctx_type CONTEXT: print the type field of user:role:type[:level].
sel_ctx_type() {
    printf '%s\n' "$1" | cut -d: -f3
}

# Known files and the types policies assign them, used when matchpathcon is
# absent or prints no context; '|' separates accepted alternatives. refpolicy
# (meta-selinux, Yocto): policy/modules/kernel/files.fc gives /etc and
# /etc/passwd etc_t and /usr/bin bin_t, system/selinuxutil.fc gives
# /etc/selinux/config selinux_config_t. The Fedora/CentOS targeted policy
# labels /etc/passwd passwd_file_t (authlogin.fc).
SEL_KNOWN_LABELS="/etc:etc_t /etc/passwd:etc_t|passwd_file_t /etc/selinux/config:selinux_config_t /usr/bin:bin_t"

# sel_check_labels: each known file carries the type the loaded policy's
# file_contexts assign (matchpathcon), or the reference type.
sel_check_labels() {
    for scl_pair in $SEL_KNOWN_LABELS; do
        scl_path=${scl_pair%%:*}
        scl_ref=${scl_pair#*:}
        if [ ! -e "$SEL_ROOT$scl_path" ]; then
            log_info "label check: $scl_path not present on this image"
            continue
        fi
        sel_file_context "$SEL_ROOT$scl_path"
        scl_ctx=$SEL_FILE_CTX
        scl_want=$scl_ref
        scl_src="reference policy type"
        if command -v matchpathcon >/dev/null 2>&1; then
            sel_run_logged matchpathcon -n "$scl_path"
            scl_mp=$(printf '%s\n' "$SEL_CMD_OUT" | head -n 1 | awk '{print $NF}')
            case "$scl_mp" in
                *:*:*)
                    scl_want=$(sel_ctx_type "$scl_mp")
                    scl_src="matchpathcon -n $scl_path: $scl_mp"
                    ;;
                *)
                    log_info "matchpathcon -n $scl_path gave no context (exit $SEL_CMD_RC); using the reference policy type $scl_ref"
                    ;;
            esac
        else
            log_info "matchpathcon not in PATH; using the reference policy type $scl_ref for $scl_path"
        fi
        if [ -z "$scl_ctx" ]; then
            test_result_record FAIL "label of $scl_path unreadable (stat -c %C and ls -Zd print no context; coreutils with SELinux ships in packagegroup-core-selinux)"
            continue
        fi
        scl_type=$(sel_ctx_type "$scl_ctx")
        case "$scl_type" in
            unlabeled_t|file_t)
                test_result_record FAIL "$scl_path is not labeled ($scl_ctx), expected $scl_want ($scl_src)"
                continue
                ;;
        esac
        case "|$scl_want|" in
            *"|$scl_type|"*)
                test_result_record PASS "$scl_path labeled $scl_ctx ($scl_src)"
                ;;
            *)
                test_result_record FAIL "$scl_path labeled $scl_ctx, expected type $scl_want ($scl_src)"
                ;;
        esac
    done
}

# sel_check_userspace: libselinux, tools, sestatus, the loaded policy, the
# shell's own context and file labels on a running SELinux. Call after
# sel_require_enabled; SEL_EXPECTED is the mode to see.
sel_check_userspace() {
    scu_exp=$SEL_EXPECTED
    scu_lib=""
    for scu_d in /usr/lib /usr/lib64 /lib /lib64 /usr/lib/aarch64-linux-gnu /lib/aarch64-linux-gnu; do
        for scu_f in "$SEL_ROOT$scu_d"/libselinux.so*; do
            if [ -e "$scu_f" ]; then
                scu_lib="$scu_f"
                break 2
            fi
        done
    done
    if [ -n "$scu_lib" ]; then
        test_result_record PASS "libselinux present: $scu_lib"
    else
        test_result_record FAIL "libselinux.so* not found in /usr/lib, /usr/lib64, /lib or /lib64"
    fi
    for scu_t in getenforce sestatus setenforce; do
        if command -v "$scu_t" >/dev/null 2>&1; then
            test_result_record PASS "$scu_t present: $(command -v "$scu_t")"
        else
            test_result_record FAIL "$scu_t not found in PATH (packagegroup-core-selinux and policycoreutils ship it)"
        fi
    done
    if command -v getenforce >/dev/null 2>&1; then
        sel_getenforce_logged
        scu_g=$SEL_GETENFORCE
        if [ -z "$scu_g" ]; then
            test_result_record FAIL "getenforce printed no SELinux mode ($(sel_getenforce_desc)), expected $scu_exp"
        elif [ "$scu_g" = "$scu_exp" ]; then
            test_result_record PASS "getenforce reports $scu_g"
        else
            test_result_record FAIL "getenforce reports '$scu_g' ($(sel_getenforce_desc)), expected $scu_exp"
        fi
    fi
    scu_type=$(sel_etc_value SELINUXTYPE)
    if command -v sestatus >/dev/null 2>&1; then
        sel_run_logged sestatus
        scu_ss=$SEL_CMD_OUT
        scu_st=$(printf '%s\n' "$scu_ss" | sed -n 's/^SELinux status:[[:space:]]*//p' | head -n 1)
        scu_cm=$(printf '%s\n' "$scu_ss" | sed -n 's/^Current mode:[[:space:]]*//p' | head -n 1)
        scu_pn=$(printf '%s\n' "$scu_ss" | sed -n 's/^Loaded policy name:[[:space:]]*//p' | head -n 1)
        if [ "$scu_st" = enabled ]; then
            test_result_record PASS "sestatus: SELinux status enabled"
        else
            test_result_record FAIL "sestatus (exit $SEL_CMD_RC): SELinux status '$scu_st', expected enabled"
        fi
        if [ "$scu_cm" = "$scu_exp" ]; then
            test_result_record PASS "sestatus: Current mode $scu_cm"
        else
            test_result_record FAIL "sestatus: Current mode '$scu_cm', expected $scu_exp"
        fi
        if [ -z "$scu_pn" ] || [ "$scu_pn" = "n/a" ]; then
            test_result_record FAIL "sestatus: no loaded policy name ('$scu_pn')"
        elif [ -n "$scu_type" ] && [ "$scu_pn" != "$scu_type" ]; then
            test_result_record FAIL "sestatus: loaded policy '$scu_pn' differs from SELINUXTYPE=$scu_type"
        else
            test_result_record PASS "sestatus: loaded policy $scu_pn"
        fi
    fi
    scu_pv=$(cat "$SEL_ROOT/sys/fs/selinux/policyvers" 2>/dev/null)
    scu_nc=0
    for scu_c in "$SEL_ROOT/sys/fs/selinux/class"/*; do
        [ -e "$scu_c" ] && scu_nc=$((scu_nc + 1))
    done
    if [ "$scu_nc" -gt 0 ]; then
        test_result_record PASS "kernel policy loaded: $scu_nc classes in /sys/fs/selinux/class, policyvers '$scu_pv'"
    else
        test_result_record FAIL "kernel policy not loaded: /sys/fs/selinux/class is empty"
    fi
    scu_pc=""
    [ -r "$SEL_ROOT/proc/self/attr/current" ] && scu_pc=$(tr -d '\000' <"$SEL_ROOT/proc/self/attr/current" 2>/dev/null)
    case "$scu_pc" in
        kernel|"") test_result_record FAIL "this shell has no SELinux process context ('$scu_pc' in /proc/self/attr/current)" ;;
        *:*:*) test_result_record PASS "this shell runs in context $scu_pc" ;;
        *) test_result_record FAIL "/proc/self/attr/current '$scu_pc' is not a user:role:type context" ;;
    esac
    sel_check_labels
    sel_avc_scan 0
}
