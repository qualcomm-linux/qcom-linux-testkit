#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Shared helpers for suites that reset the target and validate it afterwards.
#
# Such a suite runs in two phases. The arm phase checks its prerequisites,
# records the pre-reset state in a state directory, writes its result and
# schedules the reset in the background, so the result reaches LAVA before
# the target goes down. The verify phase runs after the target booted again
# and compares the new boot with the recorded state. Both phases must use the
# same state directory: in LAVA the CI passes one persistent path to both,
# and a manual run uses the default below the invocation directory.
#
# A background reset fits a reboot that a later boot step of the job waits
# for. A reset that leaves the target out of Linux, such as a crash into dump
# mode, has nothing after it that waits, so the job would end before the
# delayed reset. Such a suite arms with reboot_arm_pending and resets in a
# final trigger step of the same test definition, after the result was
# published, with reboot_trigger_pending. That keeps the reset inside the test
# action in every workflow that runs the definition.
#
# The verify phase reads the armed boot's kernel log from the journal, so
# reboot_mark_boot makes the journal persistent before it writes the arm
# marker. On images whose /var/log is a RAM filesystem it binds a journal
# directory below the state directory through a mount unit, which the verify
# phase removes with reboot_journal_restore; a journal mount or mount unit
# the image owns is left alone. Pstore checks probe whether an
# efi_pstore variable store keeps runtime writes across a reset with a
# testkit-owned EFI variable (reboot_efi_probe_arm and _verify); those
# helpers use lib_system.sh's EFI helpers, which the caller sources.
#
# The library also inventories reboot-mode providers, which decide what a
# "reboot <mode>" request writes for the boot firmware. Sourcing it has no
# side effect; only reboot_schedule, reboot_trigger_pending and
# reboot_arm_finish reset the target, which is why these helpers live outside
# functestlib.sh.

# shellcheck disable=SC2034 # REBOOT_* values are read by sourcing runners.
REBOOT_STATE_DIR=""
REBOOT_STATE_FILE=""
REBOOT_TRIGGER_SCHEDULED=0
REBOOT_FALLBACK=1
REBOOT_DELAY=15
REBOOT_REASON=""
REBOOT_PSTORE_DIRS="/sys/fs/pstore /var/lib/systemd/pstore"
REBOOT_KERNEL_MODE_FILE="/sys/kernel/reboot/mode"
REBOOT_PSTORE_BACKEND_PARAM="/sys/module/pstore/parameters/backend"
REBOOT_RAMOOPS_PARAM_DIR="/sys/module/ramoops/parameters"
# Where the qcom uefisecapp efivars provider registers on QSEECOM platforms.
REBOOT_AUXILIARY_DEVICES="/sys/bus/auxiliary/devices"
# The persistent journal directory and where a bind mount unit for it goes.
REBOOT_JOURNAL_DIR="/var/log/journal"
REBOOT_JOURNAL_UNIT_DIR="/etc/systemd/system"
# First line of every mount unit reboot_journal_bind writes; a unit file
# without it belongs to the image and is never replaced or removed.
REBOOT_JOURNAL_UNIT_HEADER="# Created by qcom-linux-testkit reset validation, removed by its verify phase."
# File reboot_journal_bind leaves in the state directory journal it binds, so
# a later bind in the same boot can tell that mount from one of the image.
REBOOT_JOURNAL_STAMP=".testkit-reset-journal"
REBOOT_JOURNAL_MODE=""
REBOOT_MOUNTS="/proc/mounts"
# Testkit-owned EFI variable (GUID-Name, lib_system.sh) that probes whether
# the UEFI variable store keeps a runtime write across a reset, as efi_pstore
# needs for its panic record.
REBOOT_EFI_PROBE_VAR="6f1d3c2a-9b4e-4f7a-8c5d-2e0b7a91c4f3-TestkitResetProbe"
# Attributes efi_pstore gives its records: NON_VOLATILE, BOOTSERVICE_ACCESS
# and RUNTIME_ACCESS (drivers/firmware/efi/efi-pstore.c).
REBOOT_EFI_PROBE_ATTRS=7
# Reset script run by reboot_schedule and reboot_trigger_pending as
# sh -c "$REBOOT_TRIGGER_SCRIPT" reboot-trigger <delay> <panic|reboot> [arg].
# Arguments are passed positionally, so no value is parsed as shell code.
# shellcheck disable=SC2016 # Expanded by the trigger shell.
REBOOT_TRIGGER_SCRIPT='
    sleep "$1"
    sync
    if [ "$2" = panic ]; then
        echo 1 >/proc/sys/kernel/sysrq
        echo c >/proc/sysrq-trigger
    elif command -v systemctl >/dev/null 2>&1; then
        if [ -n "$3" ]; then
            systemctl reboot --reboot-argument="$3"
        else
            systemctl reboot
        fi
    elif [ -n "$3" ]; then
        reboot "$3"
    else
        reboot
    fi
    sleep 90
    echo 1 >/proc/sys/kernel/sysrq
    echo b >/proc/sysrq-trigger
'

# reboot_phase_valid <phase>
# Return 0 for arm or verify.
reboot_phase_valid() {
    case "$1" in
        arm|verify) return 0 ;;
    esac
    return 1
}

# reboot_state_init <dir>
# Create the state directory and select its state file. Returns 1 when the
# directory cannot be created or written.
reboot_state_init() {
    [ -n "$1" ] || return 1
    mkdir -p "$1" 2>/dev/null || return 1
    REBOOT_STATE_DIR=$(CDPATH='' cd "$1" && pwd -P) || return 1
    REBOOT_STATE_FILE="$REBOOT_STATE_DIR/state.env"
    [ -w "$REBOOT_STATE_DIR" ]
}

# reboot_state_reset
# Start a new state record for an arm phase.
reboot_state_reset() {
    [ -n "$REBOOT_STATE_FILE" ] || return 1
    : >"$REBOOT_STATE_FILE"
}

# reboot_state_set <key> <value>
# Store one key=value line. Keys are [A-Za-z0-9_]; newlines in the value are
# replaced by spaces. The file is parsed by reboot_state_get, never sourced.
reboot_state_set() {
    case "$1" in
        ''|*[!A-Za-z0-9_]*) return 3 ;;
    esac
    [ -n "$REBOOT_STATE_FILE" ] || return 1
    rss_value=$(printf '%s' "$2" | tr '\r\n' '  ')
    rss_tmp="$REBOOT_STATE_FILE.tmp"
    if [ -f "$REBOOT_STATE_FILE" ]; then
        grep -v "^$1=" "$REBOOT_STATE_FILE" >"$rss_tmp" 2>/dev/null || true
    else
        : >"$rss_tmp"
    fi
    printf '%s=%s\n' "$1" "$rss_value" >>"$rss_tmp" || return 1
    mv -f "$rss_tmp" "$REBOOT_STATE_FILE"
}

# reboot_state_get <key>
# Print the stored value. Returns 1 when the key or state file is missing.
reboot_state_get() {
    case "$1" in
        ''|*[!A-Za-z0-9_]*) return 3 ;;
    esac
    [ -r "$REBOOT_STATE_FILE" ] || return 1
    grep -q "^$1=" "$REBOOT_STATE_FILE" 2>/dev/null || return 1
    sed -n "s/^$1=//p" "$REBOOT_STATE_FILE" | tail -n 1
}

# reboot_boot_id
# Print the kernel boot ID, which changes on every boot.
reboot_boot_id() {
    # BusyBox 1.30 tr -d deletes the letters of [:space:], so the set is spelled out.
    tr -d ' \t\r\n' </proc/sys/kernel/random/boot_id 2>/dev/null
}

# reboot_uptime_seconds
# Print the whole seconds since boot.
reboot_uptime_seconds() {
    awk '{ printf "%d\n", $1 }' /proc/uptime 2>/dev/null
}

# reboot_pstore_backend <boot-log-file>
# Print the persistent store backend the kernel registered in this boot. The
# boot's kernel log, saved in <boot-log-file> by kernel_boot_log_capture,
# decides with its "pstore: Registered <name> as persistent store backend"
# lines. The pstore.backend parameter holds the registered backend's name,
# but also a pstore.backend= request that never registered (pstore then logs
# "backend '<name>' already in use: ignoring '<other>'"), so it is used only
# to pick the one of several logged names it confirms, or when the saved log
# no longer reaches the boot banner and the registration may have rotated
# out. Returns 1 when none is registered or neither source is readable.
reboot_pstore_backend() {
    rpb_param=$(head -n 1 "$REBOOT_PSTORE_BACKEND_PARAM" 2>/dev/null | tr -d ' \t\r')
    [ "$rpb_param" != '(null)' ] || rpb_param=""
    rpb_full=0
    kernel_boot_log_capture "$1" || rpb_full=1
    rpb_names=$(sed -n 's/.*pstore: Registered \([^ ]*\) as persistent store backend.*/\1/p' "$1" 2>/dev/null |
        sort -u | tr '\n' ' ')
    rpb_names=${rpb_names% }
    if [ -n "$rpb_param" ]; then
        case " $rpb_names " in
            *" $rpb_param "*) rpb_names=$rpb_param ;;
            "  ") [ "$rpb_full" -eq 0 ] || rpb_names=$rpb_param ;;
        esac
    fi
    [ -n "$rpb_names" ] || return 1
    printf '%s\n' "$rpb_names"
}

