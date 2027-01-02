#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# lib_bootargs.sh: add kernel command-line arguments for one boot from Linux,
# then restore the boot configuration, for suites that need an argument the
# image does not set (maxcpus=N, memtest=N, ...). Source functestlib.sh and
# lib_system.sh first.
#
# LoaderEntryOneShot and GRUB next_entry are consumed by the boot loader, so
# those selections last one boot. The OSTree kargs and the loader.conf
# "default" fallback persist until the first verify phase (or --phase
# restore) undoes them: a target that does not come back to Linux after the
# arm keeps the arguments until a restore or a reflash.
#
# The boot path is detected at run time, never from the distribution name:
#   ostree  /run/ostree-booted: "ostree admin instutil set-kargs --merge
#           --append=ARG" on the default (first) deployment, checked in its
#           generated loader entry, and restored with set-kargs and the
#           entry's previous arguments. "ostree admin kargs edit-in-place" only
#           offers --append-if-missing, applied to every deployment, and has
#           no delete, so it cannot restore.
#   sdboot  systemd-boot (LoaderInfo): a Type #1 entry on
#           the partition of the booted entry that boots the same image (an
#           "efi" line for a UKI, the linux/initrd/devicetree lines of a Type #1
#           entry) with the current command line plus the arguments. It is
#           selected for the next boot with LoaderEntryOneShot (bootctl
#           set-oneshot, else efivarfs). When EFI variables cannot be written,
#           "default" in loader.conf selects it instead and the restore puts
#           the original loader.conf back. systemd-stub uses loader-passed
#           options for a UKI only with Secure Boot off, so a UKI (or an
#           "efi" entry) needs Secure Boot off; a "linux" entry boots the
#           kernel EFI stub, which takes them either way.
#   grub    GRUB (grub.cfg that consumes next_entry): a BLS entry beside the
#           booted one when grub.cfg reads BLS entries (blscfg), else a copy of
#           the booted menuentry in custom.cfg, with the baseline command line
#           plus the arguments, selected for one boot with grub-reboot (or
#           grub2-reboot). blscfg sorts the new entry by its file name, so an
#           empty or numeric saved_entry (an index default) is pinned to the
#           booted entry until the restore. The restore removes the entry or
#           restores custom.cfg, clears a next_entry that is still set and
#           puts saved_entry back.
# Anything else is reported as unsupported, naming what is missing.
#
# bootargs_phase_main runs a phased reset suite on top of this:
#   arm      record the baseline, arm the arguments, mark a reboot pending;
#            publishes <TESTNAME>_Arm.
#   verify   first call (the argument boot): require the arguments on
#            /proc/cmdline, run the suite's check, restore the boot
#            configuration, mark a reboot pending; publishes
#            <TESTNAME>_Args_Boot.
#            second call (the restored boot): require the baseline command
#            line and the restored loader state; publishes <TESTNAME> with the
#            check verdict.
#   trigger  last YAML step: reboot in the background when this boot left a
#            reboot pending.
#   restore  undo an armed configuration (manual cleanup).
# The YAML declares testkit: {reboot: {mode: warm, cycles: <param = 2>}}, so
# the PR controller builds arm, boot, verify, boot, verify.
# Every command and the loader state before and after each change is printed.

: "${BOOTARGS_ENTRY_ID:=testkit-bootargs.conf}"
: "${BOOTARGS_CMD_TIMEOUT:=60}"
: "${BOOTARGS_OSTREE_ENTRIES:=/boot/loader/entries}"
: "${BOOTARGS_BLS_ENTRIES:=/boot/loader/entries}"
BOOTARGS_WORK=""
BOOTARGS_STATE=""

# bootargs_init <state-dir>
# Create the persistent state directory and its work subdirectory.
bootargs_init() {
    BOOTARGS_STATE="$1"
    [ -n "$BOOTARGS_STATE" ] || return 1
    mkdir -p "$BOOTARGS_STATE/work" || return 1
    # The canonical path: the ESP mount point under it must match what the
    # kernel records in /proc/mounts (a relative or symlinked --state-dir).
    BOOTARGS_STATE="$(cd "$BOOTARGS_STATE" && pwd -P)" || return 1
    BOOTARGS_WORK="$BOOTARGS_STATE/work"
    # shellcheck disable=SC2034 # Read by efi_try_remount_rw in lib_system.sh.
    EFI_REMOUNT_LOG="$BOOTARGS_WORK/efivarfs-remount.log"
    bi_mnt="$(df -P "$BOOTARGS_STATE" 2>/dev/null | awk 'NR == 2 { print $NF }')"
    BOOTARGS_STATE_FSTYPE="$(awk -v m="$bi_mnt" '$2 == m { t = $3 } END { print t }' /proc/mounts 2>/dev/null)"
    log_info "[BOOTARGS] state directory $BOOTARGS_STATE on ${bi_mnt:-unknown} (${BOOTARGS_STATE_FSTYPE:-unknown})"
    return 0
}
# bootargs_show <label> <command> [args...]
# Print the command, run it with a bounded timeout and print its output and
# exit status. Returns the command's status.
bootargs_show() {
    bsh_label="$1"
    shift
    bsh_log="$BOOTARGS_WORK/cmd-$bsh_label.log"
    log_info "[BOOTARGS-CMD] $*"
    bsh_rc=0
    run_with_managed_timeout "$BOOTARGS_CMD_TIMEOUT" "$BOOTARGS_WORK" "bootargs-$bsh_label" "$@" \
        >"$bsh_log" 2>&1 || bsh_rc=$?
    log_file_with_label "BOOTARGS-$bsh_label" "$bsh_log" 120
    log_info "[BOOTARGS-CMD] rc=$bsh_rc"
    return "$bsh_rc"
}

# bootargs_show_file <label> <file>
# Print a file with its path, or say that it is absent.
bootargs_show_file() {
    if [ -f "$2" ]; then
        log_info "[BOOTARGS-CMD] cat $2"
        log_file_with_label "BOOTARGS-$1" "$2" 120
    else
        log_info "[BOOTARGS-$1] $2: absent"
    fi
}

# bootargs_valid_args <args>
# Accept a non-empty list of plain kernel parameters (no quotes or shell
# metacharacters).
bootargs_valid_args() {
    [ -n "$(printf '%s' "$1" | tr -d ' ')" ] || return 1
    case "$1" in
        *[!A-Za-z0-9._,:=/+\ -]*)
            return 1
            ;;
    esac
    return 0
}

# bootargs_has_token <token> <command-line>
# True when <token> is one of the words of <command-line>.
bootargs_has_token() {
    printf '%s\n' "$2" | awk -v tok="$1" '
        { for (i = 1; i <= NF; i++) if ($i == tok) found = 1 }
        END { exit !found }
    '
}

# bootargs_key_tokens <token> <command-line>
# Print the words of <command-line> with the same parameter name as <token>.
bootargs_key_tokens() {
    printf '%s\n' "$2" | awk -v tok="$1" '
        function key(t) { return index(t, "=") ? substr(t, 1, index(t, "=") - 1) : t }
        { for (i = 1; i <= NF; i++) if (key($i) == key(tok)) printf "%s ", $i }
    ' | sed 's/ $//'
}

# bootargs_plan <args> <command-line>
# Set BOOTARGS_ADD to the tokens of <args> missing from <command-line>.
# Returns 3 with BOOTARGS_WHY set when <command-line> already sets one of the
# parameters to another value: the image owns that setting.
bootargs_plan() {
    BOOTARGS_ADD=""
    for bp_tok in $1; do
        if bootargs_has_token "$bp_tok" "$2"; then
            log_info "Boot argument $bp_tok is already on the command line"
            continue
        fi
        bp_other="$(bootargs_key_tokens "$bp_tok" "$2")"
        if [ -n "$bp_other" ]; then
            BOOTARGS_WHY="the booted command line already sets '$bp_other' (requested $bp_tok); the image owns this parameter, so it is not overridden"
            return 3
        fi
        BOOTARGS_ADD="${BOOTARGS_ADD:+$BOOTARGS_ADD }$bp_tok"
    done
    return 0
}

# bootargs_compose_options <command-line> <add> <strip-initrd 0|1>
# Print the entry options: the command line without the loader-added
# BOOT_IMAGE= (and initrd= when the entry's initrd lines add it again), then
# the added tokens.
bootargs_compose_options() {
    printf '%s\n' "$1" | awk -v add="$2" -v strip="$3" '
        {
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^BOOT_IMAGE=/) continue
                if (strip == 1 && $i ~ /^initrd=/) continue
                sep = (out == "") ? "" : " "
                out = out sep $i
            }
        }
        END {
            sep = (out == "" || add == "") ? "" : " "
            print out sep add
        }
    '
}

# bootargs_state_get <key>
# Print the last value recorded for <key> in the state file.
bootargs_state_get() {
    [ -r "$BOOTARGS_STATE/bootargs.env" ] || return 0
    sed -n "s/^$1=//p" "$BOOTARGS_STATE/bootargs.env" | tail -n 1
}

