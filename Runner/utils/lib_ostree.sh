#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# shellcheck disable=SC2034 # outputs are read by the suites
#
# Helpers for the OSTree booted-deployment suites. Every input path can be
# overridden through the environment so the host test can use fixtures:
#   OSTREE_CMD, OSTREE_BOOTED_FILE, OSTREE_CMDLINE_FILE, OSTREE_OS_RELEASE,
#   OSTREE_MOUNTS_FILE, OSTREE_REPO_DIR, OSTREE_SYSROOT_DIR, OSTREE_BOOT_LOADER_LINK,
#   OSTREE_BOOT_ID_FILE

OSTREE_CMD="${OSTREE_CMD:-ostree}"
OSTREE_BOOTED_FILE="${OSTREE_BOOTED_FILE:-/run/ostree-booted}"
OSTREE_CMDLINE_FILE="${OSTREE_CMDLINE_FILE:-/proc/cmdline}"
OSTREE_OS_RELEASE="${OSTREE_OS_RELEASE:-/etc/os-release}"
OSTREE_MOUNTS_FILE="${OSTREE_MOUNTS_FILE:-/proc/self/mounts}"
OSTREE_REPO_DIR="${OSTREE_REPO_DIR:-/sysroot/ostree/repo}"
OSTREE_SYSROOT_DIR="${OSTREE_SYSROOT_DIR:-/sysroot}"
OSTREE_BOOT_LOADER_LINK="${OSTREE_BOOT_LOADER_LINK:-}"
OSTREE_BOOT_ID_FILE="${OSTREE_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"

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

# ---------------------------------------------------------------------------
# Commit bundles: <image>-<machine>.rootfs.ostreecommit.tar.zst, which
# meta-updater image_types_ostree.bbclass builds with BUILD_OSTREE_REPO_TARBALL
# (a zstd tar of the archive-mode build repository; sota.bbclass then adds
# zstd to the image). The LAVA controller stages it from the flashed image's
# build; a standalone run passes the file path.
# ---------------------------------------------------------------------------

# ostree_run <outfile> <timeout-s> <ostree-args...>
# Run "$OSTREE_BIN <args>" bounded, keep stdout+stderr in <outfile>, print the
# command and its output. Sets OSTREE_RC and OSTREE_TIMED_OUT. Returns OSTREE_RC.
ostree_run() {
    orn_out="$1"
    orn_to="$2"
    shift 2
    log_info "run: ${OSTREE_BIN:-$OSTREE_CMD} $* (deadline ${orn_to}s)"
    BOUNDED_TIMEOUT_EXPIRED=0
    run_with_bounded_timeout "$orn_to" "${OSTREE_BIN:-$OSTREE_CMD}" "$@" >"$orn_out" 2>&1
    OSTREE_RC=$?
    OSTREE_TIMED_OUT="$BOUNDED_TIMEOUT_EXPIRED"
    log_info "exit=$OSTREE_RC timed_out=$OSTREE_TIMED_OUT"
    log_file_tail_with_label "OSTREE" "$orn_out" 60
    return "$OSTREE_RC"
}

# ostree_bundle_prereq: return 0 when zstd and tar exist, else 1 with
# OSTREE_MISSING_TOOLS naming them.
ostree_bundle_prereq() {
    OSTREE_MISSING_TOOLS=""
    for obp_tool in zstd tar; do
        if ! command -v "$obp_tool" >/dev/null 2>&1; then
            OSTREE_MISSING_TOOLS="$OSTREE_MISSING_TOOLS $obp_tool"
        fi
    done
    OSTREE_MISSING_TOOLS="${OSTREE_MISSING_TOOLS# }"
    [ -z "$OSTREE_MISSING_TOOLS" ]
}

# ostree_bundle_content_size <bundle>: print the decompressed size in bytes
# recorded in the zstd frame header, or nothing when the frame omits it.
ostree_bundle_content_size() {
    zstd -lv -- "$1" 2>/dev/null | sed -n 's/^Decompressed Size:.*(\([0-9][0-9]*\) B).*/\1/p' | head -n 1
}