# reboot_pstore_dmesg_frontend <backend>
# Tell whether the registered pstore backend <backend> keeps kernel crash
# dumps, the dmesg front end a panic record needs, and print the answer as
# the verify phase stores it: "yes", "no: <reason>" or "unknown". efi_pstore
# always does (drivers/firmware/efi/efi-pstore.c). ramoops does only with
# dmesg records (fs/pstore/ram.c): its record_size parameter is nonzero and
# its mem_size leaves room for them after the console, ftrace and pmsg
# zones. Returns 0 for yes, 1 for no and 2 when it cannot be told, such as
# for another backend or an unreadable record_size.
reboot_pstore_dmesg_frontend() {
    case "$1" in
        efi_pstore) printf 'yes\n'; return 0 ;;
        ramoops) ;;
        *) printf 'unknown\n'; return 2 ;;
    esac
    rpdf_sizes=""
    for rpdf_param in record_size mem_size console_size ftrace_size pmsg_size; do
        rpdf_v=$(head -n 1 "$REBOOT_RAMOOPS_PARAM_DIR/$rpdf_param" 2>/dev/null | tr -d ' \t\r')
        case "$rpdf_v" in
            ''|*[!0-9]*) rpdf_v=unknown ;;
        esac
        rpdf_sizes="$rpdf_sizes $rpdf_v"
    done
    # shellcheck disable=SC2086 # Five numbers or "unknown".
    set -- $rpdf_sizes
    case "$1" in
        unknown) printf 'unknown\n'; return 2 ;;
        0)
            printf 'no: ramoops keeps no dmesg records (record_size is 0), only console, ftrace or pmsg logs\n'
            return 1
            ;;
    esac
    case " $2 $3 $4 $5 " in
        *" unknown "*) printf 'yes\n'; return 0 ;;
    esac
    if [ $(($2 - $3 - $4 - $5)) -le 0 ]; then
        printf 'no: ramoops keeps no dmesg records, its console (%s), ftrace (%s) and pmsg (%s) zones fill its mem_size %s\n' "$3" "$4" "$5" "$2"
        return 1
    fi
    printf 'yes\n'
}

# reboot_pstore_panic_writer <backend>
# Print how <backend> stores the panic record. vpanic() runs the kmsg dumpers
# after "Kernel panic - not syncing" and before "Rebooting in N seconds..",
# so a writer that never returns also stops the panic restart. efi_pstore
# writes a UEFI variable through UEFI SetVariable
# (drivers/firmware/efi/efi-pstore.c): the EFI runtime service, or on
# QSEECOM platforms (qcom_scm_qseecom_allowlist in qcom_scm.c) a request to
# the uefisecapp TZ app over SCM, when a bound qcom_qseecom.uefisecapp
# auxiliary device provides the efivars (qcom_qseecom_uefisecapp.c).
# ramoops copies the log into its reserved memory without a firmware call
# (fs/pstore/ram.c).
reboot_pstore_panic_writer() {
    case "$1" in
        efi_pstore)
            for rppw_dev in "$REBOOT_AUXILIARY_DEVICES"/qcom_qseecom.uefisecapp.*; do
                [ -e "$rppw_dev/driver" ] || continue
                printf 'UEFI SetVariable at panic time through the qcom uefisecapp TZ app over SCM (%s bound), not the EFI runtime service\n' "${rppw_dev##*/}"
                return 0
            done
            printf 'UEFI SetVariable at panic time (EFI runtime service, or the qcom uefisecapp TZ app on QSEECOM platforms)\n'
            ;;
        ramoops) printf 'copy to ramoops reserved memory at panic time, no firmware call\n' ;;
        '') printf 'none, no pstore backend is registered\n' ;;
        *) printf '%s kmsg dumper at panic time\n' "$1" ;;
    esac
}

# reboot_pstore_write_errors <output-file> <file>...
# Save the "pstore: backend (<name>) writing error (<errno>)" lines that the
# given logs or pstore records hold; pstore prints it when its backend could
# not store a crash dump. Returns 0 when there is one.
reboot_pstore_write_errors() {
    rpwe_out=$1
    shift
    : >"$rpwe_out"
    for rpwe_file in "$@"; do
        [ -r "$rpwe_file" ] || continue
        tr -d '\000' <"$rpwe_file" 2>/dev/null |
            grep -E 'pstore: backend \([^)]*\) writing error' >>"$rpwe_out"
    done
    [ -s "$rpwe_out" ]
}

# reboot_pstore_mount
# Mount pstore at /sys/fs/pstore when it is not mounted. Prints "mounted" when
# this call mounted it, so the caller can unmount it, or "present" when it was
# already mounted. Returns 1 when it cannot be mounted.
reboot_pstore_mount() {
    if awk '$3 == "pstore" { found = 1 } END { exit !found }' /proc/mounts 2>/dev/null; then
        printf '%s\n' present
        return 0
    fi
    [ -d /sys/fs/pstore ] || return 1
    mount -t pstore pstore /sys/fs/pstore 2>/dev/null || return 1
    printf '%s\n' mounted
}

# reboot_pstore_list <output-file>
# Record every pstore record file and its size, including records that
# systemd-pstore archived under /var/lib/systemd/pstore.
reboot_pstore_list() {
    for rpl_dir in $REBOOT_PSTORE_DIRS; do
        [ -d "$rpl_dir" ] || continue
        find "$rpl_dir" -type f 2>/dev/null
    done | while IFS= read -r rpl_file; do
        printf '%s %s\n' "$(wc -c <"$rpl_file" 2>/dev/null | tr -d ' ')" "$rpl_file"
    done >"$1"
}

# reboot_pstore_records <dmesg|console>
# Print the pstore record files of one kind: dmesg for the kernel's crash
# dumps (dmesg-<backend>-<id>, and dmesg.txt where systemd-pstore archived
# them), console for the previous boot's console log (console-<backend>-<id>),
# which a clean reboot leaves as well. Returns 3 for another kind.
reboot_pstore_records() {
    case "$1" in
        dmesg) set -- -name 'dmesg-*' -o -name 'dmesg.txt' ;;
        console) set -- -name 'console-*' ;;
        *) return 3 ;;
    esac
    for rpr_dir in $REBOOT_PSTORE_DIRS; do
        [ -d "$rpr_dir" ] || continue
        find "$rpr_dir" -type f \( "$@" \) 2>/dev/null
    done
}

# reboot_pstore_find <fixed-string> <dmesg|console>
# Print the pstore record files of that kind (reboot_pstore_records) that
# contain <fixed-string>. Returns 1 when none does.
reboot_pstore_find() {
    rpf_found=1
    rpf_list=$(reboot_pstore_records "$2") || return 1
    while IFS= read -r rpf_file; do
        [ -n "$rpf_file" ] || continue
        if tr -d '\000' <"$rpf_file" 2>/dev/null | grep -q -F -- "$1"; then
            printf '%s\n' "$rpf_file"
            rpf_found=0
        fi
    done <<EOF
$rpf_list
EOF
    return "$rpf_found"
}

# reboot_write_marker <token>
# Write <token> to the kernel log and confirm it is there. Returns 1 when
# /dev/kmsg is not writable or the token did not appear.
reboot_write_marker() {
    [ -w /dev/kmsg ] || return 1
    printf 'testkit: %s\n' "$1" >/dev/kmsg 2>/dev/null || return 1
    dmesg 2>/dev/null | grep -qF -- "$1"
}

# reboot_journal_unit_owned <unit-file>
# Return 0 when <unit-file> is a mount unit that reboot_journal_bind wrote,
# its first line being REBOOT_JOURNAL_UNIT_HEADER, and 1 otherwise.
reboot_journal_unit_owned() {
    [ -f "$1" ] && [ "$(head -n 1 "$1" 2>/dev/null)" = "$REBOOT_JOURNAL_UNIT_HEADER" ]
}

