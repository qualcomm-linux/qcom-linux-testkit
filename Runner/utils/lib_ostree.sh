#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# shellcheck disable=SC2034 # outputs are read by the suites
#
# Helpers for the OSTree booted-deployment suites. Every input path can be
# overridden through the environment so the host test can use fixtures:
#   OSTREE_CMD, OSTREE_BOOTED_FILE, OSTREE_CMDLINE_FILE, OSTREE_OS_RELEASE,
#   OSTREE_MOUNTS_FILE, OSTREE_REPO_DIR, OSTREE_BOOT_ID_FILE, OSTREE_BOOT_ENTRIES

OSTREE_CMD="${OSTREE_CMD:-ostree}"
OSTREE_BOOTED_FILE="${OSTREE_BOOTED_FILE:-/run/ostree-booted}"
OSTREE_CMDLINE_FILE="${OSTREE_CMDLINE_FILE:-/proc/cmdline}"
OSTREE_OS_RELEASE="${OSTREE_OS_RELEASE:-/etc/os-release}"
OSTREE_MOUNTS_FILE="${OSTREE_MOUNTS_FILE:-/proc/self/mounts}"
OSTREE_REPO_DIR="${OSTREE_REPO_DIR:-/sysroot/ostree/repo}"
OSTREE_BOOT_ID_FILE="${OSTREE_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"
OSTREE_BOOT_ENTRIES="${OSTREE_BOOT_ENTRIES:-/boot/loader/entries}"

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