# ostree_bundle_extract <bundle> <dir> <timeout-s> <logfile>
# Unpack a commit bundle into an empty <dir> in two bounded steps (zstd to
# <dir>.tar, then tar), so neither step needs a pipeline or GNU tar --zstd.
# Sets OSTREE_EXTRACT_STEP (zstd|tar|setup), OSTREE_RC and OSTREE_TIMED_OUT.
# Returns 0, or 1 when a step failed or timed out.
ostree_bundle_extract() {
    obe_bundle="$1"
    obe_dir="$2"
    obe_to="$3"
    obe_log="$4"
    OSTREE_EXTRACT_STEP=setup
    OSTREE_RC=0
    OSTREE_TIMED_OUT=0
    if ! rm -rf "$obe_dir" "$obe_dir.tar" || ! mkdir -p "$obe_dir"; then
        OSTREE_RC=1
        return 1
    fi
    OSTREE_EXTRACT_STEP=zstd
    log_info "run: zstd -dq -o $obe_dir.tar -- $obe_bundle (deadline ${obe_to}s)"
    BOUNDED_TIMEOUT_EXPIRED=0
    run_with_bounded_timeout "$obe_to" zstd -dq -o "$obe_dir.tar" -- "$obe_bundle" >"$obe_log" 2>&1
    OSTREE_RC=$?
    OSTREE_TIMED_OUT="$BOUNDED_TIMEOUT_EXPIRED"
    if [ "$OSTREE_RC" -eq 0 ]; then
        OSTREE_EXTRACT_STEP=tar
        # -m (GNU and BusyBox) skips restoring mtimes: on a target whose clock is
        # behind the build, tar otherwise warns once per object and the log tail
        # holds nothing else. Used only when this tar lists it.
        obe_tflags=-xf
        if tar --help 2>&1 | grep -Eq '(^|[[:space:]])-m([,[:space:]]|$)'; then
            obe_tflags=-xmf
        fi
        log_info "run: tar $obe_tflags $obe_dir.tar -C $obe_dir (deadline ${obe_to}s)"
        BOUNDED_TIMEOUT_EXPIRED=0
        run_with_bounded_timeout "$obe_to" tar "$obe_tflags" "$obe_dir.tar" -C "$obe_dir" >>"$obe_log" 2>&1
        OSTREE_RC=$?
        OSTREE_TIMED_OUT="$BOUNDED_TIMEOUT_EXPIRED"
    fi
    rm -f "$obe_dir.tar"
    log_info "extract step=$OSTREE_EXTRACT_STEP exit=$OSTREE_RC timed_out=$OSTREE_TIMED_OUT"
    log_file_tail_with_label "OSTREE-EXTRACT" "$obe_log" 40
    [ "$OSTREE_RC" -eq 0 ]
}

# ostree_bundle_select_ref <repo> [preferred-ref]
# Read refs/heads of an unpacked repository from disk. Select [preferred-ref]
# when given, else the only ref. Sets OSTREE_BUNDLE_REFS (space separated),
# OSTREE_BUNDLE_REF and OSTREE_BUNDLE_CSUM. Returns 0, 1 when there is no ref,
# 2 when several refs and no preferred one, 3 when the ref file does not hold
# a 64-hex checksum, 4 when [preferred-ref] is not in the bundle.
ostree_bundle_select_ref() {
    obs_heads="$1/refs/heads"
    OSTREE_BUNDLE_REFS=""
    OSTREE_BUNDLE_REF=""
    OSTREE_BUNDLE_CSUM=""
    if [ -d "$obs_heads" ]; then
        OSTREE_BUNDLE_REFS=$(cd "$obs_heads" && find . -type f 2>/dev/null | sed 's|^\./||' | sort | tr '\n' ' ')
        OSTREE_BUNDLE_REFS="${OSTREE_BUNDLE_REFS% }"
    fi
    obs_count=0
    for obs_ref in $OSTREE_BUNDLE_REFS; do
        obs_count=$((obs_count + 1))
    done
    if [ "$obs_count" -eq 0 ]; then
        return 1
    fi
    if [ -n "${2:-}" ]; then
        for obs_ref in $OSTREE_BUNDLE_REFS; do
            if [ "$obs_ref" = "$2" ]; then
                OSTREE_BUNDLE_REF="$obs_ref"
            fi
        done
        [ -n "$OSTREE_BUNDLE_REF" ] || return 4
    elif [ "$obs_count" -eq 1 ]; then
        OSTREE_BUNDLE_REF="$OSTREE_BUNDLE_REFS"
    else
        return 2
    fi
    OSTREE_BUNDLE_CSUM=$(tr -d ' \n\r\t' <"$obs_heads/$OSTREE_BUNDLE_REF" 2>/dev/null)
    case "$OSTREE_BUNDLE_CSUM" in
        ''|*[!0-9a-f]*) return 3 ;;
    esac
    [ "${#OSTREE_BUNDLE_CSUM}" -eq 64 ] || return 3
    return 0
}