# reboot_journal_image_owned <where> <unit>
# Print why the image, not testkit, owns the journal mount on <where>, whose
# mount unit is named <unit>: the unit file in REBOOT_JOURNAL_UNIT_DIR lacks
# the testkit header, systemd loads <unit> from a file testkit did not write
# (FragmentPath), or <where> is already a mount whose source is no testkit
# state directory journal (it shows no REBOOT_JOURNAL_STAMP). Returns 1 when
# testkit may bind it.
reboot_journal_image_owned() {
    rjio_file="$REBOOT_JOURNAL_UNIT_DIR/$2"
    if [ -e "$rjio_file" ] && ! reboot_journal_unit_owned "$rjio_file"; then
        printf 'the image has its own mount unit %s\n' "$rjio_file"
        return 0
    fi
    rjio_frag=$(systemctl show -p FragmentPath "$2" 2>/dev/null | sed -n 's/^FragmentPath=//p')
    if [ -n "$rjio_frag" ] && [ "$rjio_frag" != "$rjio_file" ] && ! reboot_journal_unit_owned "$rjio_frag"; then
        printf 'systemd loads %s from %s, which testkit did not write\n' "$2" "$rjio_frag"
        return 0
    fi
    if partition_mount_exists "$1" "$REBOOT_MOUNTS" && [ ! -e "$1/$REBOOT_JOURNAL_STAMP" ]; then
        printf '%s is already a mount whose source is not a testkit state directory journal\n' "$1"
        return 0
    fi
    return 1
}

# reboot_journal_bind <state-dir>
# Keep the journal below <state-dir> when /var/log/journal is on a RAM
# filesystem, as on images whose /var/log links into a tmpfs /var/volatile:
# a testkit mount unit binds <state-dir>/journal on it now and in every
# following boot, until reboot_journal_restore removes it, so the next boots
# still find this boot's journal and add their own. Stores journal_unit.
# Returns 1 with REBOOT_REASON when the bind is not possible, and 2 with
# REBOOT_REASON when the image owns the journal mount or its unit
# (reboot_journal_image_owned), which is then left alone.
reboot_journal_bind() {
    rjb_where=$(CDPATH='' cd "$REBOOT_JOURNAL_DIR" 2>/dev/null && pwd -P) || {
        REBOOT_REASON="$REBOOT_JOURNAL_DIR cannot be resolved"
        return 1
    }
    rjb_what="$1/journal"
    if ! command -v systemctl >/dev/null 2>&1 || [ ! -d /run/systemd/system ]; then
        REBOOT_REASON="$rjb_where is on a RAM filesystem and systemd is not running, so the journal cannot be bound to persistent storage"
        return 1
    fi
    if command -v systemd-escape >/dev/null 2>&1; then
        rjb_unit=$(systemd-escape --path --suffix=mount "$rjb_where" 2>/dev/null)
    else
        case "$rjb_where" in
            *-*) rjb_unit="" ;;
            *) rjb_unit="$(printf '%s' "${rjb_where#/}" | tr '/' '-').mount" ;;
        esac
    fi
    if [ -z "$rjb_unit" ]; then
        REBOOT_REASON="systemd-escape is unavailable to name the mount unit for $rjb_where"
        return 1
    fi
    if rjb_owner=$(reboot_journal_image_owned "$rjb_where" "$rjb_unit"); then
        REBOOT_REASON=$rjb_owner
        return 2
    fi
    case "$(path_fs_type "$1" "$REBOOT_MOUNTS" || printf 'unknown\n')" in
        tmpfs|ramfs|unknown)
            REBOOT_REASON="$rjb_where and the state directory $1 are not on persistent storage"
            return 1
            ;;
    esac
    case "$rjb_what$rjb_where" in
        *[!A-Za-z0-9/._-]*)
            REBOOT_REASON="the state directory $1 has characters a mount unit path cannot hold"
            return 1
            ;;
    esac
    if ! mkdir -p "$rjb_what" "$REBOOT_JOURNAL_UNIT_DIR/local-fs.target.wants" 2>/dev/null ||
       ! printf '%s\n' "$1" >"$rjb_what/$REBOOT_JOURNAL_STAMP" 2>/dev/null ||
       ! cat >"$REBOOT_JOURNAL_UNIT_DIR/$rjb_unit" 2>/dev/null <<EOF
$REBOOT_JOURNAL_UNIT_HEADER
[Unit]
Description=Testkit reset validation journal in $rjb_what
Before=systemd-journal-flush.service
RequiresMountsFor=$rjb_what
ConditionPathIsDirectory=$rjb_what

[Mount]
What=$rjb_what
Where=$rjb_where
Type=none
Options=bind

[Install]
WantedBy=local-fs.target
EOF
    then
        REBOOT_REASON="cannot write the journal mount unit $REBOOT_JOURNAL_UNIT_DIR/$rjb_unit or create $rjb_what"
        return 1
    fi
    reboot_state_set journal_unit "$rjb_unit" || true
    ln -sf "../$rjb_unit" "$REBOOT_JOURNAL_UNIT_DIR/local-fs.target.wants/$rjb_unit" 2>/dev/null || true
    systemctl daemon-reload >/dev/null 2>&1 || true
    # journald may hold files on the directory; it returns to /run and
    # reopens the bound directory on the flush that follows. A bind of an
    # earlier suite in this boot uses the same unit name, so the unit is
    # restarted to mount this state directory instead.
    journalctl --relinquish-var >/dev/null 2>&1 || true
    if ! systemctl restart "$rjb_unit" >/dev/null 2>&1; then
        REBOOT_REASON="the journal mount unit $rjb_unit did not start ($(systemctl is-failed "$rjb_unit" 2>/dev/null || printf 'unknown'))"
        reboot_journal_restore
        return 1
    fi
    # The bound directory must be this state directory's journal.
    rjb_probe=".testkit-bind-$$"
    : >"$rjb_what/$rjb_probe" 2>/dev/null || true
    if [ ! -e "$rjb_where/$rjb_probe" ]; then
        rm -f "${rjb_what:?}/${rjb_probe:?}" 2>/dev/null
        REBOOT_REASON="the journal mount unit $rjb_unit is active but $rjb_where does not show $rjb_what"
        reboot_journal_restore
        return 1
    fi
    rm -f "${rjb_what:?}/${rjb_probe:?}" 2>/dev/null
    return 0
}

# reboot_journal_restore
# Remove the mount unit that reboot_journal_bind installed for this state
# directory, only while its file carries the testkit header. The bind stays
# mounted until the next boot, which then writes its journal where the image
# keeps it. Returns 1 when the unit file is left in place.
reboot_journal_restore() {
    rjr_unit=$(reboot_state_get journal_unit || true)
    [ -n "$rjr_unit" ] || return 0
    reboot_state_set journal_unit "" || true
    rjr_file="${REBOOT_JOURNAL_UNIT_DIR:?}/${rjr_unit:?}"
    rjr_link="$REBOOT_JOURNAL_UNIT_DIR/local-fs.target.wants/$rjr_unit"
    if [ -e "$rjr_file" ] && ! reboot_journal_unit_owned "$rjr_file"; then
        log_warn "Left $rjr_file in place, it is not a testkit journal mount unit"
        return 1
    fi
    if [ -e "$rjr_file" ] || { [ -L "$rjr_link" ] && [ ! -e "$rjr_link" ]; }; then
        rm -f "$rjr_link" "$rjr_file" 2>/dev/null
    fi
    systemctl daemon-reload >/dev/null 2>&1 || true
    if [ -e "$rjr_file" ]; then
        log_warn "Could not remove the journal mount unit $rjr_file"
        return 1
    fi
    log_info "Removed the journal mount unit $rjr_unit; its bind mount ends with this boot"
}