# ostree_os_release_field <KEY> [file]: print the unquoted value from [file]
# (default OSTREE_OS_RELEASE).
ostree_os_release_field() {
    sed -n "s/^$1=//p" "${2:-$OSTREE_OS_RELEASE}" 2>/dev/null | head -n 1 | sed "s/^[\"']//; s/[\"']\$//"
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
        log_info "run: tar -xf $obe_dir.tar -C $obe_dir (deadline ${obe_to}s)"
        BOUNDED_TIMEOUT_EXPIRED=0
        run_with_bounded_timeout "$obe_to" tar -xf "$obe_dir.tar" -C "$obe_dir" >>"$obe_log" 2>&1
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

# ostree_bundle_open <bundle> <dir> <space-dir> <extra-kib> <timeout-s> <logfile> [preferred-ref]
# Check the bundle file and the tools, require twice the content size plus
# <extra-kib> free below <space-dir>, unpack the bundle into <dir> and select
# its ref (ostree_bundle_select_ref variables). Sets OSTREE_BUNDLE_REASON when
# it fails. Returns 0, 1 for a failure, 2 when zstd or tar is missing (the
# caller decides whether that is a FAIL or a SKIP).
ostree_bundle_open() {
    obo_bundle=$1
    obo_dir=$2
    obo_space=$3
    obo_extra=$4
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
        obo_need=$((obo_size * 2 / 1024 + obo_extra))
        if [ "$obo_free" -lt "$obo_need" ]; then
            OSTREE_BUNDLE_REASON="$obo_space has ${obo_free} KiB free, the test needs about ${obo_need} KiB (twice the ${obo_size} byte content plus ${obo_extra} KiB)"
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
# flags a comma list of booted, pending, rollback, staged (may be empty).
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
                if (f == "pending" || f == "rollback" || f == "staged") flags = flags (flags == "" ? "" : ",") f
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
# Descriptors 3 to 9 are closed in the detached shell. init_env keeps the
# runner's original stdout and stderr on 3 and 4, and a runner started by
# another runner has its parent's capture pipe there: a sleeper that inherited
# them would hold that pipe open until the reboot, and the parent, which waits
# for its capture to drain at exit, would not publish its result in time.
ostree_schedule_reboot() {
    # shellcheck disable=SC2016 # $1 expands in the detached shell
    if command -v setsid >/dev/null 2>&1; then
        setsid sh -c 'sleep "$1"; sync; reboot' ostree-reboot "$1" </dev/null >>"$2" 2>&1 \
            3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
    elif command -v nohup >/dev/null 2>&1; then
        nohup sh -c 'sleep "$1"; sync; reboot' ostree-reboot "$1" </dev/null >>"$2" 2>&1 \
            3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
    else
        return 1
    fi
    log_info "reboot scheduled in ${1}s (pid $!)"
    return 0
}

# ---------------------------------------------------------------------------
# Deployments: snapshot, deploy, undeploy and the commit content an update
# brings, shared by the deploy/rollback and the upgrade suites.
# ---------------------------------------------------------------------------

# ostree_snapshot <results-dir> <label> [timeout-s]
# Run "ostree admin status" into <results-dir>/status_<label>.txt, parse it
# (ostree_parse_status variables) and write the deployment list
# (ostree_list_deployments) to <results-dir>/deployments_<label>.txt, logged.
# Returns the ostree exit status.
ostree_snapshot() {
    ostree_run_status "$1/status_$2.txt" "${3:-60}"
    osn_rc=$?
    ostree_parse_status "$1/status_$2.txt"
    ostree_list_deployments "$1/status_$2.txt" >"$1/deployments_$2.txt"
    log_file_with_label "DEPLOYMENTS-$2" "$1/deployments_$2.txt"
    return "$osn_rc"
}

# ostree_deployments_flagged <deployments-file> <flag-regex>: return 0 when
# a deployment carries a flag matching <flag-regex>, e.g. "pending|staged".
ostree_deployments_flagged() {
    awk -F'|' -v re="$2" '$4 ~ re { found = 1 } END { exit !found }' "$1" 2>/dev/null
}

# ostree_deployment_ids <deployments-file>: print the checksum.serial ids,
# space separated, in boot order.
ostree_deployment_ids() {
    cut -d'|' -f3 "$1" 2>/dev/null | tr '\n' ' '
}

# ostree_find_deployment <deployments-file> <checksum> <known-ids>
# Print the first deployment of <checksum> whose id is not in the space
# separated <known-ids>: the one a deploy created when its id was not saved.
ostree_find_deployment() {
    awk -F'|' -v c="$2" -v known=" $3 " '
        { split($3, id, ".") }
        id[1] == c && index(known, " " $3 " ") == 0 { print $3; exit }
    ' "$1" 2>/dev/null
}

# ostree_deploy_retain <results-dir> <label> <stateroot> <checksum> <timeout-s> <known-ids> [--stage]
# "ostree admin deploy --os=<stateroot> --retain [--stage] <checksum>", then snapshot
# <label> and check the result: the default deployment is a new one of
# <checksum>, the booted deployment is unchanged and every id of <known-ids>
# is still listed. Sets OSTREE_NEW_ID (the new default deployment, also one
# of another checksum, so the caller can remove it; empty when none exists),
# OSTREE_DEPLOY_RC and OSTREE_DEPLOY_REASON. Returns 0, 1 when the deploy
# failed, 2 when the default is not a new deployment of <checksum>, 3 when
# the booted deployment changed, 4 when a known deployment was removed.
ostree_deploy_retain() {
    odr_dir=$1
    odr_label=$2
    odr_booted="$OSTREE_BOOTED_ID"
    OSTREE_NEW_ID=""
    OSTREE_DEPLOY_REASON=""
    if [ -n "${7:-}" ]; then
        ostree_run "$odr_dir/deploy_$odr_label.txt" "$5" admin deploy --os="$3" --retain "$7" "$4"
    else
        ostree_run "$odr_dir/deploy_$odr_label.txt" "$5" admin deploy --os="$3" --retain "$4"
    fi
    OSTREE_DEPLOY_RC=$OSTREE_RC
    ostree_snapshot "$odr_dir" "$odr_label"
    odr_line=$(head -n 1 "$odr_dir/deployments_$odr_label.txt")
    odr_first=$(printf '%s\n' "$odr_line" | cut -d'|' -f3)
    case " $6 " in
        *" $odr_first "*) ;;
        *) OSTREE_NEW_ID="$odr_first" ;;
    esac
    if [ "$OSTREE_DEPLOY_RC" -ne 0 ]; then
        OSTREE_DEPLOY_REASON="ostree admin deploy --os=$3 --retain ${7:+$7 }$4 exited $OSTREE_DEPLOY_RC (timed out $OSTREE_TIMED_OUT)"
        return 1
    fi
    if [ -z "$OSTREE_NEW_ID" ] || [ "${OSTREE_NEW_ID%.*}" != "$4" ]; then
        OSTREE_DEPLOY_REASON="after ostree admin deploy the default deployment is '$odr_line', expected a new deployment of $4"
        return 2
    fi
    if [ "$OSTREE_BOOTED_ID" != "$odr_booted" ]; then
        OSTREE_DEPLOY_REASON="the booted deployment changed from $odr_booted to $OSTREE_BOOTED_ID without a reboot"
        return 3
    fi
    for odr_id in $6; do
        if [ -z "$(ostree_deployment_index "$odr_dir/status_$odr_label.txt" "$odr_id")" ]; then
            OSTREE_DEPLOY_REASON="ostree admin deploy --retain removed deployment $odr_id"
            return 4
        fi
    done
    return 0
}