# bootargs_state_set <key> <value>
# Record <key>=<value> (newlines folded) and flush it to storage.
bootargs_state_set() {
    bss_value="$(printf '%s' "$2" | tr '\n' ' ')"
    printf '%s=%s\n' "$1" "$bss_value" >>"$BOOTARGS_STATE/bootargs.env" || return 1
    sync
}

# bootargs_efivar <name>
# Print a systemd-boot loader interface variable, or nothing.
bootargs_efivar() {
    efi_read_utf16_variable "${SDBOOT_LOADER_GUID}-$1" 2>/dev/null || true
}

# bootargs_mount_opts <path>
# Print the mount options of the mount point <path>, or nothing.
bootargs_mount_opts() {
    awk -v p="$1" '$2 == p && $3 != "autofs" { o = $4 } END { if (o != "") print o }' /proc/mounts 2>/dev/null
}

# bootargs_ostree_entry
# Print the loader entry of the booted OSTree deployment: the entry under
# /boot/loader/entries whose ostree= names the same deployment as the one on
# /proc/cmdline. The /ostree/boot.N/ prefix is ignored, because every kargs
# change writes a new boot version.
bootargs_ostree_entry() {
    boe_ref="$(kernel_cmdline_param ostree 2>/dev/null)" || return 1
    [ -n "$boe_ref" ] || return 1
    for boe_file in "$BOOTARGS_OSTREE_ENTRIES"/*.conf; do
        [ -f "$boe_file" ] || continue
        if awk -v want="$boe_ref" '
            function deployment(v) { sub(/^\/ostree\/boot\.[0-9]+\//, "", v); return v }
            $1 == "options" {
                for (i = 2; i <= NF; i++)
                    if (index($i, "ostree=") == 1 && deployment(substr($i, 8)) == deployment(want)) found = 1
            }
            END { exit !found }
        ' "$boe_file"; then
            printf '%s\n' "$boe_file"
            return 0
        fi
    done
    return 1
}

# bootargs_same_cmdline <a> <b>
# True when two command lines are equal word by word, comparing ostree= by
# deployment (without its /ostree/boot.N/ prefix).
bootargs_same_cmdline() {
    printf '%s\n%s\n' "$1" "$2" | awk '
        {
            out = ""
            for (i = 1; i <= NF; i++) {
                w = $i
                if (index(w, "ostree=") == 1) sub(/^ostree=\/ostree\/boot\.[0-9]+\//, "ostree=", w)
                sep = (out == "") ? "" : " "
                out = out sep w
            }
            line[NR] = out
        }
        END { exit !(NR == 2 && line[1] == line[2]) }
    '
}

# bootargs_entry_options <entry-file>
# Print the options of a Type #1 loader entry.
bootargs_entry_options() {
    awk '
        $1 == "options" {
            sub(/^[[:space:]]*options[[:space:]]+/, "")
            sep = (o == "") ? "" : " "
            o = o sep $0
        }
        END { print o }
    ' "$1"
}

# bootargs_print_loader_state <label>
# Print the command line and the loader state: OSTree status and entries,
# the systemd-boot variables, bootctl status, the ESP entries and loader.conf.
bootargs_print_loader_state() {
    log_info "===== Loader state ($1) ====="
    log_info "[BOOTARGS-STATE] /proc/cmdline: $(cat /proc/cmdline 2>/dev/null)"
    log_info "[BOOTARGS-STATE] boot_id=$(system_boot_id || echo unknown)"
    if [ -e /run/ostree-booted ] && command -v ostree >/dev/null 2>&1; then
        bootargs_show "ostree-status-$1" ostree admin status || true
        for bpls_file in "$BOOTARGS_OSTREE_ENTRIES"/*.conf; do
            [ -f "$bpls_file" ] && bootargs_show_file "ostree-entry" "$bpls_file"
        done
    fi
    if [ -d /sys/firmware/efi ]; then
        log_info "[BOOTARGS-STATE] efivarfs options: $(efi_mount_options)"
        for bpls_var in LoaderInfo LoaderEntrySelected LoaderEntryDefault LoaderEntryPreferred \
            LoaderEntryOneShot LoaderEntrySysFail LoaderDevicePartUUID; do
            log_info "[BOOTARGS-STATE] $bpls_var=$(bootargs_efivar "$bpls_var")"
        done
        log_info "[BOOTARGS-STATE] SecureBoot=$(efi_secure_boot_state 2>/dev/null || echo absent-or-unreadable)"
    else
        log_info "[BOOTARGS-STATE] /sys/firmware/efi absent: not a UEFI boot"
    fi
    if command -v bootctl >/dev/null 2>&1; then
        bootargs_show "bootctl-status-$1" bootctl --no-pager status || true
    fi
    case "$(bootargs_efivar LoaderInfo)" in
        *systemd-boot*)
            # Resolve (and mount) the ESP so its entries are shown before a change.
            [ -n "${SDBOOT_ESP_PATH:-}" ] || bootargs_entry_root esp || true
            ;;
    esac
    if bpls_env="$(bootargs_grub_tool editenv)"; then
        bootargs_show "grubenv-$1" "$bpls_env" - list || true
        for bpls_file in /boot/grub/custom.cfg /boot/grub2/custom.cfg "$BOOTARGS_BLS_ENTRIES/$BOOTARGS_ENTRY_ID"; do
            [ -f "$bpls_file" ] && bootargs_show_file "grub-file" "$bpls_file"
        done
    fi
    if [ -n "${SDBOOT_ESP_PATH:-}" ] && [ -d "$SDBOOT_ESP_PATH" ]; then
        bootargs_show "esp-list-$1" ls -la "$SDBOOT_ESP_PATH/loader/entries" "$SDBOOT_ESP_PATH/EFI/Linux" || true
        bootargs_show_file "loader.conf" "$SDBOOT_ESP_PATH/loader/loader.conf"
        if [ -f "$SDBOOT_ESP_PATH/loader/entries/$BOOTARGS_ENTRY_ID" ]; then
            bootargs_show_file "testkit-entry" "$SDBOOT_ESP_PATH/loader/entries/$BOOTARGS_ENTRY_ID"
        fi
    fi
    log_info "===== End of loader state ($1) ====="
}

# bootargs_ensure_writable <dir>
# Make the file system of <dir> writable, remounting its mount point
# read-write when needed (BOOTARGS_REMOUNTED lists it for
# bootargs_release_writable). Returns 1 when it stays read-only.
bootargs_ensure_writable() {
    bew_probe="$1/.testkit-bootargs-probe"
    if : >"$bew_probe" 2>/dev/null; then
        rm -f "$bew_probe"
        return 0
    fi
    bew_mnt="$(df -P "$1" 2>/dev/null | awk 'NR == 2 { print $NF }')"
    log_info "[BOOTARGS] $1 is not writable (mount point ${bew_mnt:-unknown}, options $(bootargs_mount_opts "$bew_mnt"))"
    [ -n "$bew_mnt" ] || return 1
    if bootargs_show remount-rw mount -o remount,rw "$bew_mnt" && : >"$bew_probe" 2>/dev/null; then
        rm -f "$bew_probe"
        BOOTARGS_REMOUNTED="${BOOTARGS_REMOUNTED:+$BOOTARGS_REMOUNTED }$bew_mnt"
        return 0
    fi
    return 1
}

# bootargs_release_writable
# Put back the read-only mounts that bootargs_ensure_writable remounted.
bootargs_release_writable() {
    [ -n "${BOOTARGS_REMOUNTED:-}" ] || return 0
    sync
    brw_rc=0
    for brw_mnt in $BOOTARGS_REMOUNTED; do
        bootargs_show remount-ro mount -o remount,ro "$brw_mnt" || brw_rc=1
    done
    BOOTARGS_REMOUNTED=""
    return "$brw_rc"
}

# bootargs_entry_root <kind>
# Set BOOTARGS_ENTRY_ROOT to the directory holding the loader entries of
# <kind>: esp (the partition named by LoaderDevicePartUUID, mounted on the
# work directory when it is not mounted) or xbootldr (bootctl
# --print-boot-path). Returns 1 when it is not found.
bootargs_entry_root() {
    BOOTARGS_ENTRY_ROOT=""
    case "$1" in
        esp)
            # An ESP without loader/ is valid (meta-qcom esp-qcom-image only
            # writes loader/loader.conf when a timeout is configured).
            ber_stale=0
            if [ "${SDBOOT_ESP_PATH:-}" = "$BOOTARGS_WORK/esp" ] &&
                ! awk -v p="$SDBOOT_ESP_PATH" '$2 == p { found = 1 } END { exit !found }' /proc/mounts 2>/dev/null; then
                # Our own mount point with nothing mounted on it.
                ber_stale=1
            fi
            if [ -z "${SDBOOT_ESP_PATH:-}" ] || [ ! -d "$SDBOOT_ESP_PATH" ] || [ "$ber_stale" = 1 ]; then
                sdboot_esp_resolve "$BOOTARGS_WORK/esp" || return 1
            fi
            # A mount left on this work directory (an earlier resolve in this
            # run, or an interrupted phase) is released by this run.
            if [ "$SDBOOT_ESP_PATH" = "$BOOTARGS_WORK/esp" ]; then
                # shellcheck disable=SC2034 # Read by sdboot_esp_release (lib_system.sh).
                SDBOOT_ESP_MOUNTED=1
            fi
            BOOTARGS_ENTRY_ROOT="$SDBOOT_ESP_PATH"
            ;;
        xbootldr)
            command -v bootctl >/dev/null 2>&1 || return 1
            BOOTARGS_ENTRY_ROOT="$(bootctl --print-boot-path 2>/dev/null)" || BOOTARGS_ENTRY_ROOT=""
            ;;
        *)
            return 1
            ;;
    esac
    [ -n "$BOOTARGS_ENTRY_ROOT" ] && [ -d "$BOOTARGS_ENTRY_ROOT" ]
}

# bootargs_detect_sdboot
# Check the systemd-boot path. Sets BOOTARGS_SELECTED (booted entry id),
# BOOTARGS_ROOT and BOOTARGS_ROOT_KIND (where it lives) and
# BOOTARGS_SOURCE_KIND (type1 or uki). Returns 1 with BOOTARGS_WHY set.
bootargs_detect_sdboot() {
    if [ ! -d /sys/firmware/efi ]; then
        BOOTARGS_WHY="not a UEFI boot (/sys/firmware/efi is absent), so there is no systemd-boot entry to add"
        return 1
    fi
    bds_info="$(bootargs_efivar LoaderInfo)"
    case "$bds_info" in
        *systemd-boot*)
            ;;
        '')
            BOOTARGS_WHY="no LoaderInfo EFI variable: the boot did not come through systemd-boot (GRUB, U-Boot or a direct EFI stub boot), so a one-shot systemd-boot entry cannot be used"
            return 1
            ;;
        *)
            BOOTARGS_WHY="the boot loader is '$bds_info', not systemd-boot"
            return 1
            ;;
    esac
    bds_sb_file="$(efi_variable_file_path "${EFI_GLOBAL_GUID}-SecureBoot")" || bds_sb_file=""
    if [ -n "$bds_sb_file" ] && [ -e "$bds_sb_file" ]; then
        bds_sb="$(efi_secure_boot_state 2>/dev/null)" || bds_sb=unreadable
    else
        bds_sb=unsupported
    fi
    log_info "[BOOTARGS] LoaderInfo=$bds_info SecureBoot=$bds_sb"
    BOOTARGS_SELECTED="$(bootargs_efivar LoaderEntrySelected)"
    if [ -z "$BOOTARGS_SELECTED" ]; then
        BOOTARGS_WHY="systemd-boot did not publish LoaderEntrySelected, so the booted entry is unknown"
        return 1
    fi
    BOOTARGS_ROOT=""
    for bds_kind in esp xbootldr; do
        bootargs_entry_root "$bds_kind" || continue
        bds_root="$BOOTARGS_ENTRY_ROOT"
        if [ -f "$bds_root/loader/entries/$BOOTARGS_SELECTED" ]; then
            BOOTARGS_SOURCE_KIND=type1
        elif [ -f "$bds_root/EFI/Linux/$BOOTARGS_SELECTED" ]; then
            BOOTARGS_SOURCE_KIND=uki
        else
            continue
        fi
        BOOTARGS_ROOT="$bds_root"
        BOOTARGS_ROOT_KIND="$bds_kind"
        break
    done
    if [ -z "$BOOTARGS_ROOT" ]; then
        BOOTARGS_WHY="the booted entry '$BOOTARGS_SELECTED' is neither loader/entries/$BOOTARGS_SELECTED nor EFI/Linux/$BOOTARGS_SELECTED on the ESP (${SDBOOT_ESP_PATH:-not found}, LoaderDevicePartUUID=$(bootargs_efivar LoaderDevicePartUUID)) or XBOOTLDR"
        return 1
    fi
    log_info "[BOOTARGS] booted entry $BOOTARGS_SELECTED ($BOOTARGS_SOURCE_KIND) on $BOOTARGS_ROOT_KIND $BOOTARGS_ROOT"
    # Under Secure Boot only systemd-stub drops loader-passed options (for a
    # UKI with an embedded command line); a Type #1 "linux" entry boots the
    # kernel EFI stub, which takes them either way.
    bds_stub=0
    if [ "$BOOTARGS_SOURCE_KIND" = uki ] ||
        grep -Eq '^[[:space:]]*(efi|uki)[[:space:]]' "$BOOTARGS_ROOT/loader/entries/$BOOTARGS_SELECTED" 2>/dev/null; then
        bds_stub=1
    fi
    case "$bds_sb" in
        disabled|unsupported)
            ;;
        enabled)
            if [ "$bds_stub" = 1 ]; then
                BOOTARGS_WHY="Secure Boot is enabled (SecureBoot=1): systemd-stub ignores loader entry options for a UKI with an embedded command line, so a one-shot entry cannot add kernel arguments"
                return 1
            fi
            log_info "[BOOTARGS] Secure Boot is enabled; $BOOTARGS_SELECTED boots a kernel through its EFI stub (a linux line), which takes the entry options"
            ;;
        *)
            if [ "$bds_stub" = 1 ]; then
                BOOTARGS_WHY="the SecureBoot EFI variable is unreadable, so it is unknown whether systemd-stub would accept loader entry options"
                return 1
            fi
            ;;
    esac
    if ! bootargs_ensure_writable "$BOOTARGS_ROOT"; then
        BOOTARGS_WHY="the $BOOTARGS_ROOT_KIND at $BOOTARGS_ROOT is read-only and cannot be remounted read-write, so no entry can be written"
        return 1
    fi
    return 0
}

# bootargs_grub_tool <name>
# Print the GRUB tool grub2-<name> or grub-<name> found in PATH.
bootargs_grub_tool() {
    for bgt_cmd in "grub2-$1" "grub-$1"; do
        if command -v "$bgt_cmd" >/dev/null 2>&1; then
            printf '%s\n' "$bgt_cmd"
            return 0
        fi
    done
    return 1
}

# bootargs_grub_menuentry <grub.cfg> <kernel file name>
# Print the first menuentry block (submenus included) whose linux line loads
# <kernel file name>. Returns 1 when there is none.
bootargs_grub_menuentry() {
    awk -v k="$2" '
        function base(v) { sub(/.*\//, "", v); return v }
        !cap && /^[[:space:]]*menuentry[[:space:]].*\{[[:space:]]*$/ { cap = 1; depth = 0; buf = ""; hit = 0 }
        cap {
            buf = buf $0 "\n"
            if (($1 == "linux" || $1 == "linuxefi") && base($2) == k) hit = 1
            if ($0 ~ /\{[[:space:]]*$/) depth++
            if ($0 ~ /^[[:space:]]*\}[[:space:]]*$/) depth--
            if (depth == 0) {
                cap = 0
                if (hit && !found) { printf "%s", buf; found = 1 }
            }
        }
        END { exit !found }
    ' "$1"
}

# bootargs_detect_grub
# Check the GRUB path. Sets BOOTARGS_GRUB_MODE (bls or custom), the
# configuration, tool and source paths. Returns 1 with BOOTARGS_WHY set.
bootargs_detect_grub() {
    BOOTARGS_GRUB_CFG=""
    for bdg_cfg in /boot/grub2/grub.cfg /boot/grub/grub.cfg; do
        if [ -f "$bdg_cfg" ]; then
            BOOTARGS_GRUB_CFG="$bdg_cfg"
            break
        fi
    done
    if [ -z "$BOOTARGS_GRUB_CFG" ]; then
        BOOTARGS_WHY="no GRUB configuration (/boot/grub2/grub.cfg, /boot/grub/grub.cfg)"
        return 1
    fi
    if ! BOOTARGS_GRUB_REBOOT="$(bootargs_grub_tool reboot)" || ! BOOTARGS_GRUB_EDITENV="$(bootargs_grub_tool editenv)"; then
        BOOTARGS_WHY="GRUB boots this image ($BOOTARGS_GRUB_CFG) but grub-reboot/grub2-reboot or grub-editenv/grub2-editenv is not installed"
        return 1
    fi
    if ! grep -q 'next_entry' "$BOOTARGS_GRUB_CFG"; then
        BOOTARGS_WHY="$BOOTARGS_GRUB_CFG does not consume next_entry (no grubenv one-boot selection, for example grubenv on LVM or btrfs)"
        return 1
    fi
    bdg_image="$(kernel_cmdline_param BOOT_IMAGE 2>/dev/null)" || bdg_image=""
    BOOTARGS_GRUB_KERNEL="${bdg_image##*/}"
    if [ -z "$BOOTARGS_GRUB_KERNEL" ]; then
        BOOTARGS_WHY="the command line has no BOOT_IMAGE=, so the GRUB entry that booted is unknown"
        return 1
    fi
    if grep -Eq '^[[:space:]]*blscfg' "$BOOTARGS_GRUB_CFG" && [ -d "$BOOTARGS_BLS_ENTRIES" ]; then
        BOOTARGS_GRUB_MODE=bls
        BOOTARGS_GRUB_SRC=""
        for bdg_file in "$BOOTARGS_BLS_ENTRIES"/*.conf; do
            [ -f "$bdg_file" ] || continue
            [ "${bdg_file##*/}" != "$BOOTARGS_ENTRY_ID" ] || continue
            if awk -v k="$BOOTARGS_GRUB_KERNEL" '
                function base(v) { sub(/.*\//, "", v); return v }
                $1 == "linux" && base($2) == k { found = 1 }
                END { exit !found }
            ' "$bdg_file"; then
                BOOTARGS_GRUB_SRC="$bdg_file"
                break
            fi
        done
        if [ -z "$BOOTARGS_GRUB_SRC" ]; then
            BOOTARGS_WHY="grub.cfg reads BLS entries but no $BOOTARGS_BLS_ENTRIES/*.conf loads $BOOTARGS_GRUB_KERNEL"
            return 1
        fi
        bdg_dir="$BOOTARGS_BLS_ENTRIES"
    elif grep -q 'custom\.cfg' "$BOOTARGS_GRUB_CFG"; then
        BOOTARGS_GRUB_MODE=custom
        if ! bootargs_grub_menuentry "$BOOTARGS_GRUB_CFG" "$BOOTARGS_GRUB_KERNEL" >"$BOOTARGS_WORK/grub-booted.cfg"; then
            BOOTARGS_WHY="no menuentry of $BOOTARGS_GRUB_CFG loads $BOOTARGS_GRUB_KERNEL"
            return 1
        fi
        BOOTARGS_GRUB_SRC="$BOOTARGS_WORK/grub-booted.cfg"
        bdg_dir="${BOOTARGS_GRUB_CFG%/*}"
    else
        BOOTARGS_WHY="$BOOTARGS_GRUB_CFG neither reads BLS entries (blscfg) nor sources custom.cfg, so no entry can be added"
        return 1
    fi
    if ! bootargs_ensure_writable "$bdg_dir"; then
        BOOTARGS_WHY="$bdg_dir is read-only and cannot be remounted read-write, so no GRUB entry can be written"
        return 1
    fi
    log_info "[BOOTARGS] GRUB ($BOOTARGS_GRUB_MODE) $BOOTARGS_GRUB_CFG, booted $BOOTARGS_GRUB_KERNEL from $BOOTARGS_GRUB_SRC"
    return 0
}

# bootargs_grub_next_entry
# Print next_entry from grubenv, or nothing.
bootargs_grub_next_entry() {
    bootargs_grub_env_get next_entry
}

# bootargs_grub_env_get <variable>
# Print <variable> from the GRUB environment block (empty when unset).
bootargs_grub_env_get() {
    bgeg_env="$(bootargs_grub_tool editenv)" || return 0
    "$bgeg_env" - list 2>/dev/null | sed -n "s/^$1=//p"
}

# bootargs_arm_grub
# Write the testkit GRUB entry and select it for one boot with grub-reboot.
bootargs_arm_grub() {
    bag_id="${BOOTARGS_ENTRY_ID%.conf}"
    bag_options="$(bootargs_compose_options "$(cat "$BOOTARGS_STATE/baseline.cmdline")" "$BOOTARGS_ADD" 0)"
    bootargs_show_file grub-booted-entry "$BOOTARGS_GRUB_SRC"
    bootargs_state_set grub_mode "$BOOTARGS_GRUB_MODE"
    bootargs_state_set grub_id "$bag_id"
    if [ "$BOOTARGS_GRUB_MODE" = bls ]; then
        # blscfg sorts entries by file name as name-version-release, so the
        # new entry can come first. With an empty or numeric saved_entry the
        # default is an index, and the new entry would stay the default after
        # next_entry is used: pin saved_entry to the booted entry until the
        # restore.
        bag_saved="$(bootargs_grub_env_get saved_entry)"
        bag_pin=0
        case "$bag_saved" in
            '') bag_pin=1 ;;
            *[!0-9]*) ;;
            *) bag_pin=1 ;;
        esac
        if [ "$bag_pin" = 1 ]; then
            bag_booted="${BOOTARGS_GRUB_SRC##*/}"
            bag_booted="${bag_booted%.conf}"
            bootargs_state_set grub_saved_pinned 1
            bootargs_state_set grub_saved_orig "$bag_saved"
            if ! bootargs_show grubenv-pin-default "$BOOTARGS_GRUB_EDITENV" - set "saved_entry=$bag_booted" ||
                [ "$(bootargs_grub_env_get saved_entry)" != "$bag_booted" ]; then
                BOOTARGS_WHY="saved_entry='${bag_saved}' makes the default an index and pinning it to $bag_booted failed"
                return 1
            fi
        fi
        bag_file="$BOOTARGS_BLS_ENTRIES/$BOOTARGS_ENTRY_ID"
        bootargs_state_set grub_file "$bag_file"
        log_info "[BOOTARGS-CMD] write $bag_file from $BOOTARGS_GRUB_SRC with options: $bag_options"
        if ! {
            printf 'title %s\n' "$bag_id"
            grep -Ev '^[[:space:]]*(title|options|id|version|sort-key)([[:space:]]|$)' "$BOOTARGS_GRUB_SRC"
            printf 'options %s\n' "$bag_options"
        } >"$bag_file.tmp" || ! mv -f "$bag_file.tmp" "$bag_file"; then
            rm -f "$bag_file.tmp"
            BOOTARGS_WHY="writing $bag_file failed"
            return 1
        fi
    else
        bag_file="${BOOTARGS_GRUB_CFG%/*}/custom.cfg"
        bootargs_state_set grub_file "$bag_file"
        if [ -f "$bag_file" ]; then
            cp -p "$bag_file" "$BOOTARGS_STATE/custom.cfg.orig" || {
                BOOTARGS_WHY="cannot save $bag_file to $BOOTARGS_STATE"
                return 1
            }
            bootargs_state_set grub_saved 1
        else
            bootargs_state_set grub_saved 0
        fi
        log_info "[BOOTARGS-CMD] append menuentry $bag_id to $bag_file with options: $bag_options"
        if ! {
            [ -f "$bag_file" ] && cat "$bag_file"
            awk -v id="$bag_id" -v opts="$bag_options" '
                NR == 1 { printf "menuentry \x27%s\x27 --id %s {\n", id, id; next }
                ($1 == "linux" || $1 == "linuxefi") && !done {
                    match($0, /^[[:space:]]*/)
                    printf "%s%s %s %s\n", substr($0, 1, RLENGTH), $1, $2, opts
                    done = 1
                    next
                }
                { print }
            ' "$BOOTARGS_GRUB_SRC"
        } >"$bag_file.tmp" || ! mv -f "$bag_file.tmp" "$bag_file"; then
            rm -f "$bag_file.tmp"
            BOOTARGS_WHY="writing $bag_file failed"
            return 1
        fi
    fi
    sync
    bootargs_show_file grub-testkit-entry "$bag_file"
    if ! bootargs_show grub-reboot "$BOOTARGS_GRUB_REBOOT" "$bag_id" ||
        [ "$(bootargs_grub_next_entry)" != "$bag_id" ]; then
        BOOTARGS_WHY="$BOOTARGS_GRUB_REBOOT $bag_id did not set next_entry=$bag_id (grubenv: $(bootargs_grub_next_entry))"
        return 1
    fi
    bootargs_show grubenv-armed "$BOOTARGS_GRUB_EDITENV" - list || true
    log_info "[BOOTARGS] next boot selected with GRUB next_entry=$bag_id"
    return 0
}