# reboot_journal_prepare <state-dir>
# Make journald keep this boot's kernel log across the reset: create
# /var/log/journal when it is missing, so journald's default Storage=auto
# stores the journal there, bind it below <state-dir> when it or its parent
# directory is on a RAM filesystem (reboot_journal_bind), and flush the
# runtime journal into it. The parent decides as well, because the bind of an
# earlier suite in this boot makes the directory itself look persistent
# although it ends with the reset. When the image owns the journal mount or
# its mount unit, the journal is left as the image keeps it and counts as
# persistent.
# Sets REBOOT_JOURNAL_MODE to persistent or bound. Returns 1 with
# REBOOT_REASON when the journal cannot be kept, and 2 without journalctl.
reboot_journal_prepare() {
    REBOOT_JOURNAL_MODE=""
    if ! command -v journalctl >/dev/null 2>&1; then
        REBOOT_REASON="journalctl is not available"
        return 2
    fi
    if [ ! -d "$REBOOT_JOURNAL_DIR" ]; then
        if ! mkdir -p "$REBOOT_JOURNAL_DIR" 2>/dev/null; then
            REBOOT_REASON="cannot create $REBOOT_JOURNAL_DIR"
            return 1
        fi
        log_info "Created $REBOOT_JOURNAL_DIR, where journald keeps a persistent journal"
    fi
    rjp_parent=$(CDPATH='' cd "$REBOOT_JOURNAL_DIR/.." 2>/dev/null && pwd -P) || rjp_parent=/
    rjp_fs=$(path_fs_type "$REBOOT_JOURNAL_DIR" "$REBOOT_MOUNTS" || printf 'unknown\n')
    rjp_parent_fs=$(path_fs_type "$rjp_parent" "$REBOOT_MOUNTS" || printf 'unknown\n')
    case "$rjp_fs|$rjp_parent_fs" in
        tmpfs\|*|ramfs\|*|*\|tmpfs|*\|ramfs)
            reboot_journal_bind "$1"
            case $? in
                0) REBOOT_JOURNAL_MODE=bound ;;
                2)
                    log_info "The journal on $REBOOT_JOURNAL_DIR ($rjp_fs) is not bound to the state directory, $REBOOT_REASON; it is used as persistent, as the image keeps it"
                    REBOOT_JOURNAL_MODE=persistent
                    ;;
                *) return 1 ;;
            esac
            ;;
        *)
            REBOOT_JOURNAL_MODE=persistent
            ;;
    esac
    if ! journalctl --flush >/dev/null 2>&1; then
        REBOOT_REASON="journalctl --flush failed, journald did not move the journal to $REBOOT_JOURNAL_DIR ($rjp_fs)"
        return 1
    fi
    return 0
}

# reboot_mark_boot <test-name> <state-dir>
# Write a marker unique to this arm phase to the kernel log, after making the
# journal persistent with reboot_journal_prepare, then sync the journal and
# confirm that /var/log/journal holds the marker, so a later boot finds this
# boot in the journal by its marker. Stores marker and journal (persistent,
# bound, or why it is not kept). Returns 0 when the marker is on persistent
# storage, 1 when no marker was written and 2 when it was written but the
# journal will not keep it; REBOOT_REASON explains 1 and 2.
reboot_mark_boot() {
    rmb_token=$(reboot_marker_token "$1")
    reboot_journal_prepare "$2"
    rmb_journal=$?
    rmb_why=$REBOOT_REASON
    if ! reboot_write_marker "$rmb_token"; then
        REBOOT_REASON="Could not write a marker to /dev/kmsg"
        return 1
    fi
    reboot_state_set marker "$rmb_token" || return 1
    if [ "$rmb_journal" -ne 0 ]; then
        REBOOT_REASON="The journal is not kept across the reset: $rmb_why"
        reboot_state_set journal "none: $rmb_why" || true
        return 2
    fi
    # journald reads the kernel log asynchronously; --sync writes what it has.
    rmb_try=0
    while [ "$rmb_try" -lt 5 ]; do
        journalctl --sync >/dev/null 2>&1 || true
        if journalctl -D "$REBOOT_JOURNAL_DIR" -k -b 0 --no-pager 2>/dev/null | grep -qF -- "$rmb_token"; then
            reboot_state_set journal "$REBOOT_JOURNAL_MODE" || true
            sync 2>/dev/null || true
            return 0
        fi
        rmb_try=$((rmb_try + 1))
        sleep 1
    done
    REBOOT_REASON="The marker did not reach $REBOOT_JOURNAL_DIR after journalctl --flush and --sync; journald keeps the journal volatile (Storage= in journald.conf)"
    reboot_state_set journal "none: marker not in $REBOOT_JOURNAL_DIR" || true
    return 2
}

# reboot_efi_writable <evidence-dir>
# Make efivarfs writable for a probe operation, remounting it read-write with
# lib_system.sh's efi_try_remount_rw when needed; efi_restore_efivarfs_ro
# undoes that. Returns 1 with REBOOT_REASON when efivarfs is not mounted or
# stays read-only.
reboot_efi_writable() {
    if ! efi_mount_exists; then
        REBOOT_REASON="efivarfs is not mounted at $EFIVARFS_PATH"
        return 1
    fi
    efi_mount_is_rw && return 0
    if ! EFI_REMOUNT_LOG="$1/efivarfs-remount.log" efi_try_remount_rw; then
        REBOOT_REASON="efivarfs at $EFIVARFS_PATH is read-only and could not be remounted read-write"
        return 1
    fi
}

# reboot_efi_probe_arm <evidence-dir>
# Write the testkit probe variable with the attributes efi_pstore uses and
# this boot's ID, through efivarfs (efi_write_raw_variable), so the verify
# phase can tell whether the UEFI variable store keeps runtime writes across
# the reset. Stores efi_probe: written, or rejected/unavailable with the
# reason. Returns 0 when written.
reboot_efi_probe_arm() {
    if ! reboot_efi_writable "$1"; then
        reboot_state_set efi_probe "unavailable: $REBOOT_REASON" || true
        return 1
    fi
    efi_write_raw_variable "$REBOOT_EFI_PROBE_VAR" "$REBOOT_EFI_PROBE_ATTRS" "$(reboot_boot_id)" "$1/efi-probe-write.err"
    repa_rc=$?
    case "$repa_rc" in
        0) reboot_state_set efi_probe written || true ;;
        2) reboot_state_set efi_probe "rejected: the probe variable did not read back: $(cat "$1/efi-probe-write.err" 2>/dev/null)" || true ;;
        *) reboot_state_set efi_probe "rejected: $(cat "$1/efi-probe-write.err" 2>/dev/null)" || true ;;
    esac
    efi_restore_efivarfs_ro || true
    [ "$repa_rc" -eq 0 ]
}

# reboot_efi_probe_remove <evidence-dir>
# Delete the probe variable when this state directory records it as written,
# for an arm phase that did not reset or a verify phase that ends before or
# after checking it. Returns 1 when it could not be deleted.
reboot_efi_probe_remove() {
    [ "$(reboot_state_get efi_probe || true)" = written ] || return 0
    reboot_state_set efi_probe removed || true
    if ! reboot_efi_writable "$1"; then
        log_warn "Could not delete the probe variable $REBOOT_EFI_PROBE_VAR: $REBOOT_REASON"
        return 1
    fi
    reper_rc=0
    if ! efi_remove_variable "$REBOOT_EFI_PROBE_VAR" "$1/efi-probe-remove.err"; then
        log_warn "Could not delete the probe variable $REBOOT_EFI_PROBE_VAR: $(cat "$1/efi-probe-remove.err" 2>/dev/null)"
        reper_rc=1
    fi
    efi_restore_efivarfs_ro || true
    return "$reper_rc"
}

