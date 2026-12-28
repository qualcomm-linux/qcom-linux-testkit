#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Helpers shared by the ADSP_Remoteproc_Sysfs_* suites. ADSP_RPROC_ROOT
# overrides the remoteproc class directory (default /sys/class/remoteproc).

# arp_discover <outfile>
# Write one "path|name|firmware|state" line per remoteproc whose name or
# firmware contains "adsp" (case-insensitive). Returns 0 when one or more
# instances exist, 1 when none, 2 when the class directory is absent.
arp_discover() {
    arp_out="$1"
    arp_root="${ADSP_RPROC_ROOT:-/sys/class/remoteproc}"
    : >"$arp_out" || return 2
    [ -d "$arp_root" ] || return 2
    for arp_p in "$arp_root"/remoteproc*; do
        [ -d "$arp_p" ] || continue
        arp_n=$(arp_read "$arp_p" name)
        arp_f=$(arp_read "$arp_p" firmware)
        arp_s=$(arp_read "$arp_p" state)
        case "$(printf '%s %s' "$arp_n" "$arp_f" | tr '[:upper:]' '[:lower:]')" in
            *adsp*) printf '%s|%s|%s|%s\n' "$arp_p" "$arp_n" "$arp_f" "$arp_s" >>"$arp_out" ;;
        esac
    done
    [ -s "$arp_out" ]
}

# arp_read <instance-dir> <attribute>
# Print the first line of the attribute, empty when unreadable.
arp_read() {
    arp_line=""
    if [ -r "$1/$2" ]; then
        IFS= read -r arp_line <"$1/$2" 2>/dev/null || true
    fi
    printf '%s\n' "$arp_line"
}

# arp_write <instance-dir> <attribute> <value>
# Write value plus newline. Sets ARP_RC to the write status and ARP_ERR to the
# first line of the shell/kernel error text (strerror of the errno).
arp_write() {
    arp_errf="${ARP_TMPDIR:-${TMPDIR:-/tmp}}/arp_err.$$.${ARP_TAG:-0}"
    { printf '%s\n' "$3" >"$1/$2"; } 2>"$arp_errf"
    ARP_RC=$?
    ARP_ERR=""
    if [ -s "$arp_errf" ]; then
        IFS= read -r ARP_ERR <"$arp_errf" || true
    fi
    rm -f "$arp_errf"
    return "$ARP_RC"
}

# arp_err_is <einval|ebusy>
# True when ARP_ERR carries the strerror text for the named errno.
arp_err_is() {
    case "$1:$ARP_ERR" in
        einval:*[Ii]nvalid\ argument*) return 0 ;;
        ebusy:*[Bb]usy*) return 0 ;;
    esac
    return 1
}

# arp_owner_writable <instance-dir> <attribute>
# True when the attribute mode grants write to its owner (sysfs_read_only
# remoteprocs expose 0444, and root bypasses test -w).
arp_owner_writable() {
    [ -e "$1/$2" ] || return 1
    [ -n "$(find "$1/$2" -maxdepth 0 -perm -200 2>/dev/null)" ]
}

# arp_state_valid <state>
arp_state_valid() {
    case "$1" in
        offline|suspended|running|crashed|attached|detached|invalid) return 0 ;;
    esac
    return 1
}