# bootargs_detect
# Pick the boot path: BOOTARGS_METHOD=ostree, sdboot or grub. Returns 1 with
# BOOTARGS_WHY naming what is missing, 3 when another component owns the
# next boot.
bootargs_detect() {
    BOOTARGS_METHOD=""
    BOOTARGS_WHY=""
    bd_ostree_why=""
    if [ -e /run/ostree-booted ]; then
        if command -v ostree >/dev/null 2>&1 &&
            ostree admin instutil set-kargs --help >/dev/null 2>&1; then
            bootargs_show ostree-status ostree admin status || true
            if grep -Eq '\((pending|staged)' "$BOOTARGS_WORK/cmd-ostree-status.log" 2>/dev/null; then
                BOOTARGS_WHY="OSTree has a staged or pending deployment that the next boot selects (ostree admin status above); the update flow owns the next boot"
                return 3
            fi
            BOOTARGS_METHOD=ostree
            return 0
        fi
        bd_ostree_why="OSTree is booted but 'ostree admin instutil set-kargs' is unavailable; "
    fi
    if bootargs_detect_sdboot; then
        BOOTARGS_METHOD=sdboot
        return 0
    fi
    bd_sdboot_why="$BOOTARGS_WHY"
    if bootargs_detect_grub; then
        BOOTARGS_METHOD=grub
        return 0
    fi
    BOOTARGS_WHY="$bd_ostree_why$bd_sdboot_why; GRUB: $BOOTARGS_WHY"
    return 1
}

