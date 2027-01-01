#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# shellcheck disable=SC2034 # outputs are read by the suites
#
# Helpers for the OSTree booted-deployment suites. Every input path can be
# overridden through the environment so the host test can use fixtures:
#   OSTREE_CMD, OSTREE_BOOTED_FILE, OSTREE_CMDLINE_FILE, OSTREE_OS_RELEASE,
#   OSTREE_MOUNTS_FILE, OSTREE_REPO_DIR, OSTREE_SYSROOT_DIR, OSTREE_BOOT_LOADER_LINK

OSTREE_CMD="${OSTREE_CMD:-ostree}"
OSTREE_BOOTED_FILE="${OSTREE_BOOTED_FILE:-/run/ostree-booted}"
OSTREE_CMDLINE_FILE="${OSTREE_CMDLINE_FILE:-/proc/cmdline}"
OSTREE_OS_RELEASE="${OSTREE_OS_RELEASE:-/etc/os-release}"
OSTREE_MOUNTS_FILE="${OSTREE_MOUNTS_FILE:-/proc/self/mounts}"
OSTREE_REPO_DIR="${OSTREE_REPO_DIR:-/sysroot/ostree/repo}"
OSTREE_SYSROOT_DIR="${OSTREE_SYSROOT_DIR:-/sysroot}"
OSTREE_BOOT_LOADER_LINK="${OSTREE_BOOT_LOADER_LINK:-}"

# ostree_prereq
# Return 0 when booted from OSTree and the ostree binary exists (OSTREE_BIN
# is set), 10 when /run/ostree-booted is absent, 11 when ostree is missing.
ostree_prereq() {
    if [ ! -e "$OSTREE_BOOTED_FILE" ]; then
        return 10
    fi
    OSTREE_BIN=$(command -v "$OSTREE_CMD" 2>/dev/null) || OSTREE_BIN=""
    if [ -z "$OSTREE_BIN" ]; then
        return 11
    fi
    return 0
}

# ostree_prereq_or_skip: finish SKIP with the exact missing prerequisite.
ostree_prereq_or_skip() {
    ostree_prereq
    opos_rc=$?
    case "$opos_rc" in
        0) log_info "OSTree-booted system, ostree binary: $OSTREE_BIN" ;;
        10) test_result_finish SKIP "not an OSTree-booted system: $OSTREE_BOOTED_FILE is absent" ;;
        *) test_result_finish SKIP "ostree command '$OSTREE_CMD' not found in PATH" ;;
    esac
}

# ostree_run_status <outfile> [timeout-s] [poll-interval-s]
# Run "ostree admin status" bounded, store stdout+stderr in <outfile> and
# echo it to the console. Sets OSTREE_RC, OSTREE_TIMED_OUT and OSTREE_STATUS_MS,
# the command's own duration in ms (taken before any logging, empty without a
# monotonic clock). [poll-interval-s], a fraction such as 0.01, is the
# run_with_bounded_timeout poll interval (BOUNDED_TIMEOUT_POLL_INTERVAL), so a
# timed call is not held for a whole one-second poll. Returns OSTREE_RC.
ostree_run_status() {
    ors_out="$1"
    ors_to="${2:-30}"
    ors_poll="${3:-}"
    BOUNDED_TIMEOUT_EXPIRED=0
    OSTREE_STATUS_MS=""
    # A prefix assignment on a function call may persist in POSIX sh, so the
    # caller's poll interval is saved and restored explicitly.
    ors_poll_set=${BOUNDED_TIMEOUT_POLL_INTERVAL+x}
    ors_poll_saved="${BOUNDED_TIMEOUT_POLL_INTERVAL-}"
    [ -n "$ors_poll" ] && BOUNDED_TIMEOUT_POLL_INTERVAL="$ors_poll"
    log_info "run: $OSTREE_BIN admin status (timeout ${ors_to}s, poll ${BOUNDED_TIMEOUT_POLL_INTERVAL:-1}s, output $ors_out)"
    ors_t0=$(get_monotonic_ms 2>/dev/null || true)
    run_with_bounded_timeout "$ors_to" "$OSTREE_BIN" admin status >"$ors_out" 2>&1
    OSTREE_RC=$?
    ors_t1=$(get_monotonic_ms 2>/dev/null || true)
    if [ -n "$ors_poll_set" ]; then
        BOUNDED_TIMEOUT_POLL_INTERVAL="$ors_poll_saved"
    else
        unset BOUNDED_TIMEOUT_POLL_INTERVAL
    fi
    OSTREE_TIMED_OUT="$BOUNDED_TIMEOUT_EXPIRED"
    case "$ors_t0$ors_t1" in
        ''|*[!0-9]*) ;;
        *) OSTREE_STATUS_MS=$((ors_t1 - ors_t0)) ;;
    esac
    log_info "ostree admin status exit=$OSTREE_RC timed_out=$OSTREE_TIMED_OUT"
    log_file_with_label "OSTREE-ADMIN-STATUS" "$ors_out"
    return "$OSTREE_RC"
}