# ostree_bundle_open <bundle> <dir> <space-dir> <extra-kib> <timeout-s> <logfile> [preferred-ref] [copies]
# Check the bundle file and the tools, require [copies] (default 2) times the
# content size plus <extra-kib> free below <space-dir> (the unpacked bundle is
# one copy, and every repository or transaction that imports it is another),
# unpack the bundle into <dir> and select
# its ref (ostree_bundle_select_ref variables). Sets OSTREE_BUNDLE_REASON when
# it fails. Returns 0, 1 for a failure, 2 when zstd or tar is missing (the
# caller decides whether that is a FAIL or a SKIP).
ostree_bundle_open() {
    obo_bundle=$1
    obo_dir=$2
    obo_space=$3
    obo_extra=$4
    obo_copies=${8:-2}
    case "$obo_copies" in
        ''|*[!0-9]*|0) obo_copies=2 ;;
    esac
    OSTREE_BUNDLE_REASON=""
    if [ -z "$obo_bundle" ]; then
        OSTREE_BUNDLE_REASON="no commit bundle given: pass --bundle (LAVA: the controller stages it as OSTREE_COMMIT_BASE)"
        return 1
    fi
    if [ ! -f "$obo_bundle" ]; then
        ls -ld -- "$(dirname "$obo_bundle")" 2>&1
        OSTREE_BUNDLE_REASON="commit bundle $obo_bundle does not exist or is not a file"
        return 1
    fi
    if ! ostree_bundle_prereq; then
        OSTREE_BUNDLE_REASON="missing $OSTREE_MISSING_TOOLS"
        return 2
    fi
    ls -l "$obo_bundle"
    obo_size=$(ostree_bundle_content_size "$obo_bundle")
    obo_free=$(dir_free_kb "$obo_space") || obo_free=""
    log_info "bundle content size: ${obo_size:-unknown} bytes, free below $obo_space: ${obo_free:-unknown} KiB"
    df -Pk "$obo_space" 2>&1
    if [ -n "$obo_size" ] && [ -n "$obo_free" ]; then
        obo_need=$((obo_size * obo_copies / 1024 + obo_extra))
        log_info "space needed below $obo_space: about ${obo_need} KiB ($obo_copies x the content plus ${obo_extra} KiB)"
        if [ "$obo_free" -lt "$obo_need" ]; then
            OSTREE_BUNDLE_REASON="$obo_space has ${obo_free} KiB free, the test needs about ${obo_need} KiB ($obo_copies x the ${obo_size} byte content plus ${obo_extra} KiB)"
            return 1
        fi
    fi
    if ! ostree_bundle_extract "$obo_bundle" "$obo_dir" "$5" "$6"; then
        OSTREE_BUNDLE_REASON="unpacking $obo_bundle failed in the $OSTREE_EXTRACT_STEP step (exit $OSTREE_RC, timed out $OSTREE_TIMED_OUT)"
        return 1
    fi
    if [ -f "$obo_dir/config" ]; then
        log_file_with_label "BUNDLE-CONFIG" "$obo_dir/config"
    fi
    ostree_bundle_select_ref "$obo_dir" "${7:-}"
    case $? in
        0) return 0 ;;
        1) OSTREE_BUNDLE_REASON="the bundle has no ref below refs/heads" ;;
        2) OSTREE_BUNDLE_REASON="the bundle holds refs '$OSTREE_BUNDLE_REFS', pass --ref to choose one" ;;
        4) OSTREE_BUNDLE_REASON="--ref ${7:-} is not in the bundle (refs: $OSTREE_BUNDLE_REFS)" ;;
        *) OSTREE_BUNDLE_REASON="bundle ref $OSTREE_BUNDLE_REF holds '$OSTREE_BUNDLE_CSUM', not a 64-hex commit checksum" ;;
    esac
    return 1
}