# bootargs_arm_ostree
# Append BOOTARGS_ADD to the default deployment and check its loader entry.
bootargs_arm_ostree() {
    bao_entry="$(bootargs_ostree_entry)" || {
        BOOTARGS_WHY="no loader entry under $BOOTARGS_OSTREE_ENTRIES names the booted deployment (ostree=$(kernel_cmdline_param ostree 2>/dev/null))"
        return 1
    }
    bootargs_show_file ostree-entry-before "$bao_entry"
    bootargs_state_set ostree_orig "$(bootargs_entry_options "$bao_entry")"
    set --
    for bao_tok in $BOOTARGS_ADD; do
        set -- "$@" "--append=$bao_tok"
    done
    bootargs_state_set ostree_added "$BOOTARGS_ADD"
    if ! bootargs_show ostree-set-kargs ostree admin instutil set-kargs --merge "$@"; then
        BOOTARGS_WHY="ostree admin instutil set-kargs --merge $* failed"
        return 1
    fi
    bao_entry="$(bootargs_ostree_entry)" || {
        BOOTARGS_WHY="after set-kargs no loader entry under $BOOTARGS_OSTREE_ENTRIES names the booted deployment"
        return 1
    }
    bootargs_show_file ostree-entry-armed "$bao_entry"
    bao_opts="$(bootargs_entry_options "$bao_entry")"
    for bao_tok in $BOOTARGS_ADD; do
        if ! bootargs_has_token "$bao_tok" "$bao_opts"; then
            BOOTARGS_WHY="ostree did not write $bao_tok into $bao_entry (options: $bao_opts)"
            return 1
        fi
    done
    log_info "[BOOTARGS] OSTree loader entry $bao_entry now carries $BOOTARGS_ADD"
    return 0
}