# ostree_undeploy_id <results-dir> <label> <checksum.serial> [timeout-s]
# Remove that deployment when it is listed and not booted, with snapshots
# <label>-before and <label>-after. Returns 0 when it is absent afterwards
# (also when it was never listed), 1 when it is booted, 2 when undeploy did
# not remove it.
ostree_undeploy_id() {
    oui_dir=$1
    oui_label=$2
    oui_id=$3
    ostree_snapshot "$oui_dir" "$oui_label-before"
    oui_idx=$(ostree_deployment_index "$oui_dir/status_$oui_label-before.txt" "$oui_id")
    if [ -z "$oui_idx" ]; then
        log_info "deployment $oui_id is not present, nothing to undeploy"
        return 0
    fi
    if [ "$OSTREE_BOOTED_ID" = "$oui_id" ]; then
        log_warn "deployment $oui_id is booted and cannot be undeployed in this boot"
        return 1
    fi
    ostree_run "$oui_dir/undeploy_$oui_label.txt" "${4:-900}" admin undeploy "$oui_idx"
    ostree_snapshot "$oui_dir" "$oui_label-after"
    if [ -n "$(ostree_deployment_index "$oui_dir/status_$oui_label-after.txt" "$oui_id")" ]; then
        log_fail "deployment $oui_id is still listed after ostree admin undeploy $oui_idx (exit $OSTREE_RC)"
        return 2
    fi
    log_info "undeployed $oui_id (index $oui_idx)"
    return 0
}

# ostree_commit_cat <repo> <checksum> <path> <outfile> [timeout-s]
# Write the file <path> of the commit to <outfile> ("ostree cat"). Returns the
# ostree exit status (OSTREE_RC). Only the status is logged, not the content.
ostree_commit_cat() {
    log_info "run: ${OSTREE_BIN:-$OSTREE_CMD} cat --repo=$1 $2 $3"
    BOUNDED_TIMEOUT_EXPIRED=0
    run_with_bounded_timeout "${5:-60}" "${OSTREE_BIN:-$OSTREE_CMD}" cat --repo="$1" "$2" "$3" >"$4" 2>"$4.err"
    OSTREE_RC=$?
    OSTREE_TIMED_OUT="$BOUNDED_TIMEOUT_EXPIRED"
    if [ "$OSTREE_RC" -ne 0 ]; then
        log_file_tail_with_label "OSTREE" "$4.err" 20
    fi
    rm -f "$4.err"
    return "$OSTREE_RC"
}