# reboot_efi_probe_verify <evidence-dir>
# Check after the reset whether the probe variable of reboot_efi_probe_arm
# survived with the armed boot's ID, then delete it. Returns 0 when it was
# kept, 1 when it is gone or holds another value, and 2 when it cannot be
# told: the arm phase wrote no probe (rejected or unavailable), efivarfs is
# not mounted now, or the variable is there but cannot be read as text
# (efi_read_text_variable, which needs cat, head and od). REBOOT_REASON explains 1
# and 2.
reboot_efi_probe_verify() {
    repv_state=$(reboot_state_get efi_probe || true)
    if [ "$repv_state" != written ]; then
        REBOOT_REASON="the arm phase wrote no probe variable (${repv_state:-no record})"
        return 2
    fi
    if ! efi_mount_exists; then
        REBOOT_REASON="efivarfs is not mounted at $EFIVARFS_PATH in this boot"
        return 2
    fi
    repv_file=$(efi_variable_file_path "$REBOOT_EFI_PROBE_VAR" 2>/dev/null) || repv_file=""
    repv_name=${REBOOT_EFI_PROBE_VAR#????????-????-????-????-????????????-}
    repv_boot=$(reboot_state_get pre_boot_id || printf 'none')
    if [ -z "$repv_file" ] || [ ! -e "$repv_file" ]; then
        repv_rc=1
        REBOOT_REASON="the probe variable $REBOOT_EFI_PROBE_VAR written in the armed boot is gone"
    elif ! repv_value=$(efi_read_text_variable "$repv_name" "${EFIVARFS_PATH%/}" 2>/dev/null); then
        repv_rc=2
        REBOOT_REASON="the probe variable $repv_file is present but cannot be read as text"
    elif [ "$repv_value" = "$repv_boot" ]; then
        repv_rc=0
    else
        repv_rc=1
        REBOOT_REASON="the probe variable $REBOOT_EFI_PROBE_VAR holds '$repv_value', not the armed boot's ID $repv_boot, so the write of the armed boot was lost"
    fi
    reboot_efi_probe_remove "$1" || true
    return "$repv_rc"
}

# reboot_marker_token <test-name>
# Print a token that is unique to this arm phase.
reboot_marker_token() {
    rmt_id=$(reboot_boot_id | cut -c1-8)
    printf '%s-marker-%s-%s-%s\n' "$1" "${rmt_id:-noid}" "$$" "$(reboot_uptime_seconds)"
}

# reboot_snapshot <output-dir>
# Record the pre-reset boot identity and the inputs that decide what the next
# boot does. Stores pre_boot_id and pre_uptime in the state file.
reboot_snapshot() {
    rs_boot_id=$(reboot_boot_id)
    rs_uptime=$(reboot_uptime_seconds)
    {
        printf 'boot_id=%s\n' "$rs_boot_id"
        printf 'uptime=%s\n' "$rs_uptime"
        printf 'date=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)"
        printf 'cmdline=%s\n' "$(cat /proc/cmdline 2>/dev/null)"
        printf 'kernel_panic=%s\n' "$(cat /proc/sys/kernel/panic 2>/dev/null)"
        printf 'download_mode=%s\n' "$(cat /sys/module/qcom_scm/parameters/download_mode 2>/dev/null)"
        printf 'reboot_mode=%s\n' "$(reboot_kernel_mode_get || true)"
    } >"$1/pre-reset.txt"
    reboot_pstore_list "$1/pstore-before.txt"
    reboot_state_set pre_boot_id "$rs_boot_id" &&
        reboot_state_set pre_uptime "$rs_uptime"
}

# reboot_kernel_mode_get
# Print the reset type the kernel requests from the firmware on a restart or
# a panic (/sys/kernel/reboot/mode: cold, warm, hard, soft or gpio, set at
# boot by reboot=). Returns 1 when the attribute is unavailable.
reboot_kernel_mode_get() {
    [ -r "$REBOOT_KERNEL_MODE_FILE" ] || return 1
    rkmg_mode=$(head -n 1 "$REBOOT_KERNEL_MODE_FILE" 2>/dev/null | tr -d ' \t\r') || return 1
    [ -n "$rkmg_mode" ] || return 1
    printf '%s\n' "$rkmg_mode"
}

# reboot_kernel_mode_set <mode> <error-file>
# Select the reset type of the next restart or panic and confirm it reads
# back. Returns 1 when the write failed (<error-file> holds the errno text)
# and 2 when another value reads back.
reboot_kernel_mode_set() {
    sysfs_attr_write "$REBOOT_KERNEL_MODE_FILE" "$1" "$2" || return 1
    [ "$(reboot_kernel_mode_get || true)" = "$1" ] || return 2
}

# reboot_schedule <delay-seconds> <panic|reboot> <log-file> [reboot-argument]
# Start a detached process that triggers the reset after <delay-seconds>, so
# the caller can publish its result first. panic enables sysrq and triggers a
# crash; reboot requests an orderly reboot, with the optional argument for
# reboot-mode drivers, and falls back to an immediate sysrq reboot when the
# orderly one did not happen within 90 seconds. Returns 1 when the process
# could not be started.
reboot_schedule() {
    case "$1" in
        ''|*[!0-9]*) return 3 ;;
    esac
    case "$2" in
        panic|reboot) ;;
        *) return 3 ;;
    esac
    if command -v setsid >/dev/null 2>&1; then
        setsid sh -c "$REBOOT_TRIGGER_SCRIPT" reboot-trigger "$1" "$2" "${4:-}" </dev/null >>"$3" 2>&1 &
    elif command -v nohup >/dev/null 2>&1; then
        nohup sh -c "$REBOOT_TRIGGER_SCRIPT" reboot-trigger "$1" "$2" "${4:-}" </dev/null >>"$3" 2>&1 &
    else
        return 1
    fi
    REBOOT_TRIGGER_SCHEDULED=1
    reboot_state_set trigger "$2${4:+ $4}" || true
    reboot_state_set trigger_pid "$!" || true
    return 0
}

# reboot_arm_pending <panic|reboot> [reboot-argument]
# Record a reset for reboot_trigger_pending in a later trigger step, instead
# of scheduling it. It counts as the test reset for reboot_arm_finish, so no
# fallback reboot is added. Call it last, just before the arm PASS.
reboot_arm_pending() {
    case "$1" in
        panic|reboot) ;;
        *) return 3 ;;
    esac
    reboot_state_set pending "$1${2:+ $2}" || return 1
    REBOOT_TRIGGER_SCHEDULED=1
}

# reboot_trigger_pending <log-file>
# Trigger, in the foreground, the reset that a passing arm phase of this boot
# recorded with reboot_arm_pending. The record is cleared first, so a rerun
# never resets twice. Returns 2 when nothing is pending (the arm phase did
# not pass, or the target already reset since), and 1 when the reset did not
# happen; it does not return when it did. REBOOT_REASON explains a 1 or 2.
reboot_trigger_pending() {
    rtp_pending=$(reboot_state_get pending || true)
    rtp_status=$(reboot_state_get arm_status || true)
    if [ -z "$rtp_pending" ] || [ "$rtp_status" != PASS ]; then
        REBOOT_REASON="No reset is pending (arm phase: ${rtp_status:-no record})"
        return 2
    fi
    if [ "$(reboot_state_get pre_boot_id || true)" != "$(reboot_boot_id)" ]; then
        REBOOT_REASON="The target already reset since the arm phase"
        return 2
    fi
    reboot_state_set pending "" || return 1
    reboot_state_set trigger "$rtp_pending" || return 1
    # shellcheck disable=SC2086 # Action and optional argument.
    set -- "$1" $rtp_pending
    sh -c "$REBOOT_TRIGGER_SCRIPT" reboot-trigger 2 "$2" "${3:-}" </dev/null >>"$1" 2>&1
    REBOOT_REASON="The $2 reset did not happen, see $1"
    return 1
}

# reboot_arm_finish <PASS|FAIL|SKIP> <message> <log-file>
# Finish an arm phase. When no reset is scheduled and REBOOT_FALLBACK is 1, an
# orderly reboot is scheduled instead, so a following reconnect boot in the
# job still finds the target booting. The status is stored for the verify
# phase and flushed to storage, because a lab power cycle can follow within
# seconds and would otherwise lose the record.
reboot_arm_finish() {
    reboot_state_set arm_status "$1" || true
    reboot_state_set arm_reason "$2" || true
    sync 2>/dev/null || true
    if [ "$REBOOT_TRIGGER_SCHEDULED" -eq 0 ] && [ "$REBOOT_FALLBACK" = 1 ]; then
        if reboot_schedule "$REBOOT_DELAY" reboot "$3"; then
            reboot_state_set trigger fallback-reboot || true
            log_info "The test reset was not triggered, an orderly reboot follows in ${REBOOT_DELAY}s so the next boot step of the job proceeds (--fallback-reboot 0 disables it)"
        else
            log_warn "Could not schedule the fallback reboot, setsid and nohup are unavailable"
        fi
    fi
    test_result_finish "$1" "$2"
}

# reboot_arm_cleanup <evidence-dir>
# Cleanup of an arm phase: when it did not schedule or record the test reset
# (a fallback reboot does not count), delete the UEFI variable probe
# (reboot_efi_probe_remove) and the journal mount unit (reboot_journal_restore),
# because no verify phase of this arm will remove them. Always returns 0.
reboot_arm_cleanup() {
    [ -z "$(reboot_state_get pending || true)" ] || return 0
    case "$(reboot_state_get trigger || true)" in
        ''|fallback-reboot) ;;
        *) return 0 ;;
    esac
    reboot_efi_probe_remove "$1" || true
    reboot_journal_restore || true
    return 0
}

# reboot_verify_load
# Load the arm phase record for a verify phase. Returns 1 when there is no
# record and 2 when the arm phase did not trigger its reset; REBOOT_REASON
# then explains why.
reboot_verify_load() {
    if ! rvl_status=$(reboot_state_get arm_status); then
        REBOOT_REASON="No arm phase record in $REBOOT_STATE_DIR, run --phase arm with the same --state-dir first"
        return 1
    fi
    rvl_trigger=$(reboot_state_get trigger || true)
    case "$rvl_trigger" in
        ''|fallback-reboot)
            REBOOT_REASON="The arm phase did not trigger the reset ($rvl_status: $(reboot_state_get arm_reason || true))"
            return 2
            ;;
    esac
    return 0
}