# bootargs_arm_sdboot
# Write the testkit entry beside the booted one and select it for one boot.
bootargs_arm_sdboot() {
    bas_strip=0
    if [ "$BOOTARGS_SOURCE_KIND" = type1 ] &&
        grep -Eq '^[[:space:]]*initrd[[:space:]]' "$BOOTARGS_ROOT/loader/entries/$BOOTARGS_SELECTED"; then
        bas_strip=1
    fi
    bas_options="$(bootargs_compose_options "$(cat "$BOOTARGS_STATE/baseline.cmdline")" "$BOOTARGS_ADD" "$bas_strip")"
    if [ "$BOOTARGS_SOURCE_KIND" = type1 ]; then
        bootargs_show_file booted-entry "$BOOTARGS_ROOT/loader/entries/$BOOTARGS_SELECTED"
    fi
    bootargs_state_set sd_root_kind "$BOOTARGS_ROOT_KIND"
    bootargs_state_set sd_entry "$BOOTARGS_ENTRY_ID"
    bootargs_state_set sd_from "$BOOTARGS_SELECTED"
    if [ -d "$BOOTARGS_ROOT/loader" ]; then
        bootargs_state_set sd_loader_dir 1
    else
        bootargs_state_set sd_loader_dir 0
    fi
    log_info "[BOOTARGS-CMD] write $BOOTARGS_ROOT/loader/entries/$BOOTARGS_ENTRY_ID from $BOOTARGS_SELECTED with options: $bas_options"
    bas_rc=0
    sdboot_write_options_entry "$BOOTARGS_ROOT" "$BOOTARGS_ENTRY_ID" "$BOOTARGS_SELECTED" "$bas_options" || bas_rc=$?
    if [ "$bas_rc" -ne 0 ]; then
        BOOTARGS_WHY="writing $BOOTARGS_ROOT/loader/entries/$BOOTARGS_ENTRY_ID failed (rc=$bas_rc)"
        return 1
    fi
    bootargs_show_file testkit-entry "$BOOTARGS_ROOT/loader/entries/$BOOTARGS_ENTRY_ID"
    if command -v bootctl >/dev/null 2>&1; then
        bootargs_show bootctl-list bootctl --no-pager list || true
    fi
    log_info "[BOOTARGS-CMD] bootctl set-oneshot $BOOTARGS_ENTRY_ID (efivarfs LoaderEntryOneShot write as fallback)"
    if sdboot_set_oneshot "$BOOTARGS_ENTRY_ID" "$BOOTARGS_WORK/oneshot.bin" "$BOOTARGS_WORK/oneshot.log"; then
        efi_restore_efivarfs_ro || true
        log_file_with_label "BOOTARGS-set-oneshot" "$BOOTARGS_WORK/oneshot.log" 40
        bootargs_state_set sd_select oneshot
        log_info "[BOOTARGS] next boot selected with LoaderEntryOneShot=$(bootargs_efivar LoaderEntryOneShot)"
        return 0
    fi
    efi_restore_efivarfs_ro || true
    log_file_with_label "BOOTARGS-set-oneshot" "$BOOTARGS_WORK/oneshot.log" 40
    log_warn "[BOOTARGS] LoaderEntryOneShot cannot be written (efivarfs options $(efi_mount_options)), using default in loader.conf for one boot"
    # systemd-boot picks LoaderEntrySysFail (after a failure), then the
    # one-shot, LoaderEntryPreferred, loader.conf preferred, LoaderEntryDefault
    # and loader.conf default; the variables cannot be changed here.
    for bas_var in LoaderEntrySysFail LoaderEntryPreferred LoaderEntryDefault; do
        bas_value="$(bootargs_efivar "$bas_var")"
        if [ -n "$bas_value" ]; then
            BOOTARGS_WHY="EFI variables are not writable and $bas_var=$bas_value takes precedence over default in loader.conf, so the entry cannot be selected"
            return 3
        fi
    done
    bootargs_entry_root esp || {
        BOOTARGS_WHY="the ESP holding loader/loader.conf was not found"
        return 1
    }
    bas_esp="$BOOTARGS_ENTRY_ROOT"
    if [ "$bas_esp" != "$BOOTARGS_ROOT" ] && ! bootargs_ensure_writable "$bas_esp"; then
        BOOTARGS_WHY="EFI variables are not writable and the ESP at $bas_esp is read-only, so the entry cannot be selected"
        return 2
    fi
    bas_conf="$bas_esp/loader/loader.conf"
    bootargs_show_file loader.conf-before "$bas_conf"
    if [ -f "$bas_conf" ]; then
        cp -p "$bas_conf" "$BOOTARGS_STATE/loader.conf.orig" || {
            BOOTARGS_WHY="cannot save $bas_conf to $BOOTARGS_STATE"
            return 1
        }
        bootargs_state_set sd_conf_saved 1
    else
        bootargs_state_set sd_conf_saved 0
    fi
    bootargs_state_set sd_select loaderconf
    if ! {
        if [ -f "$bas_conf" ]; then
            grep -Ev '^[[:space:]]*(default|preferred)([[:space:]]|$)' "$bas_conf" || true
        fi
        printf 'default %s\n' "$BOOTARGS_ENTRY_ID"
    } >"$bas_conf.tmp" || ! mv -f "$bas_conf.tmp" "$bas_conf"; then
        rm -f "$bas_conf.tmp"
        BOOTARGS_WHY="writing default $BOOTARGS_ENTRY_ID into $bas_conf failed"
        return 1
    fi
    sync
    bootargs_show_file loader.conf-after "$bas_conf"
    log_info "[BOOTARGS] next boot selected with default $BOOTARGS_ENTRY_ID in $bas_conf, restored by the verify phase"
    return 0
}