# ostree_parse_status <file>
# The booted deployment is the entry whose line starts with "* ". Sets
# OSTREE_BOOTED_COUNT, OSTREE_BOOTED_OS, OSTREE_BOOTED_ID (checksum.serial),
# OSTREE_BOOTED_CSUM, OSTREE_BOOTED_SERIAL, OSTREE_BOOTED_VERSION.
ostree_parse_status() {
    ops_line=$(awk '
        /^\* / { n++; if (n == 1) { os = $2; id = $3; inb = 1 } else { inb = 0 }; next }
        /^[^ ]/ || /^  [^ ]/ { inb = 0 }
        inb == 1 && /^ +[Vv]ersion:/ { sub(/^ +[Vv]ersion: */, ""); ver = $0; inb = 2 }
        END { printf "%d|%s|%s|%s\n", n, os, id, ver }
    ' "$1" 2>/dev/null)
    # ops_line is "count|os|id|version"; only the version may be empty or hold spaces.
    OSTREE_BOOTED_COUNT="${ops_line%%|*}"
    ops_rest="${ops_line#*|}"
    OSTREE_BOOTED_OS="${ops_rest%%|*}"
    ops_rest="${ops_rest#*|}"
    OSTREE_BOOTED_ID="${ops_rest%%|*}"
    OSTREE_BOOTED_VERSION="${ops_rest#*|}"
    OSTREE_BOOTED_COUNT="${OSTREE_BOOTED_COUNT:-0}"
    OSTREE_BOOTED_CSUM=""
    OSTREE_BOOTED_SERIAL=""
    case "$OSTREE_BOOTED_ID" in
        *.*)
            OSTREE_BOOTED_CSUM="${OSTREE_BOOTED_ID%.*}"
            OSTREE_BOOTED_SERIAL="${OSTREE_BOOTED_ID##*.}"
            ;;
    esac
    log_info "parsed: booted_count=$OSTREE_BOOTED_COUNT os=$OSTREE_BOOTED_OS id=$OSTREE_BOOTED_ID version='$OSTREE_BOOTED_VERSION'"
}

# ostree_karg_path: print the value of the ostree= kernel argument.
ostree_karg_path() {
    tr ' ' '\n' <"$OSTREE_CMDLINE_FILE" 2>/dev/null | sed -n 's/^ostree=//p' | head -n 1
}

# ostree_karg_bootversion <ostree=-path>: print N of /ostree/boot.N/..., or
# nothing when the path has another form.
ostree_karg_bootversion() {
    okb_v="${1#/ostree/boot.}"
    [ "$okb_v" = "$1" ] && return 0
    okb_v="${okb_v%%/*}"
    case "$okb_v" in
        ''|*[!0-9]*) return 0 ;;
    esac
    printf '%s\n' "$okb_v"
}