# reboot_verify_start <reset> <request>
# Common start of a verify phase: load the arm record (reboot_verify_load),
# remove the journal mount unit of the arm phase (reboot_journal_restore),
# finish when the arm phase did not trigger its reset (SKIP when the arm
# phase reported SKIP, otherwise FAIL) and with FAIL when there is no record, then record PASS when this is a new boot ("Linux
# booted again after <reset>") or finish with FAIL ("<request> did not reset
# the target"). Returns only when the verify phase continues.
reboot_verify_start() {
    reboot_verify_load
    rvs_load=$?
    reboot_journal_restore || true
    case "$rvs_load" in
        0) ;;
        2)
            # The arm verdict carries over: a SKIP for an absent feature stays
            # SKIP, an arm phase that failed before the reset stays FAIL.
            case "$(reboot_state_get arm_status || true)" in
                SKIP) test_result_finish SKIP "$REBOOT_REASON" ;;
                *) test_result_finish FAIL "$REBOOT_REASON" ;;
            esac
            ;;
        *) test_result_finish FAIL "$REBOOT_REASON" ;;
    esac
    rvs_pre=$(reboot_state_get pre_boot_id || true)
    reboot_verify_new_boot
    case $? in
        0) test_result_record PASS "Linux booted again after $1 (boot $rvs_pre -> $(reboot_boot_id))" ;;
        1) test_result_finish FAIL "This is still the armed boot $rvs_pre: $2 did not reset the target" ;;
        *) test_result_finish FAIL "The boot ID is unknown, a new boot cannot be confirmed" ;;
    esac
}

# reboot_verify_new_boot
# Return 0 when the running boot differs from the one the arm phase
# recorded, 1 when it is the same boot and 2 when either ID is unknown.
reboot_verify_new_boot() {
    rvnb_pre=$(reboot_state_get pre_boot_id || true)
    rvnb_now=$(reboot_boot_id)
    [ -n "$rvnb_pre" ] && [ -n "$rvnb_now" ] || return 2
    [ "$rvnb_pre" != "$rvnb_now" ]
}

# reboot_previous_boot_log <output-file>
# Save the kernel log of the previous boot from a persistent journal. Returns
# 1 when the journal keeps no previous boot.
reboot_previous_boot_log() {
    command -v journalctl >/dev/null 2>&1 || return 1
    journalctl -k -b -1 --no-pager >"$1" 2>/dev/null || return 1
    [ -s "$1" ] && ! grep -q 'No journal boot entry found\|Specifying boot ID or boot offset has no effect' "$1"
}

# reboot_marker_boot_log <marker> <output-file> [max-boots]
# Find the most recent earlier boot whose persisted kernel log contains
# <marker>, searching up to [max-boots] (default 5) boots back, save its log in
# <output-file> and print its offset: 1 when it is the previous boot, more when
# Linux booted again in between. Returns 1 when no searched boot contains it,
# and 2 when the journal keeps no earlier boot.
reboot_marker_boot_log() {
    command -v journalctl >/dev/null 2>&1 || return 2
    rmbl_n=1
    rmbl_seen=0
    while [ "$rmbl_n" -le "${3:-5}" ]; do
        if journalctl -k -b "-$rmbl_n" --no-pager >"$2" 2>/dev/null && [ -s "$2" ] &&
           ! grep -q 'No journal boot entry found\|Specifying boot ID or boot offset has no effect' "$2"; then
            rmbl_seen=1
            if grep -qF -- "$1" "$2"; then
                printf '%s\n' "$rmbl_n"
                return 0
            fi
        elif [ "$rmbl_seen" -eq 0 ]; then
            return 2
        else
            return 1
        fi
        rmbl_n=$((rmbl_n + 1))
    done
    return 1
}

# reboot_mode_dt_nodes
# Print each enabled runtime DT node of a reboot-mode provider that declares
# reboot modes (mode-<name> properties, Documentation/devicetree/bindings/
# power/reset/reboot-mode.yaml): a *reboot-mode compatible, a PMIC PON
# (qcom,*-pon) or a node named reboot-mode, such as the PSCI one. Other
# bindings use mode-* names for unrelated properties. Returns 1 when there is
# none.
reboot_mode_dt_nodes() {
    rmdn_root=$(dt_runtime_root) || return 1
    rmdn_nodes=$(find "$rmdn_root" -type f -name 'mode-*' 2>/dev/null |
        sed 's#/[^/]*$##' | sort -u |
        while IFS= read -r rmdn_node; do
            rmdn_compat=" $(dt_property_text "$rmdn_node" compatible 2>/dev/null) "
            case "${rmdn_node##*/}|$rmdn_compat" in
                reboot-mode\|*|reboot-mode@*\|*|*reboot-mode\ *|*qcom,*-pon\ *) ;;
                *) continue ;;
            esac
            dt_node_enabled "$rmdn_node" && printf '%s\n' "$rmdn_node"
        done)
    [ -n "$rmdn_nodes" ] || return 1
    printf '%s\n' "$rmdn_nodes"
}

# reboot_mode_dt_names <node-dir>
# Print the reboot mode names a DT node declares, one per line.
reboot_mode_dt_names() {
    for rmdnm_prop in "$1"/mode-*; do
        [ -f "$rmdnm_prop" ] || continue
        rmdnm_name=${rmdnm_prop##*/}
        printf '%s\n' "${rmdnm_name#mode-}"
    done
}

# reboot_mode_class_modes <driver-name>
# Print the modes /sys/class/reboot-mode/<driver-name>/reboot_modes lists, one
# per line. Returns 1 when the class device is absent.
reboot_mode_class_modes() {
    [ -r "/sys/class/reboot-mode/$1/reboot_modes" ] || return 1
    rmcm_modes=$(cat "/sys/class/reboot-mode/$1/reboot_modes" 2>/dev/null) || rmcm_modes=""
    printf '%s\n' "$rmcm_modes" | tr ' ' '\n' | sed '/^$/d'
}

# reboot_mode_unbound_reason <device-dir> <kernel-log>
# Print why the reboot-mode provider device <device-dir> has no driver. The
# PSCI reboot-mode node becomes an auxiliary device of the PSCI firmware
# driver (arm-psci.psci-reboot-mode.N), served only when
# CONFIG_PSCI_REBOOT_MODE is built, so its state is reported; other providers
# go through device_unbound_reason with the debugfs deferral list, <kernel-log>
# and a bound platform device whose modalias resolves as the control for its
# driver lookup (device_driver_control_device). Always returns 0.
reboot_mode_unbound_reason() {
    rmur_deferred=/sys/kernel/debug/devices_deferred
    if rmur_root=$(socinfra_debugfs_root 2>/dev/null); then
        rmur_deferred="$rmur_root/devices_deferred"
    fi
    rmur_ctl=$(device_driver_control_device 2>/dev/null) || rmur_ctl=""
    rmur_why=$(device_unbound_reason "$1" "$2" "$rmur_ctl" "$rmur_deferred" 2>/dev/null) ||
        rmur_why="unknown the device directory cannot be read"
    case "${1##*/}" in
        arm-psci.psci-reboot-mode.*)
            rmur_cfg=$(kernel_config_state_text CONFIG_PSCI_REBOOT_MODE)
            case "$rmur_cfg" in
                y|m)
                    printf 'the PSCI reboot-mode driver is built (CONFIG_PSCI_REBOOT_MODE=%s) but did not bind: %s\n' \
                        "$rmur_cfg" "$rmur_why"
                    ;;
                *)
                    printf 'no PSCI reboot-mode driver serves it, CONFIG_PSCI_REBOOT_MODE=%s\n' "$rmur_cfg"
                    ;;
            esac
            ;;
        *)
            case "$rmur_why" in
                deferred\ *) printf 'its probe is deferred: %s\n' "${rmur_why#deferred }" ;;
                probe-failed\ *) printf 'its probe failed: %s\n' "${rmur_why#probe-failed }" ;;
                driver-not-bound\ *) printf 'the image has a driver for it (%s) that is not bound and logged no probe failure\n' "${rmur_why#driver-not-bound }" ;;
                no-driver\ *) printf 'the image has no driver for its modalias %s\n' "${rmur_why#no-driver }" ;;
                bound\ *) printf 'it is now bound to %s\n' "${rmur_why#bound }" ;;
                *) printf 'its driver cannot be resolved: %s\n' "${rmur_why#unknown }" ;;
            esac
            ;;
    esac
    return 0
}

# ---- Power-off validation ----
#
# A power-off suite arms in one step (reboot_state_init, then
# shutdown_capture_install and its own state), powers the board off in a
# last trigger step (shutdown_trigger) and judges the shutdown after the lab
# power-cycled the board (shutdown_verify_load, shutdown_prev_evidence and
# shutdown_current_boot_log). The arm state keys are mode, boot_id, capture,
# dry_run, fs_type, fs_dev and state (armed, triggered, aborted or timeout).