# ostree_commit_kernels <repo> <checksum> <outfile> [timeout-s]
# Write the kernel releases the commit ships (directory names below
# /usr/lib/modules, "ostree ls") to <outfile>, one per line, and set
# OSTREE_COMMIT_KERNELS to them space separated. Returns the ostree status.
ostree_commit_kernels() {
    OSTREE_COMMIT_KERNELS=""
    ostree_run "$3.ls" "${4:-60}" ls --repo="$1" "$2" /usr/lib/modules || return "$OSTREE_RC"
    # Lines: <type+mode> <uid> <gid> <size> <path>; directories start with d.
    awk '$1 ~ /^d/ && $NF != "/usr/lib/modules" { n = split($NF, p, "/"); print p[n] }' "$3.ls" >"$3"
    OSTREE_COMMIT_KERNELS=$(tr '\n' ' ' <"$3")
    OSTREE_COMMIT_KERNELS="${OSTREE_COMMIT_KERNELS% }"
    return 0
}

# ostree_commit_date <repo> <checksum> <outfile>
# Set OSTREE_COMMIT_DATE to the commit timestamp "YYYY-MM-DD HH:MM:SS +0000"
# (ostree show prints it in UTC, so two dates compare as strings), empty when
# it cannot be read. Returns the ostree status.
ostree_commit_date() {
    OSTREE_COMMIT_DATE=""
    ostree_run "$3" 60 show --repo="$1" "$2" || return "$OSTREE_RC"
    OSTREE_COMMIT_DATE=$(sed -n 's/^Date: *//p' "$3" | head -n 1)
    return 0
}

# ostree_boot_counting_tries: print sysroot.boot-counting-tries of the
# system repository (0 when unset). With it, ostree names a new boot entry
# ostree-<n>+<tries>.conf and systemd-boot counts its boots; after a good
# boot systemd-bless-boot renames it to ostree-<n>.conf, else systemd-boot
# falls back to the older entry once the tries are used up.
ostree_boot_counting_tries() {
    obct_v=$("${OSTREE_BIN:-$OSTREE_CMD}" config --repo="$OSTREE_REPO_DIR" get sysroot.boot-counting-tries 2>/dev/null | head -n 1)
    case "$obct_v" in
        ''|*[!0-9]*) echo 0 ;;
        *) echo "$obct_v" ;;
    esac
}

# ostree_boot_entry_for <ostree-karg>: print the file name below
# OSTREE_BOOT_ENTRIES whose options carry exactly "ostree=<ostree-karg>",
# nothing when none does.
ostree_boot_entry_for() {
    for obe_f in "$OSTREE_BOOT_ENTRIES"/*.conf; do
        [ -f "$obe_f" ] || continue
        if awk -v want="ostree=$1" '$1 == "options" { for (i = 2; i <= NF; i++) if ($i == want) f = 1 } END { exit !f }' "$obe_f"; then
            printf '%s\n' "${obe_f##*/}"
            return 0
        fi
    done
    return 0
}

# ostree_phase_finish <state-dir> <step> <status> <message> <reboot 0|1> <delay-s> <reboot-log>
# End one phase of a reset suite: record <step>_result and <step>_reason in
# <state-dir> for the later phases, schedule the reboot the next phase needs
# when <reboot> is 1, then publish the result. An empty <status> is FAIL when
# a FAIL was recorded, else PASS; a FAIL found that way leads <message> with
# the first recorded FAIL. The caller restores first, so the reboot
# never interrupts a restoration. Does not return.
ostree_phase_finish() {
    opf_status=$3
    opf_reason=$4
    if [ -z "$opf_status" ]; then
        opf_status=PASS
        if [ "${TEST_RESULT_FAIL_COUNT:-0}" -gt 0 ]; then
            opf_status=FAIL
            # A summary line does not say what failed: lead with the first
            # recorded FAIL, which a later phase repeats from <step>_reason.
            [ -n "${TEST_RESULT_FIRST_FAIL:-}" ] && opf_reason="$TEST_RESULT_FIRST_FAIL; $opf_reason"
        fi
    fi
    ostree_state_set "$1" "${2}_result" "$opf_status" 2>/dev/null
    ostree_state_set "$1" "${2}_reason" "$opf_reason" 2>/dev/null
    if [ "$5" = 1 ]; then
        if ! ostree_schedule_reboot "$6" "$7"; then
            test_result_finish FAIL "$opf_reason; and the reboot could not be scheduled (setsid and nohup are unavailable)"
        fi
    fi
    test_result_finish "$opf_status" "$opf_reason"
}