# ostree_commit_version <repo> <checksum> <outfile> [timeout-s]
# Read the commit's "version" metadata (ostree show --print-metadata-key),
# unquoted, into OSTREE_COMMIT_VERSION. Returns the ostree exit status.
ostree_commit_version() {
    OSTREE_COMMIT_VERSION=""
    ostree_run "$3" "${4:-60}" show --repo="$1" --print-metadata-key=version "$2" || return "$OSTREE_RC"
    # GVariant text form: 'version' (single quotes, or double when it holds one).
    OSTREE_COMMIT_VERSION=$(head -n 1 "$3" | sed "s/^[\"']//; s/[\"']\$//")
    return 0
}

# ostree_list_deployments <admin-status-file>
# Print one line per deployment in boot order: "index|stateroot|checksum.serial|flags",
# flags a comma list of booted, pending, rollback, staged, locked (may be empty);
# locked is the "(finalization locked)" marker that ostree_status_lists_deployment
# also treats as staged.
ostree_list_deployments() {
    awk '
        /^[* ] [^ ]+ [0-9a-f]+\.[0-9]+/ {
            # Default field splitting drops the leading blanks of a line
            # that is not booted, so its stateroot is $1 there.
            b = (substr($0, 1, 1) == "*") ? 1 : 0
            os = $(1 + b)
            dep = $(2 + b)
            split(dep, id, ".")
            if (length(id[1]) != 64) next
            flags = b ? "booted" : ""
            for (i = 3 + b; i <= NF; i++) {
                f = $i
                gsub(/[()]/, "", f)
                if (f ~ /^finalization/) f = "locked"
                if (f != "pending" && f != "rollback" && f != "staged" && f != "locked") continue
                # No "name (" concatenation: BusyBox awk reads it as a function call.
                sep = (flags == "") ? "" : ","
                if (index("," flags ",", "," f ",") == 0) flags = flags sep f
            }
            printf "%d|%s|%s|%s\n", n, os, dep, flags
            n++
        }
    ' "$1" 2>/dev/null
}

# ostree_deployment_index <admin-status-file> <checksum.serial>: print the
# boot-order index of that deployment, nothing when it is absent.
ostree_deployment_index() {
    ostree_list_deployments "$1" | awk -F'|' -v id="$2" '$3 == id { print $1; exit }'
}

# ostree_boot_id: print this boot's kernel boot_id.
ostree_boot_id() {
    cat "$OSTREE_BOOT_ID_FILE" 2>/dev/null
}

# ostree_state_set <state-dir> <key> <value> / ostree_state_get <state-dir> <key>
# One file per key, so a later phase after a reboot reads what an earlier one saved.
ostree_state_set() {
    printf '%s\n' "$3" >"$1/$2"
}

ostree_state_get() {
    if [ -f "$1/$2" ]; then
        head -n 1 "$1/$2"
    fi
}

# ostree_schedule_reboot <delay-s> <logfile>
# Start a detached "sleep <delay-s>; sync; reboot" so the caller can publish its
# result first. Returns 1 when neither setsid nor nohup exists.
ostree_schedule_reboot() {
    # shellcheck disable=SC2016 # $1 expands in the detached shell
    if command -v setsid >/dev/null 2>&1; then
        setsid sh -c 'sleep "$1"; sync; reboot' ostree-reboot "$1" </dev/null >>"$2" 2>&1 &
    elif command -v nohup >/dev/null 2>&1; then
        nohup sh -c 'sleep "$1"; sync; reboot' ostree-reboot "$1" </dev/null >>"$2" 2>&1 &
    else
        return 1
    fi
    log_info "reboot scheduled in ${1}s (pid $!)"
    return 0
}

# ostree_process_count: print how many ostree processes are running.
ostree_process_count() {
    opc_n=0
    for opc_pid in $(get_one_pid_by_name ostree all 2>/dev/null); do
        opc_n=$((opc_n + 1))
    done
    printf '%s\n' "$opc_n"
}