# Previous-boot lines of an orderly power-off, failed or timed-out stop jobs,
# filesystem recovery in the next boot and the kernel's last power-off line.
SHUTDOWN_ORDER_RE='Reached target[^[]*Power-?[ ]?Off|Starting[^[]*Power-?[ ]?Off|poweroff\.target|systemd-shutdown\['
SHUTDOWN_STOPFAIL_RE='Timed out stopping|Stopping timed out|Failed unmounting|Failed to unmount|Failed deactivating|Failed to stop|\[FAILED\]|stop-sigterm.*timed out|stop-sigkill|Failed with result .timeout'
SHUTDOWN_FS_RE='EXT4-fs \([^)]*\): (recovery complete|orphan cleanup on readonly fs|[0-9]+ orphan inodes? deleted|[0-9]+ truncates? cleaned up)|recovering journal|not cleanly unmounted|run fsck'
SHUTDOWN_POWERDOWN_RE='reboot: Power down'
SHUTDOWN_REASON=""

# shutdown_capture_paths
# Set SHUTDOWN_CAPTURE_SCRIPT, SHUTDOWN_CAPTURE_JOURNAL and
# SHUTDOWN_CAPTURE_JOBS below REBOOT_STATE_DIR (set by reboot_state_init).
# shellcheck disable=SC2034 # Read by the caller.
shutdown_capture_paths() {
    SHUTDOWN_CAPTURE_SCRIPT="$REBOOT_STATE_DIR/shutdown-capture.sh"
    SHUTDOWN_CAPTURE_JOURNAL="$REBOOT_STATE_DIR/shutdown-journal.log"
    SHUTDOWN_CAPTURE_JOBS="$REBOOT_STATE_DIR/shutdown-jobs.log"
}

# shutdown_capture_install <unit-dir> <unit> <writer>
# Write the capture script and install it as the ExecStop of a late shutdown
# hook (systemd_shutdown_hook_install). At power-off it saves the journal
# from the cursor shutdown_trigger stored, and the queued systemd jobs, once
# every normal service stopped, and records capture_boot_id, capture_uptime,
# capture_journal_rc and capture_jobs_rc in the arm state. It writes nothing
# unless this boot was armed and triggered, so a manual stop or another
# shutdown leaves no capture. <writer> names the suite in the script. Returns
# 1 with SHUTDOWN_REASON when it cannot be installed.
shutdown_capture_install() {
    shutdown_capture_paths
    if ! cat >"$SHUTDOWN_CAPTURE_SCRIPT" <<EOF
#!/bin/sh
# Written by $3 (arm phase), ExecStop of $2.
f='$REBOOT_STATE_FILE'
get() { sed -n "s/^\$1=//p" "\$f" 2>/dev/null | tail -n 1; }
[ "\$(get state)" = triggered ] || exit 0
cur=\$(tr -d ' \t\r\n' </proc/sys/kernel/random/boot_id 2>/dev/null)
[ -n "\$cur" ] && [ "\$(get boot_id)" = "\$cur" ] || exit 0
up=\$(cut -d' ' -f1 /proc/uptime 2>/dev/null)
t=""
timeout 20 true >/dev/null 2>&1 && t="timeout 20"
c=\$(get cursor)
if [ -n "\$c" ]; then
    \$t journalctl --no-pager -q --after-cursor="\$c" -o short-monotonic >'$SHUTDOWN_CAPTURE_JOURNAL.tmp' 2>'$SHUTDOWN_CAPTURE_JOURNAL.err'
else
    \$t journalctl --no-pager -q -b -o short-monotonic >'$SHUTDOWN_CAPTURE_JOURNAL.tmp' 2>'$SHUTDOWN_CAPTURE_JOURNAL.err'
fi
jrc=\$?
mv -f '$SHUTDOWN_CAPTURE_JOURNAL.tmp' '$SHUTDOWN_CAPTURE_JOURNAL'
printf 'capture_boot_id=%s\ncapture_uptime=%s\ncapture_journal_rc=%s\n' "\$cur" "\$up" "\$jrc" >>"\$f"
sync
\$t systemctl list-jobs --no-legend --no-pager >'$SHUTDOWN_CAPTURE_JOBS' 2>'$SHUTDOWN_CAPTURE_JOBS.err'
printf 'capture_jobs_rc=%s\n' "\$?" >>"\$f"
sync
exit 0
EOF
    then
        SHUTDOWN_REASON="cannot write the capture script $SHUTDOWN_CAPTURE_SCRIPT"
        return 1
    fi
    if ! systemd_shutdown_hook_install "$1" "$2" "$REBOOT_STATE_DIR" "$(command -v sh)" "$SHUTDOWN_CAPTURE_SCRIPT"; then
        SHUTDOWN_REASON="cannot install the late shutdown capture unit $1/$2: $SYSTEMD_SHUTDOWN_HOOK_REASON"
        return 1
    fi
    return 0
}

# shutdown_disarm <unit-dir>
# Remove the capture unit the arm state names, the capture files and the arm
# state, and flush. Always returns 0.
shutdown_disarm() {
    shutdown_capture_paths
    sdd_unit=$(reboot_state_get capture 2>/dev/null || true)
    if [ -n "$sdd_unit" ] && [ "$sdd_unit" != none ]; then
        systemd_shutdown_hook_remove "$1" "$sdd_unit" || log_warn "cannot remove $1/$sdd_unit"
    fi
    rm -f "$REBOOT_STATE_FILE" "$SHUTDOWN_CAPTURE_SCRIPT" "$SHUTDOWN_CAPTURE_JOURNAL" \
        "$SHUTDOWN_CAPTURE_JOURNAL.err" "$SHUTDOWN_CAPTURE_JOBS" "$SHUTDOWN_CAPTURE_JOBS.err"
    sync
    return 0
}

# shutdown_trigger <command> <wait-seconds> <marker-prefix> <res-file>
# Power the board off with <command> from an armed boot. The journal cursor,
# a kernel log mark and the uptime are stored first (state triggered), so
# every later line of every evidence source is after the trigger. A signal
# from the power-off sequence removes <res-file> and exits 0, because it is
# the expected outcome. Does not return when the board powers off. Returns 1
# with SHUTDOWN_REASON when the board is still running <wait-seconds> later
# (state timeout), and 2 when the arm state cannot be updated.
shutdown_trigger() {
    sdt_cursor=""
    if command -v journalctl >/dev/null 2>&1; then
        sdt_cursor=$(journalctl -q -n 1 --show-cursor -o cat --no-pager 2>/dev/null | sed -n 's/^-- cursor: //p' | tail -n 1)
    fi
    sdt_mark=$(reboot_marker_token "$3")
    if ! reboot_write_marker "$sdt_mark"; then
        sdt_mark=""
    fi
    sdt_up=$(awk '{ print $1 }' /proc/uptime 2>/dev/null || true)
    log_info "Trigger window: uptime=${sdt_up:-unknown}s kernel log mark=${sdt_mark:-none (no writable /dev/kmsg)} journal cursor=${sdt_cursor:-none}"
    if ! { reboot_state_set cursor "$sdt_cursor" &&
           reboot_state_set marker "$sdt_mark" &&
           reboot_state_set trigger_uptime "$sdt_up" &&
           reboot_state_set state triggered; }; then
        SHUTDOWN_REASON="cannot update the arm state $REBOOT_STATE_FILE"
        return 2
    fi
    sync
    SHUTDOWN_RES_FILE="$4"
    trap 'log_info "Trigger: stopped by the power-off sequence"; rm -f "$SHUTDOWN_RES_FILE"; exit 0' HUP INT TERM
    log_info "Triggering power-off: $1 (boot_id=$(reboot_boot_id))"
    # shellcheck disable=SC2086 # The command and its arguments.
    $1
    sdt_rc=$?
    log_info "Trigger command returned rc=$sdt_rc, waiting up to ${2}s for power-off"
    sdt_i=0
    while [ "$sdt_i" -lt "$2" ]; do
        sleep 1
        sdt_i=$((sdt_i + 1))
    done
    SHUTDOWN_REASON="board still running ${2}s after '$1' (rc=$sdt_rc)"
    reboot_state_set reason "$SHUTDOWN_REASON" || true
    reboot_state_set state timeout || log_warn "cannot record the power-off timeout in $REBOOT_STATE_FILE"
    sync
    return 1
}

