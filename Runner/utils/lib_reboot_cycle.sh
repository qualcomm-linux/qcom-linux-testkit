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
    tr -d '[:space:]' </proc/sys/kernel/random/boot_id 2>/dev/null
}

# reboot_uptime_seconds
# Print the whole seconds since boot.
reboot_uptime_seconds() {
    awk '{ printf "%d\n", $1 }' /proc/uptime 2>/dev/null
}

# reboot_pstore_backend
# Print the persistent store backends the kernel registered in this boot,
# space separated. Returns 1 when none is registered or the log is unreadable.
reboot_pstore_backend() {
    rpb_names=$(dmesg 2>/dev/null |
        sed -n 's/.*pstore: Registered \([^ ]*\) as persistent store backend.*/\1/p' |
        sort -u | tr '\n' ' ')
    rpb_names=${rpb_names% }
    [ -n "$rpb_names" ] || return 1
    printf '%s\n' "$rpb_names"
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

# reboot_pstore_find <fixed-string>
# Print the pstore record files that contain <fixed-string>. Returns 1 when
# none does.
reboot_pstore_find() {
    rpf_found=1
    for rpf_dir in $REBOOT_PSTORE_DIRS; do
        [ -d "$rpf_dir" ] || continue
        rpf_hits=$(grep -r -l -a -F -- "$1" "$rpf_dir" 2>/dev/null) || continue
        printf '%s\n' "$rpf_hits"
        rpf_found=0
    done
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
        printf 'date=%s\n' "$(date -u +%s 2>/dev/null)"
        printf 'cmdline=%s\n' "$(cat /proc/cmdline 2>/dev/null)"
        printf 'kernel_panic=%s\n' "$(cat /proc/sys/kernel/panic 2>/dev/null)"
        printf 'download_mode=%s\n' "$(cat /sys/module/qcom_scm/parameters/download_mode 2>/dev/null)"
    } >"$1/pre-reset.txt"
    reboot_pstore_list "$1/pstore-before.txt"
    reboot_state_set pre_boot_id "$rs_boot_id" &&
        reboot_state_set pre_uptime "$rs_uptime" &&
        reboot_state_set pre_date "$(date -u +%s 2>/dev/null)"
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
# phase.
reboot_arm_finish() {
    reboot_state_set arm_status "$1" || true
    reboot_state_set arm_reason "$2" || true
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

# reboot_seconds_since_arm
# Print the seconds between the recorded arm time and this boot's start, when
# both come from a realistic real-time clock (after 2020). Returns 1 otherwise.
reboot_seconds_since_arm() {
    rssa_pre=$(reboot_state_get pre_date || true)
    rssa_now=$(date -u +%s 2>/dev/null)
    rssa_up=$(reboot_uptime_seconds)
    case "$rssa_pre$rssa_now$rssa_up" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$rssa_pre" -gt 1577836800 ] && [ "$rssa_now" -gt "$rssa_pre" ] || return 1
    printf '%s\n' $((rssa_now - rssa_up - rssa_pre))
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
    tr ' ' '\n' <"/sys/class/reboot-mode/$1/reboot_modes" | sed '/^$/d'
}