# bootargs_arm <args>
# Arm <args> for the next boot. Records the baseline and what was changed in
# the state file. Returns 0 armed, 2 unsupported here (BOOTARGS_WHY), 3 the
# image or another component owns the setting (BOOTARGS_WHY), 1 failure.
bootargs_arm() {
    : >"$BOOTARGS_STATE/bootargs.env" || return 1
    ba_prev_boot="$(cat "$BOOTARGS_STATE/previous-baseline.boot" 2>/dev/null)" || ba_prev_boot=""
    if [ -f "$BOOTARGS_STATE/previous-baseline.cmdline" ] &&
        [ -n "$ba_prev_boot" ] && [ "$ba_prev_boot" = "$(system_boot_id || echo unknown)" ]; then
        # This boot still carries an earlier sequence's arguments.
        log_info "[BOOTARGS] baseline kept from the earlier sequence: $(cat "$BOOTARGS_STATE/previous-baseline.cmdline")"
        mv -f "$BOOTARGS_STATE/previous-baseline.cmdline" "$BOOTARGS_STATE/baseline.cmdline"
        rm -f "$BOOTARGS_STATE/previous-baseline.boot"
    else
        # A previous baseline recorded on another boot is stale.
        rm -f "$BOOTARGS_STATE/previous-baseline.cmdline" "$BOOTARGS_STATE/previous-baseline.boot"
        if ! cat /proc/cmdline >"$BOOTARGS_STATE/baseline.cmdline" 2>/dev/null; then
            BOOTARGS_WHY="/proc/cmdline is unreadable"
            return 1
        fi
    fi
    ba_cmdline="$(cat "$BOOTARGS_STATE/baseline.cmdline")"
    bootargs_state_set args "$1"
    bootargs_state_set baseline_boot_id "$(system_boot_id || echo unknown)"
    bootargs_print_loader_state before
    ba_rc=0
    bootargs_plan "$1" "$ba_cmdline" || ba_rc=$?
    if [ "$ba_rc" -eq 0 ]; then
        bootargs_state_set added "$BOOTARGS_ADD"
        if [ -z "$BOOTARGS_ADD" ]; then
            bootargs_state_set method present
            log_info "[BOOTARGS] every requested argument ($1) is already on the command line, nothing to arm"
        else
            bootargs_detect || ba_rc=$?
            case "$ba_rc" in
                0)
                    bootargs_state_set method "$BOOTARGS_METHOD"
                    log_info "[BOOTARGS] arming '$BOOTARGS_ADD' through $BOOTARGS_METHOD"
                    case "$BOOTARGS_METHOD" in
                        ostree) bootargs_arm_ostree || ba_rc=$? ;;
                        sdboot) bootargs_arm_sdboot || ba_rc=$? ;;
                        grub) bootargs_arm_grub || ba_rc=$? ;;
                    esac
                    ;;
                3) ;;
                *) ba_rc=2 ;;
            esac
        fi
    fi
    bootargs_release_writable || true
    bootargs_print_loader_state after-arm
    sdboot_esp_release || true
    return "$ba_rc"
}
# bootargs_restore
# Undo what the state file says was armed. Returns 1 when something could
# not be restored, 4 when nothing was armed. Safe to call more than once.
bootargs_restore() {
    br_method="$(bootargs_state_get method)"
    br_rc=0
    case "$br_method" in
        ostree)
            br_entry="$(bootargs_ostree_entry)" || br_entry=""
            if [ -z "$br_entry" ]; then
                log_fail "[BOOTARGS] no loader entry names the booted OSTree deployment, the arguments cannot be restored"
                br_rc=1
            else
                br_opts="$(bootargs_entry_options "$br_entry")"
                br_orig="$(bootargs_state_get ostree_orig)"
                br_need=0
                for br_tok in $(bootargs_state_get ostree_added); do
                    bootargs_has_token "$br_tok" "$br_opts" && br_need=1
                done
                if [ "$br_need" = 1 ]; then
                    # Replace the arguments with the current ones minus what
                    # the arm added; ostree rewrites ostree= itself. Kernel
                    # arguments carry no blanks; globbing stays off while the
                    # list is split.
                    br_keep="$(printf '%s\n' "$br_opts" | awk -v added="$(bootargs_state_get ostree_added)" -v orig="$br_orig" '
                        BEGIN {
                            n = split(added, a, " ")
                            for (i = 1; i <= n; i++) drop[a[i]] = 1
                            m = split(orig, o, " ")
                            for (i = 1; i <= m; i++) delete drop[o[i]]
                        }
                        {
                            out = ""
                            for (i = 1; i <= NF; i++) {
                                if ($i in drop) continue
                                sep = (out == "") ? "" : " "
                                out = out sep $i
                            }
                            print out
                        }
                    ')"
                    set -f
                    # shellcheck disable=SC2086 # One argument per word.
                    set -- $br_keep
                    set +f
                    bootargs_show ostree-restore ostree admin instutil set-kargs "$@" || br_rc=1
                fi
                br_entry="$(bootargs_ostree_entry)" || br_entry=""
                if [ -z "$br_entry" ]; then
                    log_fail "[BOOTARGS] the booted OSTree deployment has no loader entry to check after the restore"
                    br_rc=1
                else
                    bootargs_show_file ostree-entry-restored "$br_entry"
                    if ! bootargs_same_cmdline "$(bootargs_entry_options "$br_entry")" "$br_orig"; then
                        log_fail "[BOOTARGS] $br_entry options differ from the ones before the arm: $br_orig"
                        br_rc=1
                    fi
                fi
            fi
            ;;
        sdboot)
            br_kind="$(bootargs_state_get sd_root_kind)"
            br_id="$(bootargs_state_get sd_entry)"
            br_root=""
            bootargs_entry_root "$br_kind" && br_root="$BOOTARGS_ENTRY_ROOT"
            if [ -z "$br_root" ]; then
                log_fail "[BOOTARGS] the $br_kind holding $br_id is not found, the entry cannot be removed"
                br_rc=1
            elif ! bootargs_ensure_writable "$br_root"; then
                log_fail "[BOOTARGS] the $br_kind at $br_root is read-only, $br_id cannot be removed"
                br_rc=1
            else
                if [ -e "$br_root/loader/entries/$br_id" ]; then
                    log_info "[BOOTARGS-CMD] rm -f $br_root/loader/entries/$br_id"
                    rm -f "$br_root/loader/entries/$br_id" || br_rc=1
                fi
                if [ -e "$br_root/loader/entries/$br_id" ]; then
                    log_fail "[BOOTARGS] $br_root/loader/entries/$br_id is still present"
                    br_rc=1
                fi
                br_rmdir=0
                [ "$(bootargs_state_get sd_loader_dir)" = 0 ] && br_rmdir=1
                if [ "$(bootargs_state_get sd_select)" = loaderconf ]; then
                    br_esp=""
                    bootargs_entry_root esp && br_esp="$BOOTARGS_ENTRY_ROOT"
                    if [ -z "$br_esp" ]; then
                        log_fail "[BOOTARGS] the ESP is not found, loader.conf cannot be restored"
                        br_rc=1
                    else
                        if [ "$br_esp" != "$br_root" ]; then
                            bootargs_ensure_writable "$br_esp" || br_rc=1
                        fi
                        if [ "$(bootargs_state_get sd_conf_saved)" = 1 ]; then
                            log_info "[BOOTARGS-CMD] cp $BOOTARGS_STATE/loader.conf.orig $br_esp/loader/loader.conf"
                            cp "$BOOTARGS_STATE/loader.conf.orig" "$br_esp/loader/loader.conf" || br_rc=1
                            cmp -s "$BOOTARGS_STATE/loader.conf.orig" "$br_esp/loader/loader.conf" || {
                                log_fail "[BOOTARGS] $br_esp/loader/loader.conf differs from the saved original"
                                br_rc=1
                            }
                        else
                            log_info "[BOOTARGS-CMD] rm -f $br_esp/loader/loader.conf (absent before the arm)"
                            rm -f "$br_esp/loader/loader.conf" || br_rc=1
                        fi
                        bootargs_show_file loader.conf-restored "$br_esp/loader/loader.conf"
                    fi
                fi
                if [ "$br_rmdir" = 1 ]; then
                    # The arm created loader/ on a partition that had none.
                    log_info "[BOOTARGS-CMD] rmdir $br_root/loader/entries $br_root/loader (created by the arm, removed when empty)"
                    rmdir "$br_root/loader/entries" 2>/dev/null || true
                    rmdir "$br_root/loader" 2>/dev/null || true
                fi
                sync
            fi
            if [ "$(bootargs_efivar LoaderEntryOneShot)" = "$br_id" ]; then
                if command -v bootctl >/dev/null 2>&1; then
                    bootargs_show clear-oneshot bootctl set-oneshot "" || true
                fi
                if [ "$(bootargs_efivar LoaderEntryOneShot)" = "$br_id" ]; then
                    log_fail "[BOOTARGS] LoaderEntryOneShot still selects $br_id"
                    br_rc=1
                fi
            fi
            bootargs_release_writable || true
            ;;
        grub)
            br_file="$(bootargs_state_get grub_file)"
            br_id="$(bootargs_state_get grub_id)"
            if [ -n "$br_file" ] && ! bootargs_ensure_writable "${br_file%/*}"; then
                log_fail "[BOOTARGS] ${br_file%/*} is read-only, $br_file cannot be restored"
                br_rc=1
            elif [ "$(bootargs_state_get grub_mode)" = custom ]; then
                if [ "$(bootargs_state_get grub_saved)" = 1 ]; then
                    log_info "[BOOTARGS-CMD] cp $BOOTARGS_STATE/custom.cfg.orig $br_file"
                    cp "$BOOTARGS_STATE/custom.cfg.orig" "$br_file" || br_rc=1
                    cmp -s "$BOOTARGS_STATE/custom.cfg.orig" "$br_file" || {
                        log_fail "[BOOTARGS] $br_file differs from the saved original"
                        br_rc=1
                    }
                else
                    log_info "[BOOTARGS-CMD] rm -f $br_file (absent before the arm)"
                    rm -f "$br_file" || br_rc=1
                fi
            elif [ -n "$br_file" ]; then
                log_info "[BOOTARGS-CMD] rm -f $br_file"
                rm -f "$br_file" || br_rc=1
                if [ -e "$br_file" ]; then
                    log_fail "[BOOTARGS] $br_file is still present"
                    br_rc=1
                fi
            fi
            sync
            if [ -n "$br_id" ] && [ "$(bootargs_grub_next_entry)" = "$br_id" ]; then
                bootargs_show grubenv-unset "$(bootargs_grub_tool editenv)" - unset next_entry || true
                if [ "$(bootargs_grub_next_entry)" = "$br_id" ]; then
                    log_fail "[BOOTARGS] GRUB next_entry still selects $br_id"
                    br_rc=1
                fi
            fi
            if [ "$(bootargs_state_get grub_saved_pinned)" = 1 ]; then
                br_saved="$(bootargs_state_get grub_saved_orig)"
                if [ -z "$br_saved" ]; then
                    bootargs_show grubenv-unpin-default "$(bootargs_grub_tool editenv)" - unset saved_entry || br_rc=1
                else
                    bootargs_show grubenv-unpin-default "$(bootargs_grub_tool editenv)" - set "saved_entry=$br_saved" || br_rc=1
                fi
                if [ "$(bootargs_grub_env_get saved_entry)" != "$br_saved" ]; then
                    log_fail "[BOOTARGS] GRUB saved_entry is '$(bootargs_grub_env_get saved_entry)', not the '$br_saved' it was before the arm"
                    br_rc=1
                fi
            fi
            bootargs_release_writable || true
            ;;
        present)
            ;;
        '')
            log_info "[BOOTARGS] nothing is armed in $BOOTARGS_STATE"
            return 4
            ;;
        *)
            log_fail "[BOOTARGS] unknown armed method '$br_method' in $BOOTARGS_STATE/bootargs.env"
            br_rc=1
            ;;
    esac
    bootargs_print_loader_state after-restore
    sdboot_esp_release || true
    [ "$br_rc" -eq 0 ] && bootargs_state_set restored 1
    return "$br_rc"
}