# shutdown_verify_load <evidence-dir> <unit-dir>
# Load the arm state for a verify phase into SV_MODE, SV_BOOT, SV_STATE,
# SV_REASON, SV_CAPTURE, SV_MARK, SV_UP, SV_FS, SV_DEV, SV_DRY, SV_CAP_BOOT,
# SV_CAP_UP and SV_CAP_RC, copy the state and capture files into
# <evidence-dir>, then disarm (shutdown_disarm), so every outcome consumes
# the arm. Returns 2 when there is no arm state and 1 when <evidence-dir>
# cannot be created (the arm is consumed either way, except for a 2).
# shellcheck disable=SC2034 # SV_* values are read by the caller.
shutdown_verify_load() {
    [ -s "$REBOOT_STATE_FILE" ] || return 2
    SV_MODE=$(reboot_state_get mode 2>/dev/null || true)
    SV_BOOT=$(reboot_state_get boot_id 2>/dev/null || true)
    SV_STATE=$(reboot_state_get state 2>/dev/null || true)
    SV_REASON=$(reboot_state_get reason 2>/dev/null || true)
    SV_CAPTURE=$(reboot_state_get capture 2>/dev/null || true)
    SV_MARK=$(reboot_state_get marker 2>/dev/null || true)
    SV_UP=$(reboot_state_get trigger_uptime 2>/dev/null || true)
    SV_FS=$(reboot_state_get fs_type 2>/dev/null || true)
    SV_DEV=$(reboot_state_get fs_dev 2>/dev/null || true)
    SV_DRY=$(reboot_state_get dry_run 2>/dev/null || true)
    SV_CAP_BOOT=$(reboot_state_get capture_boot_id 2>/dev/null || true)
    SV_CAP_UP=$(reboot_state_get capture_uptime 2>/dev/null || true)
    SV_CAP_RC=$(reboot_state_get capture_journal_rc 2>/dev/null || true)
    shutdown_capture_paths
    if ! mkdir -p "$1" 2>/dev/null || [ ! -w "$1" ]; then
        shutdown_disarm "$2"
        return 1
    fi
    for svl_f in "$REBOOT_STATE_FILE" "$SHUTDOWN_CAPTURE_JOURNAL" "$SHUTDOWN_CAPTURE_JOURNAL.err" \
        "$SHUTDOWN_CAPTURE_JOBS" "$SHUTDOWN_CAPTURE_JOBS.err"; do
        if [ -f "$svl_f" ]; then
            cp "$svl_f" "$1/" 2>/dev/null || true
        fi
    done
    shutdown_disarm "$2"
    return 0
}

# shutdown_prev_evidence <evidence-dir> [previous-boot-log]
# Collect the previous boot's lines after the trigger, from the SV_* state
# of shutdown_verify_load, into <evidence-dir>/shutdown.log, with the
# console part also in <evidence-dir>/console.log. Sources: [previous-boot-log]
# when given, else a pstore console record holding the trigger mark; then
# the capture journal when the capture ran on the armed boot, else a
# persistent journal of the armed boot. Sets SHUTDOWN_EV_CAP (1 when the
# capture ran on the armed boot), SHUTDOWN_EV_CAP_FAILED (1 when its
# journalctl failed), SHUTDOWN_EV_JOURNAL (1 when a journal is included),
# SHUTDOWN_EV_CONSOLE (1 when a console source was selected),
# SHUTDOWN_EV_LINES and SHUTDOWN_EV_SRC, and logs them.
# shellcheck disable=SC2034 # SHUTDOWN_EV_* values are read by the caller.
shutdown_prev_evidence() {
    sdpe_ws="$1/shutdown.log"
    sdpe_console="$1/console.log"
    : >"$sdpe_ws"
    : >"$sdpe_console"
    SHUTDOWN_EV_SRC=""
    SHUTDOWN_EV_CONSOLE=0
    SHUTDOWN_EV_JOURNAL=0
    SHUTDOWN_EV_CAP=0
    SHUTDOWN_EV_CAP_FAILED=0
    if [ -n "$SV_CAP_BOOT" ] && [ "$SV_CAP_BOOT" = "$SV_BOOT" ]; then
        SHUTDOWN_EV_CAP=1
    fi
    if [ -n "${2:-}" ]; then
        if [ -r "$2" ]; then
            SHUTDOWN_EV_CONSOLE=1
            log_lines_after_mark "$2" "$SV_MARK" "$SV_UP" >>"$sdpe_console" || cat "$2" >>"$sdpe_console"
            SHUTDOWN_EV_SRC="file:$2"
        fi
    elif [ -n "$SV_MARK" ]; then
        # Only a console record holding this trigger's mark is from this power-off.
        for sdpe_rec in $(reboot_pstore_find "$SV_MARK" console || true); do
            SHUTDOWN_EV_CONSOLE=1
            tr -d '\000' <"$sdpe_rec" >"$1/pstore-console.tmp" 2>/dev/null
            log_lines_after_mark "$1/pstore-console.tmp" "$SV_MARK" >>"$sdpe_console" || true
            SHUTDOWN_EV_SRC="$SHUTDOWN_EV_SRC pstore:$sdpe_rec"
        done
        rm -f "$1/pstore-console.tmp"
    fi
    if [ "$SHUTDOWN_EV_CAP" -eq 1 ] && [ "$SV_CAP_RC" = 0 ]; then
        log_lines_after_mark "$1/shutdown-journal.log" "$SV_MARK" "$SV_UP" >>"$sdpe_ws" ||
            cat "$1/shutdown-journal.log" >>"$sdpe_ws"
        SHUTDOWN_EV_JOURNAL=1
        SHUTDOWN_EV_SRC="$SHUTDOWN_EV_SRC capture-journal"
    elif [ "$SHUTDOWN_EV_CAP" -eq 1 ]; then
        SHUTDOWN_EV_CAP_FAILED=1
        log_file_with_label_escaped CAPTURE_ERR "$1/shutdown-journal.log.err" 10
    elif [ -z "${2:-}" ] && command -v journalctl >/dev/null 2>&1; then
        # A persistent journal, when the image (or a bind) keeps one.
        if [ -n "$SV_MARK" ] && sdpe_off=$(reboot_marker_boot_log "$SV_MARK" "$1/journal-prev-kernel.log"); then
            journalctl --no-pager -q -b "-$sdpe_off" -o short-monotonic >"$1/journal-prev.log" 2>/dev/null || true
        else
            journalctl --no-pager -q -b "$(printf '%s' "$SV_BOOT" | tr -d '-')" -o short-monotonic >"$1/journal-prev.log" 2>/dev/null || true
        fi
        if [ -s "$1/journal-prev.log" ]; then
            log_lines_after_mark "$1/journal-prev.log" "$SV_MARK" "$SV_UP" >>"$sdpe_ws" ||
                cat "$1/journal-prev.log" >>"$sdpe_ws"
            SHUTDOWN_EV_JOURNAL=1
            SHUTDOWN_EV_SRC="$SHUTDOWN_EV_SRC journal"
        else
            log_info "No persistent journal of boot $SV_BOOT"
        fi
    fi
    cat "$sdpe_console" >>"$sdpe_ws"
    SHUTDOWN_EV_LINES=$(awk 'END { print NR }' "$sdpe_ws")
    log_info "Previous-boot evidence after the trigger: capture=$SHUTDOWN_EV_CAP (journal rc=${SV_CAP_RC:-none}) sources='${SHUTDOWN_EV_SRC# }' lines=$SHUTDOWN_EV_LINES (mark=${SV_MARK:-none} trigger_uptime=${SV_UP:-unknown})"
    tail -n 15 "$sdpe_ws" >"$1/shutdown-tail.log"
    log_file_with_label_escaped PREV "$1/shutdown-tail.log"
    return 0
}

# shutdown_current_boot_log <output-file> [boot-log]
# Save the current boot's kernel log and journal, or [boot-log] when given,
# in <output-file>, filter the filesystem recovery lines (SHUTDOWN_FS_RE)
# into <output-file>.fs and log both counts. Returns 0 when the log reaches
# the boot banner, 1 when it does not.
shutdown_current_boot_log() {
    sdcb_rc=0
    if [ -n "${2:-}" ]; then
        cat "$2" >"$1" 2>/dev/null
    else
        kernel_boot_log_capture "$1" || sdcb_rc=1
        if command -v journalctl >/dev/null 2>&1; then
            journalctl --no-pager -q -b 0 -o short-monotonic >>"$1" 2>/dev/null
        fi
    fi
    grep -E "$SHUTDOWN_FS_RE" "$1" 2>/dev/null | sort -u >"$1.fs"
    log_info "Current-boot log for the filesystem check: $(awk 'END { print NR }' "$1") lines, reaches the boot banner: $([ "$sdcb_rc" -eq 0 ] && echo yes || echo no)"
    if [ -s "$1.fs" ]; then
        log_file_with_label_escaped FSRECOVERY "$1.fs" 30
    fi
    return "$sdcb_rc"
}