# ostree_undeploy_recorded <state-dir> <results-dir> <label> <csum-key> <timeout-s>
# Remove the deployment a reset suite added: the id recorded as new_id in
# <state-dir>, or, when the run stopped between the deploy and recording it
# (deploy_started set), the deployment of the commit named by <csum-key> that
# orig_ids does not list. Returns 0 when none is left, 1 when it is booted or
# still listed (ostree_undeploy_id).
ostree_undeploy_recorded() {
    our_id=$(ostree_state_get "$1" new_id)
    rm -f "$2/deployments_$3-after.txt"
    if [ -z "$our_id" ] && [ -n "$(ostree_state_get "$1" deploy_started)" ]; then
        ostree_snapshot "$2" "$3-find"
        our_id=$(ostree_find_deployment "$2/deployments_$3-find.txt" "$(ostree_state_get "$1" "$4")" \
            "$(ostree_state_get "$1" orig_ids)")
    fi
    [ -n "$our_id" ] || return 0
    ostree_undeploy_id "$2" "$3" "$our_id" "$5" || return 1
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

# ostree_boot_entry_counter <entry-file-name>
# Print the systemd-boot boot counter of a boot entry name as "<left> <done>":
# ostree-2+3.conf -> "3 0", ostree-2+1-2.conf -> "1 2". Prints "blessed" for
# a name without a counter (ostree-2.conf), nothing for an empty name.
ostree_boot_entry_counter() {
    case "$1" in
        '') return 0 ;;
        *+*) ;;
        *) echo blessed; return 0 ;;
    esac
    obec_c=${1##*+}
    obec_c=${obec_c%.conf}
    obec_left=${obec_c%%-*}
    obec_done=0
    case "$obec_c" in
        *-*) obec_done=${obec_c#*-} ;;
    esac
    printf '%s %s\n' "$obec_left" "$obec_done"
}

# ostree_boot_entry_by_stem <stem>: print the entry file name below
# OSTREE_BOOT_ENTRIES for <stem> ("ostree-2"), with or without a boot
# counter (ostree-2.conf, ostree-2+1-2.conf), nothing when absent.
ostree_boot_entry_by_stem() {
    for obes_f in "$OSTREE_BOOT_ENTRIES/$1.conf" "$OSTREE_BOOT_ENTRIES/$1"+*.conf; do
        if [ -f "$obes_f" ]; then
            printf '%s\n' "${obes_f##*/}"
            return 0
        fi
    done
    return 0
}

# ostree_loader_var <name>: print the systemd-boot loader EFI variable <name>
# (LoaderInfo, LoaderEntrySelected, LoaderBootCountPath, ...) as text: the
# 4 attribute bytes are dropped and the UTF-16 NULs removed. Prints nothing
# when the variable is not set. OSTREE_EFIVARS_DIR overrides the efivarfs path.
ostree_loader_var() {
    olv_f="${OSTREE_EFIVARS_DIR:-/sys/firmware/efi/efivars}/$1-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"
    [ -r "$olv_f" ] || return 0
    tail -c +5 "$olv_f" 2>/dev/null | tr -d '\000'
    echo
}