# bootargs_verify_applied
# On the argument boot: every armed token is on /proc/cmdline. Returns 1
# with BOOTARGS_WHY and the loader evidence otherwise.
bootargs_verify_applied() {
    bva_cmdline="$(cat /proc/cmdline 2>/dev/null)"
    bva_missing=""
    for bva_tok in $(bootargs_state_get args); do
        bootargs_has_token "$bva_tok" "$bva_cmdline" || bva_missing="${bva_missing:+$bva_missing }$bva_tok"
    done
    log_info "[BOOTARGS] armed through $(bootargs_state_get method): $(bootargs_state_get added); booted entry $(bootargs_efivar LoaderEntrySelected); GRUB next_entry=$(bootargs_grub_next_entry); /proc/cmdline: $bva_cmdline"
    if [ -n "$bva_missing" ]; then
        bootargs_print_loader_state args-missing
        BOOTARGS_WHY="the boot after the arm does not carry $bva_missing (armed through $(bootargs_state_get method)$( [ "$(bootargs_state_get method)" = sdboot ] && printf ' entry %s by %s, booted entry %s' "$(bootargs_state_get sd_entry)" "$(bootargs_state_get sd_select)" "$(bootargs_efivar LoaderEntrySelected)"))"
        return 1
    fi
    return 0
}

# bootargs_verify_restored
# On the boot after the restore: the command line equals the baseline and no
# added token is left. Returns 1 with BOOTARGS_WHY otherwise.
bootargs_verify_restored() {
    bvr_now="$(tr -s ' \n' '  ' </proc/cmdline 2>/dev/null | sed 's/ $//')"
    bvr_base="$(tr -s ' \n' '  ' <"$BOOTARGS_STATE/baseline.cmdline" 2>/dev/null | sed 's/ $//')"
    log_info "[BOOTARGS] baseline /proc/cmdline: $bvr_base"
    log_info "[BOOTARGS] restored /proc/cmdline: $bvr_now"
    for bvr_tok in $(bootargs_state_get added); do
        if bootargs_has_token "$bvr_tok" "$bvr_now"; then
            BOOTARGS_WHY="the boot after the restore still carries $bvr_tok"
            return 1
        fi
    done
    if ! bootargs_same_cmdline "$bvr_now" "$bvr_base"; then
        BOOTARGS_WHY="the boot after the restore has a different command line than the baseline"
        return 1
    fi
    if [ "$(bootargs_state_get method)" = sdboot ] &&
        [ "$(bootargs_efivar LoaderEntrySelected)" = "$(bootargs_state_get sd_entry)" ]; then
        BOOTARGS_WHY="the boot after the restore still started $(bootargs_state_get sd_entry)"
        return 1
    fi
    if [ "$(bootargs_state_get method)" = grub ] &&
        [ "$(bootargs_grub_next_entry)" = "$(bootargs_state_get grub_id)" ]; then
        BOOTARGS_WHY="GRUB next_entry still selects $(bootargs_state_get grub_id) after the restore"
        return 1
    fi
    return 0
}

# bootargs_publish <id> <PASS|FAIL|SKIP> <message> <res-file>
# Write the phase result file and print the verdict line.
bootargs_publish() {
    test_result_init "$1" "$4" || return 1
    test_result_finalize "$2" "$3"
}

# bootargs_run_check <testname> <command> [args...]
# Run the suite's check in $BOOTARGS_STATE/check with its output on the
# console. Sets BOOTARGS_CHECK_STATUS (PASS, FAIL or SKIP) and
# BOOTARGS_CHECK_REASON (its last verdict line).
bootargs_run_check() {
    brc_name="$1"
    shift
    brc_dir="$BOOTARGS_STATE/check"
    rm -rf "$brc_dir"
    mkdir -p "$brc_dir" || return 1
    log_info "[BOOTARGS-CMD] (cd $brc_dir && $*)"
    {
        (cd "$brc_dir" && "$@") 2>&1
        printf '%s\n' "$?" >"$brc_dir/.rc"
    } | tee "$brc_dir/check.log"
    BOOTARGS_CHECK_STATUS="$(awk -v n="$brc_name" '$1 == n { r = $2 } END { print r }' "$brc_dir/$brc_name.res" 2>/dev/null)"
    # Verdict lines read "[PASS] YYYY-MM-DD HH:MM:SS - message".
    BOOTARGS_CHECK_REASON="$(awk '
        $1 ~ /^\[(PASS|FAIL|SKIP)\]$/ && index($0, " - ") { r = substr($0, index($0, " - ") + 3) }
        END { print r }
    ' "$brc_dir/check.log")"
    case "$BOOTARGS_CHECK_STATUS" in
        PASS|FAIL|SKIP)
            ;;
        *)
            BOOTARGS_CHECK_STATUS=FAIL
            BOOTARGS_CHECK_REASON="the check wrote no $brc_name result (exit $(cat "$brc_dir/.rc" 2>/dev/null))"
            ;;
    esac
    [ -n "$BOOTARGS_CHECK_REASON" ] || BOOTARGS_CHECK_REASON="check $BOOTARGS_CHECK_STATUS"
    return 0
}

# bootargs_phase_fail_verdict
# Record BOOTARGS_PHASE_FAIL as the sequence verdict when it is set.
bootargs_phase_fail_verdict() {
    [ -n "${BOOTARGS_PHASE_FAIL:-}" ] || return 0
    if [ "$(bootargs_state_get verdict)" = FAIL ]; then
        bpfv_reason="$(bootargs_state_get reason)"
        case "$bpfv_reason" in
            *"$BOOTARGS_PHASE_FAIL"*) ;;
            *) bootargs_state_set reason "$bpfv_reason; $BOOTARGS_PHASE_FAIL" ;;
        esac
    else
        bootargs_state_set verdict FAIL
        bootargs_state_set reason "$BOOTARGS_PHASE_FAIL"
    fi
}

