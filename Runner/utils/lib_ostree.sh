#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# shellcheck disable=SC2034 # outputs are read by the suites
#
# Helpers for the OSTree booted-deployment suites. Every input path can be
# overridden through the environment so the host test can use fixtures:
#   OSTREE_CMD, OSTREE_BOOTED_FILE, OSTREE_CMDLINE_FILE, OSTREE_OS_RELEASE,
#   OSTREE_MOUNTS_FILE, OSTREE_REPO_DIR

OSTREE_CMD="${OSTREE_CMD:-ostree}"
OSTREE_BOOTED_FILE="${OSTREE_BOOTED_FILE:-/run/ostree-booted}"
OSTREE_CMDLINE_FILE="${OSTREE_CMDLINE_FILE:-/proc/cmdline}"
OSTREE_OS_RELEASE="${OSTREE_OS_RELEASE:-/etc/os-release}"
OSTREE_MOUNTS_FILE="${OSTREE_MOUNTS_FILE:-/proc/self/mounts}"
OSTREE_REPO_DIR="${OSTREE_REPO_DIR:-/sysroot/ostree/repo}"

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
    IFS='|' read -r OSTREE_BOOTED_COUNT OSTREE_BOOTED_OS OSTREE_BOOTED_ID OSTREE_BOOTED_VERSION <<EOF
$ops_line
EOF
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

# ostree_median <numbers...>: print the median of integers.
ostree_median() {
    printf '%s\n' "$@" | sort -n | awk '{ a[NR] = $1 } END { if (NR) print a[int((NR + 1) / 2)] }'
}