# ostree_current_bootversion
# Read the current boot version the way ostree does (read_current_bootversion
# in ostree-sysroot.c): the boot/loader symlink targets loader.0 or loader.1,
# and a missing link means boot version 0. Tries OSTREE_BOOT_LOADER_LINK,
# else $OSTREE_SYSROOT_DIR/boot/loader then /boot/loader. Sets
# OSTREE_CUR_BOOTVERSION (empty when the link target is invalid) and
# OSTREE_LOADER_EVIDENCE (what was read).
ostree_current_bootversion() {
    OSTREE_CUR_BOOTVERSION=""
    OSTREE_LOADER_EVIDENCE=""
    if [ -n "$OSTREE_BOOT_LOADER_LINK" ]; then
        ocb_links="$OSTREE_BOOT_LOADER_LINK"
    else
        ocb_links="$OSTREE_SYSROOT_DIR/boot/loader /boot/loader"
    fi
    for ocb_link in $ocb_links; do
        if [ -L "$ocb_link" ]; then
            ocb_target=$(readlink "$ocb_link" 2>/dev/null)
            OSTREE_LOADER_EVIDENCE="$ocb_link -> $ocb_target"
            case "$ocb_target" in
                loader.0) OSTREE_CUR_BOOTVERSION=0 ;;
                loader.1) OSTREE_CUR_BOOTVERSION=1 ;;
            esac
            return 0
        fi
        if [ -e "$ocb_link" ]; then
            OSTREE_LOADER_EVIDENCE="$ocb_link exists but is not a symlink"
            return 0
        fi
    done
    OSTREE_CUR_BOOTVERSION=0
    OSTREE_LOADER_EVIDENCE="no boot/loader symlink at $ocb_links: boot version 0, as ostree assumes"
}

# ostree_status_lists_deployment <status-file> <checksum.serial>
# Return 0 when admin status lists <checksum.serial> as a non-staged
# deployment, booted ("* os id") or not ("  os id"). A staged deployment
# writes no bootlinks before shutdown finalization, so it does not count.
ostree_status_lists_deployment() {
    awk -v id="$2" '
        /\((staged|finalization locked)\)/ { next }
        /^\* / && $3 == id { f = 1 }
        /^  [^ ]/ && $2 == id { f = 1 }
        END { exit !f }
    ' "$1" 2>/dev/null
}

# ostree_find_bootlink <dir> <checksum.serial>
# Log every bootlink in <dir> (/ostree/boot.N/<os>/<bootcsum>) with its target
# and set OSTREE_BOOTLINK_MATCH to the one that resolves to deployment
# <checksum.serial>. Returns 1 when none does.
ostree_find_bootlink() {
    OSTREE_BOOTLINK_MATCH=""
    for ofb_link in "$1"/*; do
        [ -L "$ofb_link" ] || continue
        log_info "bootlink: $(ls -ld "$ofb_link" 2>&1)"
        ofb_res=$(readlink -f "$ofb_link" 2>/dev/null) || continue
        if [ "${ofb_res##*/}" = "$2" ]; then
            OSTREE_BOOTLINK_MATCH="$ofb_link"
        fi
    done
    [ -n "$OSTREE_BOOTLINK_MATCH" ]
}

# ostree_os_release_field <KEY>: print the unquoted value.
ostree_os_release_field() {
    sed -n "s/^$1=//p" "$OSTREE_OS_RELEASE" 2>/dev/null | head -n 1 | sed "s/^[\"']//; s/[\"']\$//"
}

# ostree_mount_options <path>
# Print "<mountpoint> <options> <fstype>" of the longest mount-point prefix of <path>.
ostree_mount_options() {
    awk -v p="$1" '
        { m = $2; if (p == m || m == "/" || index(p, m "/") == 1) {
            if (length(m) >= best) { best = length(m); mp = m; opt = $4; ft = $3 } } }
        END { if (mp != "") print mp, opt, ft }
    ' "$OSTREE_MOUNTS_FILE" 2>/dev/null
}

# ostree_opts_have_ro <options>: return 0 when the "ro" token is present.
ostree_opts_have_ro() {
    case ",$1," in
        *,ro,*) return 0 ;;
    esac
    return 1
}