# bootargs_phase_main <phase> <testname> <res-file> <state-dir> <reboot-delay> <args> [check command...]
# Run one phase of the arm, argument boot, restored boot sequence (see the
# file header). <args> is used by the arm phase; the check command runs on
# the argument boot and must write <testname>.res in its working directory.
# A suite that finds nothing to arm on the target sets BOOTARGS_ARM_SKIP (or,
# for an invalid request, BOOTARGS_ARM_FAIL) to the reason before the arm
# phase; the sequence then still reboots and publishes that verdict. A suite
# whose verify or restore phase cannot run its check (an option error) sets
# BOOTARGS_PHASE_FAIL to the reason: the phase still restores, advances the
# sequence and requests the reboot, and publishes FAIL with that reason.
# Writes the phase result to <res-file> (none for trigger).
# Returns 0.
bootargs_phase_main() {
    bpm_phase="$1"
    bpm_name="$2"
    bpm_res="$3"
    bpm_dir="$4"
    bpm_delay="$5"
    bpm_args="$6"
    shift 6
    if ! bootargs_init "$bpm_dir"; then
        [ "$bpm_phase" = trigger ] && return 0
        bpm_id="$bpm_name"
        [ "$bpm_phase" = arm ] && bpm_id="${bpm_name}_Arm"
        bootargs_publish "$bpm_id" FAIL "Cannot create the persistent state directory $bpm_dir" "$bpm_res"
        return 0
    fi
    bpm_boot="$(system_boot_id || echo unknown)"
    bpm_stage="$(bootargs_state_get stage)"
    log_info "[BOOTARGS] phase=$bpm_phase stage=${bpm_stage:-none} state=$BOOTARGS_STATE boot_id=$bpm_boot"
    case "$bpm_phase" in
        trigger)
            if [ "$(bootargs_state_get pending)" = 1 ] && [ "$(bootargs_state_get pending_boot_id)" = "$bpm_boot" ]; then
                bootargs_state_set pending 0
                sync
                system_schedule_reboot "$bpm_delay" "$BOOTARGS_STATE/reboot.log" ||
                    log_fail "[BOOTARGS] could not schedule the reboot"
            else
                log_info "[BOOTARGS] no reboot pending for this boot"
            fi
            return 0
            ;;
        restore)
            bpm_rc=0
            bootargs_restore || bpm_rc=$?
            sdboot_esp_release || true
            if [ -n "${BOOTARGS_PHASE_FAIL:-}" ]; then
                bootargs_publish "${bpm_name}_Restore" FAIL "$BOOTARGS_PHASE_FAIL (restore rc=$bpm_rc, see the BOOTARGS lines)" "$bpm_res"
            elif [ "$bpm_rc" -eq 0 ]; then
                bootargs_publish "${bpm_name}_Restore" PASS "Boot configuration restored" "$bpm_res"
            elif [ "$bpm_rc" -eq 4 ]; then
                bootargs_publish "${bpm_name}_Restore" SKIP "No armed state in $BOOTARGS_STATE, nothing to restore" "$bpm_res"
            else
                bootargs_publish "${bpm_name}_Restore" FAIL "Boot configuration could not be fully restored, see the BOOTARGS lines" "$bpm_res"
            fi
            return 0
            ;;
        arm)
            if [ -n "$bpm_stage" ] && [ "$bpm_stage" != complete ] && [ "$(bootargs_state_get restored)" != 1 ]; then
                log_warn "[BOOTARGS] an earlier sequence (stage $bpm_stage) is still armed, restoring it first"
                bootargs_restore || true
                for bpm_tok in $(bootargs_state_get added); do
                    if bootargs_has_token "$bpm_tok" "$(cat /proc/cmdline 2>/dev/null)"; then
                        log_info "[BOOTARGS] this boot carries $bpm_tok from that sequence, its baseline is kept"
                        cp -f "$BOOTARGS_STATE/baseline.cmdline" "$BOOTARGS_STATE/previous-baseline.cmdline" || true
                        printf '%s\n' "$bpm_boot" >"$BOOTARGS_STATE/previous-baseline.boot" || true
                        break
                    fi
                done
            fi
            rm -f "$BOOTARGS_STATE/bootargs.env" "$BOOTARGS_STATE/loader.conf.orig" "$BOOTARGS_STATE/custom.cfg.orig"
            bpm_status=""
            case "$BOOTARGS_STATE_FSTYPE" in
                tmpfs|ramfs)
                    BOOTARGS_ARM_FAIL="${BOOTARGS_ARM_FAIL:-The state directory $BOOTARGS_STATE is on $BOOTARGS_STATE_FSTYPE and would not survive the reboot, pass a persistent --state-dir}"
                    ;;
            esac
            if [ -n "${BOOTARGS_ARM_FAIL:-}" ]; then
                bpm_status=FAIL
                bpm_msg="$BOOTARGS_ARM_FAIL"
                : >"$BOOTARGS_STATE/bootargs.env"
            elif [ -n "${BOOTARGS_ARM_SKIP:-}" ]; then
                # The suite found no argument worth arming on this target.
                bpm_status=SKIP
                bpm_msg="$BOOTARGS_ARM_SKIP"
                : >"$BOOTARGS_STATE/bootargs.env"
            elif ! bootargs_valid_args "$bpm_args"; then
                bpm_status=FAIL
                bpm_msg="Invalid boot arguments '$bpm_args'"
                : >"$BOOTARGS_STATE/bootargs.env"
            fi
            if [ -n "${bpm_status:-}" ]; then
                # Nothing is armed, so no later arm may reuse this baseline.
                rm -f "$BOOTARGS_STATE/previous-baseline.cmdline" "$BOOTARGS_STATE/previous-baseline.boot"
            else
                bpm_rc=0
                bootargs_arm "$bpm_args" || bpm_rc=$?
                case "$bpm_rc" in
                    0)
                        bpm_status=PASS
                        bpm_msg="Armed '$bpm_args' for the next boot through $(bootargs_state_get method)"
                        ;;
                    2|3)
                        bpm_status=SKIP
                        bpm_msg="Cannot set '$bpm_args' for one boot: $BOOTARGS_WHY"
                        # Undo a partly written configuration (restore is
                        # driven by what the state file recorded).
                        bootargs_restore || true
                        ;;
                    *)
                        bpm_status=FAIL
                        bpm_msg="Arming '$bpm_args' failed: ${BOOTARGS_WHY:-see the BOOTARGS lines}"
                        bootargs_restore || true
                        ;;
                esac
            fi
            if [ "$bpm_status" = PASS ]; then
                bootargs_state_set stage armed
            else
                bootargs_state_set stage final
                bootargs_state_set verdict "$bpm_status"
                bootargs_state_set reason "$bpm_msg"
            fi
            # The harness waits for a login after this phase, so it reboots
            # whatever the outcome; the verify phases publish the verdict.
            bootargs_state_set pending 1
            bootargs_state_set pending_boot_id "$bpm_boot"
            bootargs_publish "${bpm_name}_Arm" "$bpm_status" "$bpm_msg" "$bpm_res"
            return 0
            ;;
        verify)
            ;;
        *)
            bootargs_publish "$bpm_name" FAIL "Unsupported phase '$bpm_phase'" "$bpm_res"
            return 0
            ;;
    esac
    if [ -z "$bpm_stage" ]; then
        bootargs_publish "$bpm_name" FAIL "No arm state in $BOOTARGS_STATE: the arm phase did not run or the state directory does not persist across the reboot" "$bpm_res"
        return 0
    fi
    if [ "$(bootargs_state_get pending_boot_id)" = "$bpm_boot" ]; then
        bootargs_restore || true
        bootargs_state_set stage complete
        bootargs_publish "$bpm_name" FAIL "The verify phase runs on the boot that requested the reboot ($bpm_boot): the target did not reboot, see $BOOTARGS_STATE/reboot.log" "$bpm_res"
        log_file_with_label "BOOTARGS-reboot-log" "$BOOTARGS_STATE/reboot.log" 20
        sdboot_esp_release || true
        return 0
    fi
    case "$bpm_stage" in
        armed)
            if [ -n "${BOOTARGS_PHASE_FAIL:-}" ]; then
                bpm_status=FAIL
                bpm_msg="$BOOTARGS_PHASE_FAIL"
            elif bootargs_verify_applied; then
                log_pass "[BOOTARGS] this boot carries $(bootargs_state_get args)"
                bootargs_run_check "$bpm_name" "$@"
                bpm_status="$BOOTARGS_CHECK_STATUS"
                bpm_msg="$BOOTARGS_CHECK_REASON"
            else
                bpm_status=FAIL
                bpm_msg="$BOOTARGS_WHY"
            fi
            if ! bootargs_restore; then
                bpm_status=FAIL
                bpm_msg="$bpm_msg; restoring the boot configuration failed, see the BOOTARGS lines"
            fi
            bootargs_state_set verdict "$bpm_status"
            bootargs_state_set reason "$bpm_msg"
            bootargs_state_set stage restored
            bootargs_state_set pending 1
            bootargs_state_set pending_boot_id "$bpm_boot"
            bootargs_publish "${bpm_name}_Args_Boot" "$bpm_status" "$bpm_msg" "$bpm_res"
            ;;
        final)
            bootargs_phase_fail_verdict
            bootargs_state_set stage final-pending
            bootargs_state_set pending 1
            bootargs_state_set pending_boot_id "$bpm_boot"
            bootargs_publish "${bpm_name}_Args_Boot" "$(bootargs_state_get verdict)" "$(bootargs_state_get reason)" "$bpm_res"
            ;;
        restored)
            bootargs_phase_fail_verdict
            bpm_status="$(bootargs_state_get verdict)"
            bpm_msg="$(bootargs_state_get reason)"
            bootargs_print_loader_state restored-boot
            if ! bootargs_verify_restored; then
                bpm_msg="$BOOTARGS_WHY (the argument boot gave: $bpm_status $bpm_msg)"
                bpm_status=FAIL
                bootargs_restore || true
            else
                log_pass "[BOOTARGS] the boot after the restore has the baseline command line"
            fi
            bootargs_state_set stage complete
            bootargs_state_set pending 0
            bootargs_publish "$bpm_name" "$bpm_status" "$bpm_msg" "$bpm_res"
            ;;
        final-pending)
            bootargs_phase_fail_verdict
            bootargs_state_set stage complete
            bootargs_state_set pending 0
            bootargs_publish "$bpm_name" "$(bootargs_state_get verdict)" "$(bootargs_state_get reason)" "$bpm_res"
            ;;
        *)
            bootargs_publish "$bpm_name" FAIL "The sequence in $BOOTARGS_STATE is at stage '$bpm_stage', run --phase arm first" "$bpm_res"
            ;;
    esac
    sdboot_esp_release || true
    return 0
}
