#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Reboot_Back_To_Back_Functional_Validation: phased warm reset suite. The arm
# phase records the functional health baseline of a booted base image and
# publishes <name>_Arm, the trigger step reboots the target in the background,
# and a verify phase after each login boot checks that the system came back to
# the same state. Verify phases 1 to CYCLES-1 publish <name>_Cycle<n> and
# trigger the next reboot; the last verify publishes <name>, the verdict, which
# needs CYCLES distinct new boot_ids verified in sequence. Base image,
# DESTRUCTIVE (reboots the target).
SCRIPT_DIR="$(
  cd "$(dirname "$0")" || exit 1
  pwd
)"
INIT_ENV=""
SEARCH="$SCRIPT_DIR"

while [ "$SEARCH" != "/" ]; do
    if [ -f "$SEARCH/init_env" ]; then
        INIT_ENV="$SEARCH/init_env"
        break
    fi
    SEARCH=$(dirname "$SEARCH")
done

if [ -z "$INIT_ENV" ]; then
    echo "[ERROR] Could not find init_env (starting at $SCRIPT_DIR)" >&2
    exit 1
fi

if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"

SUITE_NAME="Reboot_Back_To_Back_Functional_Validation"
TESTNAME="$SUITE_NAME"

PHASE="${PHASE:-auto}"
STATE_DIR="${STATE_DIR:-/var/lib/$SUITE_NAME}"
CYCLES="${CYCLES:-5}"
BOOT_TO="${BOOT_TO:-180}"
RESTORE_TO="${RESTORE_TO:-60}"
STATE_MAX_AGE="${STATE_MAX_AGE:-3600}"
REBOOT_CMD="${REBOOT_CMD:-}"
REBOOT_DELAY="${REBOOT_DELAY:-20}"
RBB_GRACE="${RBB_GRACE:-120}"
MAX_RUNNING_UPTIME="${MAX_RUNNING_UPTIME:-0}"
# Fixture roots, overridden only by the host test
RBB_SYS="${RBB_SYS:-/sys}"
RBB_DEV="${RBB_DEV:-/dev}"
RBB_MOUNTS="${RBB_MOUNTS:-/proc/mounts}"
# systemd-pstore.service moves pstore records here (Unlink=yes) before the verify runs
RBB_PSTORE_ARCHIVE="${RBB_PSTORE_ARCHIVE:-/var/lib/systemd/pstore}"
# RBB_UID is a fixture override of the effective uid
RBB_BOOT_ID_FILE="${RBB_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"

usage() {
    cat >&2 <<USAGE
Usage: $0 [options]
  --phase arm|verify|trigger|auto
                      arm: record the health baseline and mark a reboot
                      pending, result <name>_Arm.
                      trigger: reboot the target in the background when a
                      reboot is pending, no result.
                      verify: check the new boot against the baseline, result
                      <name>_Cycle<n> for cycles 1 to N-1 (a reboot stays
                      pending) and the verdict <name> for cycle N.
                      auto: verify when a fresh reboot is pending, else arm
                      (default: $PHASE)
  --state-dir DIR     Persistent state across reboots (default: $STATE_DIR)
  --cycles N          Back-to-back reboot cycles, 1 to 100 (default: $CYCLES)
  --boot-timeout SEC  Wait for is-system-running to reach running, 1 to 3600
                      (default: $BOOT_TO)
  --restore-timeout SEC  Wait for baseline devices, interfaces and remoteprocs
                      after the system is running, 0 to 3600 (default: $RESTORE_TO)
  --state-max-age SEC Freshness bound for --phase auto, in seconds of uptime:
                      a state written in this boot is used when at most SEC
                      old; a state from an earlier boot is used when the
                      journal boot list places it at the previous boot, or,
                      when the journal cannot tell, the current boot is at
                      most SEC old (default: $STATE_MAX_AGE)
  --reboot-delay SEC  Delay between the trigger step returning and the reboot,
                      0 to 3600 (default: $REBOOT_DELAY)
  --max-running-uptime SEC  KPI goal: FAIL when the uptime at which systemd
                      finished the boot (FinishTimestampMonotonic, else the
                      first polled running state) exceeds SEC, 0 = report only
                      (default: $MAX_RUNNING_UPTIME)
  --result-name NAME  Testcase and result file name (default: $SUITE_NAME)
Standalone: run "--phase arm" and "--phase trigger", then after each boot
"--phase auto" and "--phase trigger" until the verdict of the last cycle.
Needs root, systemd and a persistent (not tmpfs) state directory. REBOOT_CMD
overrides the reboot command. TIME_SYNC_WAIT (default 20 s, 0 = no wait)
bounds the wait for the time service after the wall clock is seeded.
USAGE
}

ARG_ERROR=""
require_value() {
    if [ "$2" -lt 2 ]; then
        ARG_ERROR="Missing value for $1"
        return 1
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --phase) require_value "$1" $# || break; PHASE="$2"; shift 2 ;;
        --state-dir) require_value "$1" $# || break; STATE_DIR="$2"; shift 2 ;;
        --cycles) require_value "$1" $# || break; CYCLES="$2"; shift 2 ;;
        --boot-timeout) require_value "$1" $# || break; BOOT_TO="$2"; shift 2 ;;
        --restore-timeout) require_value "$1" $# || break; RESTORE_TO="$2"; shift 2 ;;
        --state-max-age) require_value "$1" $# || break; STATE_MAX_AGE="$2"; shift 2 ;;
        --reboot-delay) require_value "$1" $# || break; REBOOT_DELAY="$2"; shift 2 ;;
        --max-running-uptime) require_value "$1" $# || break; MAX_RUNNING_UPTIME="$2"; shift 2 ;;
        --result-name) require_value "$1" $# || break; TESTNAME="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) ARG_ERROR="Unknown argument: $1"; break ;;
    esac
done

# --- helpers --------------------------------------------------------------

# Command wrappers: RBB_SYSTEMCTL, RBB_JOURNALCTL and RBB_DMESG name a stub
# script for the host test (the temporary directory there can be noexec)
rbb_systemctl() {
    if [ -n "${RBB_SYSTEMCTL:-}" ]; then sh "$RBB_SYSTEMCTL" "$@"; else systemctl "$@"; fi
}
rbb_journalctl() {
    if [ -n "${RBB_JOURNALCTL:-}" ]; then sh "$RBB_JOURNALCTL" "$@"; else journalctl "$@"; fi
}
rbb_dmesg() {
    if [ -n "${RBB_DMESG:-}" ]; then sh "$RBB_DMESG"; else dmesg; fi
}
rbb_have() {
    case "$1" in
        systemctl) [ -n "${RBB_SYSTEMCTL:-}" ] && return 0 ;;
        journalctl) [ -n "${RBB_JOURNALCTL:-}" ] && return 0 ;;
    esac
    command -v "$1" >/dev/null 2>&1
}

rbb_boot_id() {
    if [ -r "$RBB_BOOT_ID_FILE" ]; then
        tr -d '\n' <"$RBB_BOOT_ID_FILE"
    else
        printf 'unknown'
    fi
}

rbb_uptime() {
    awk '{ print int($1) }' /proc/uptime 2>/dev/null
}

rbb_state_get() {
    [ -r "$STATE_DIR/state.env" ] || return 0
    sed -n "s/^$1=//p" "$STATE_DIR/state.env" | tail -n 1
}

# rbb_state_write CYCLES_DONE PENDING STATUS
rbb_state_write() {
    rbb_tmp="$STATE_DIR/state.env.tmp"
    {
        printf 'cycles_total=%s\n' "$CYCLES"
        printf 'cycles_done=%s\n' "$1"
        printf 'pending=%s\n' "$2"
        printf 'status=%s\n' "$3"
        printf 'boot_id=%s\n' "$(rbb_boot_id)"
        printf 'uptime=%s\n' "$(get_monotonic_seconds)"
        printf 'stamp=%s\n' "$(date '+%F %T')"
    } >"$rbb_tmp" || return 1
    mv -f "$rbb_tmp" "$STATE_DIR/state.env" || return 1
    # the next reset must not drop the record the verify phase needs
    sync
}

rbb_valid_count() {
    case "$2" in
        ''|*[!0-9]*|0[0-9]*) return 1 ;;
    esac
    [ "${#2}" -le 9 ] || return 1
    [ "$2" -ge "$3" ] && [ "$2" -le "$4" ]
}

rbb_reboot() {
    sync
    if [ -n "$REBOOT_CMD" ]; then
        # shellcheck disable=SC2086
        $REBOOT_CMD
    elif command -v systemctl >/dev/null 2>&1; then
        systemctl reboot || reboot || shutdown -r now
    else
        reboot || shutdown -r now
    fi
}

# rbb_failed_units OUT
rbb_failed_units() {
    rbb_systemctl list-units --state=failed --no-legend --plain --no-pager 2>/dev/null |
        awk 'NF { print $1 }' | sort >"$1"
}

# rbb_count PATTERN...: number of existing paths among the expanded globs
rbb_count() {
    rbb_c=0
    for rbb_p in "$@"; do
        [ -e "$rbb_p" ] && rbb_c=$((rbb_c + 1))
    done
    printf '%s' "$rbb_c"
}

# rbb_pstore_list: sorted "<path> <cksum>" lines of the pstore records, in
# /sys/fs/pstore and at any depth of the systemd-pstore archive (ERST records
# in <id>/, EFI in <id>/<count>/, other backends such as ramoops at the top), so
# a record that systemd-pstore moved away before the verify is still seen and
# a reused record name with new content counts as new
rbb_pstore_list() {
    {
        for rbb_f in "$RBB_SYS"/fs/pstore/*; do
            [ -f "$rbb_f" ] && printf '%s\n' "$rbb_f"
        done
        [ -d "$RBB_PSTORE_ARCHIVE" ] && find "$RBB_PSTORE_ARCHIVE" -type f 2>/dev/null
    } | while IFS= read -r rbb_f; do
        printf '%s %s\n' "$rbb_f" "$(cksum <"$rbb_f" 2>/dev/null | awk '{ print $1 }')"
    done | sort
}

# rbb_snapshot DIR: write the health snapshot files of this boot into DIR
rbb_snapshot() {
    rbb_d="$1"
    mkdir -p "$rbb_d" || return 1
    : >"$rbb_d/remoteproc.txt"
    for rbb_rp in "$RBB_SYS"/class/remoteproc/remoteproc*; do
        [ -d "$rbb_rp" ] || continue
        printf '%s|%s\n' "$(cat "$rbb_rp/name" 2>/dev/null)" "$(cat "$rbb_rp/state" 2>/dev/null)"
    done | sort >"$rbb_d/remoteproc.txt"
    for rbb_if in "$RBB_SYS"/class/net/*; do
        [ -e "$rbb_if" ] || continue
        rbb_n=${rbb_if##*/}
        [ "$rbb_n" = lo ] && continue
        if [ "$(cat "$rbb_if/carrier" 2>/dev/null)" = 1 ]; then
            printf '%s\n' "$rbb_n"
        fi
    done | sort >"$rbb_d/net-carrier.txt"
    for rbb_b in "$RBB_SYS"/class/block/*; do
        [ -e "$rbb_b" ] || continue
        rbb_n=${rbb_b##*/}
        case "$rbb_n" in
            loop*|ram*|zram*|dm-*|nbd*) continue ;;
        esac
        # whole disks only
        [ -e "$rbb_b/partition" ] && continue
        printf '%s\n' "$rbb_n"
    done | sort >"$rbb_d/block.txt"
    {
        printf 'input|%s\n' "$(rbb_count "$RBB_DEV"/input/event*)"
        printf 'sound|%s\n' "$(rbb_count "$RBB_DEV"/snd/*)"
        printf 'video|%s\n' "$(rbb_count "$RBB_DEV"/video*)"
        printf 'media|%s\n' "$(rbb_count "$RBB_DEV"/media*)"
    } >"$rbb_d/nodes.txt"
    for rbb_l in "$RBB_SYS"/bus/*/drivers/*/*; do
        [ -L "$rbb_l" ] || continue
        case "${rbb_l##*/}" in module) continue ;; esac
        rbb_drv=${rbb_l%/*}
        rbb_bus=${rbb_drv%/drivers/*}
        printf '%s/%s\n' "${rbb_bus##*/}" "${rbb_drv##*/}"
    done | sort -u >"$rbb_d/drivers.txt"
    return 0
}

# rbb_compare BASE_DIR CUR_DIR OUT: write the regressions into OUT, one per
# line, and return 0 when there are none
rbb_compare() {
    rbb_cb="$1"
    rbb_cc="$2"
    grep '|running$' "$rbb_cb/remoteproc.txt" 2>/dev/null | while IFS= read -r rbb_line; do
        grep -qxF "$rbb_line" "$rbb_cc/remoteproc.txt" 2>/dev/null ||
            printf 'remoteproc not running: %s (baseline %s)\n' "${rbb_line%|*}" "$rbb_line"
    done >"$3"
    {
    while IFS= read -r rbb_line; do
        [ -n "$rbb_line" ] || continue
        grep -qxF "$rbb_line" "$rbb_cc/net-carrier.txt" 2>/dev/null ||
            printf 'network interface without carrier or missing: %s\n' "$rbb_line"
    done <"$rbb_cb/net-carrier.txt"
    while IFS= read -r rbb_line; do
        [ -n "$rbb_line" ] || continue
        grep -qxF "$rbb_line" "$rbb_cc/block.txt" 2>/dev/null ||
            printf 'block device missing: %s\n' "$rbb_line"
    done <"$rbb_cb/block.txt"
    while read -r rbb_nl; do
        rbb_cls=${rbb_nl%%|*}
        rbb_bn=${rbb_nl#*|}
        [ -n "$rbb_cls" ] || continue
        case "$rbb_bn" in ''|*[!0-9]*) continue ;; esac
        rbb_cn=$(sed -n "s/^$rbb_cls|//p" "$rbb_cc/nodes.txt" 2>/dev/null | head -n 1)
        case "$rbb_cn" in ''|*[!0-9]*) rbb_cn=0 ;; esac
        if [ "$rbb_cn" -lt "$rbb_bn" ]; then
            printf '%s device nodes: %s after the reboot, %s in the baseline\n' "$rbb_cls" "$rbb_cn" "$rbb_bn"
        fi
    done <"$rbb_cb/nodes.txt"
    # every bus/driver pair bound at arm must be bound again (a pair binding
    # late elsewhere cannot hide a lost one)
    while IFS= read -r rbb_line; do
        [ -n "$rbb_line" ] || continue
        grep -qxF "$rbb_line" "$rbb_cc/drivers.txt" 2>/dev/null ||
            printf 'driver bound at arm has no bound device: %s\n' "$rbb_line"
    done <"$rbb_cb/drivers.txt"
    } >>"$3"
    [ ! -s "$3" ]
}

# rbb_boot_finish_ms: uptime in ms at which systemd finished the boot
# transaction (FinishTimestampMonotonic, the running/degraded transition), or
# nothing when systemd does not report it
rbb_boot_finish_ms() {
    rbb_systemctl show -p FinishTimestampMonotonic 2>/dev/null |
        awk -F= '$1 == "FinishTimestampMonotonic" && $2 ~ /^[0-9]+$/ && $2 > 0 { printf "%d\n", $2 / 1000 }'
}

# rbb_seed_clock: seed a sane wall clock once per phase (RTC, then the kernel
# build time) and wait, bounded, for a running time service to synchronize, so
# the console and evidence timestamps are readable instead of 1970. Every
# interval, deadline and freshness decision stays on uptime and on
# journal_boot_index, so a later NTP step cannot change a verdict.
rbb_seed_clock() {
    if ensure_reasonable_clock; then
        log_info "Wall clock: $(date '+%F %T %Z' 2>/dev/null) (before the time service settles)"
    else
        log_warn "Wall clock could not be seeded from the RTC or the kernel build time, log timestamps may read 1970; verdicts use uptime only"
    fi
    if wait_for_time_sync "${TIME_SYNC_WAIT:-20}"; then
        log_info "Wall clock: $(date '+%F %T %Z' 2>/dev/null) (synchronized)"
    else
        log_info "Wall clock: $(date '+%F %T %Z' 2>/dev/null) (not synchronized, not needed for any check)"
    fi
}

# rbb_wait_running: wait until is-system-running leaves initializing/starting,
# print the state, set RBB_SYS_STATE and RBB_RUN_UP (uptime at that point)
rbb_wait_running() {
    rbb_t0=$(get_monotonic_seconds)
    RBB_SYS_STATE=""
    while :; do
        RBB_SYS_STATE=$(rbb_systemctl is-system-running 2>/dev/null | head -n 1)
        case "$RBB_SYS_STATE" in
            running|degraded) break ;;
        esac
        if [ $(($(get_monotonic_seconds) - rbb_t0)) -ge "$1" ]; then
            break
        fi
        sleep 2
    done
    RBB_RUN_UP=$(rbb_uptime)
    log_info "is-system-running='$RBB_SYS_STATE' after $(($(get_monotonic_seconds) - rbb_t0))s of waiting, uptime ${RBB_RUN_UP}s"
}

# rbb_state_fresh: return 0 when the recorded state is recent enough for
# --phase auto to act on it. Wall-clock time is not used, it steps at NTP
# sync (1970 to the real date) between the boots being compared. A state
# from this boot is judged by the uptime it was written at; a state from an
# earlier boot by its position in the journal boot list (-1 = the previous
# boot), or by the uptime of this boot when the journal is volatile.
# RBB_FRESH_WHY carries the evidence for the console.
rbb_state_fresh() {
    rbb_sb=$(rbb_state_get boot_id)
    rbb_su=$(rbb_state_get uptime)
    rbb_now=$(get_monotonic_seconds)
    case "$rbb_su" in ''|*[!0-9]*) rbb_su="" ;; esac
    if [ "$rbb_sb" = "$(rbb_boot_id)" ]; then
        if [ -z "$rbb_su" ]; then
            RBB_FRESH_WHY="written in this boot, no recorded uptime"
            return 1
        fi
        RBB_FRESH_WHY="written in this boot $((rbb_now - rbb_su))s of uptime ago (limit ${STATE_MAX_AGE}s)"
        [ $((rbb_now - rbb_su)) -le "$STATE_MAX_AGE" ]
        return
    fi
    rbb_bi=""
    if rbb_have journalctl; then
        rbb_bi=$(rbb_journalctl --list-boots --no-pager 2>/dev/null | journal_boot_index "$rbb_sb") || rbb_bi=""
    fi
    if [ -n "$rbb_bi" ]; then
        RBB_FRESH_WHY="journal boot list places the state boot $rbb_sb at index $rbb_bi (fresh only at -1)"
        [ "$rbb_bi" = -1 ]
        return
    fi
    RBB_FRESH_WHY="state boot $rbb_sb is not in the journal boot list, this boot is ${rbb_now}s up (limit ${STATE_MAX_AGE}s)"
    [ "$rbb_now" -le "$STATE_MAX_AGE" ]
}

# --- trigger phase: no result file, only the reboot ---------------------------
if [ -z "$ARG_ERROR" ] && [ "$PHASE" = trigger ]; then
    if [ "$(rbb_state_get pending)" != 1 ]; then
        log_info "No reboot is pending in $STATE_DIR, not rebooting"
        exit 0
    fi
    # only a reboot asked for in this boot, by a passed arm or a verify before
    # the last cycle; a pending state left by an earlier aborted run is stale
    case "$(rbb_state_get status)" in
        armed|verified-*) ;;
        *) log_info "No reboot pending from this run (status $(rbb_state_get status)), not rebooting"; exit 0 ;;
    esac
    if [ "$(rbb_state_get boot_id)" != "$(rbb_boot_id)" ]; then
        log_info "The pending reboot in $STATE_DIR was asked for in boot $(rbb_state_get boot_id), not in this boot $(rbb_boot_id), not rebooting"
        exit 0
    fi
    if ! rbb_valid_count --reboot-delay "$REBOOT_DELAY" 0 3600; then
        log_error "--reboot-delay must be a decimal between 0 and 3600, got '$REBOOT_DELAY'"
        exit 1
    fi
    # keep the armed cycle count: the trigger step is not given --cycles
    CYCLES=$(rbb_state_get cycles_total)
    rbb_state_write "$(rbb_state_get cycles_done)" 1 "$(rbb_state_get status)" || exit 1
    # triggered_up tells a verify that runs in this boot, before the reboot,
    # how long to wait for it (uptime, so a clock step cannot shorten it)
    printf 'triggered_up=%s\n' "$(get_monotonic_seconds)" >>"$STATE_DIR/state.env" || exit 1
    log_info "Rebooting the target, boot_id=$(rbb_boot_id) cycle=$(rbb_state_get cycles_done)/$(rbb_state_get cycles_total)"
    log_info "Reboot scheduled in ${REBOOT_DELAY}s (background), log $STATE_DIR/reboot.log"
    : >"$STATE_DIR/reboot.log"
    (
        trap '' HUP
        sleep "$REBOOT_DELAY"
        printf 'reboot requested boot_id=%s at %s (uptime %ss)\n' "$(rbb_boot_id)" "$(date '+%F %T')" "$(get_monotonic_seconds)"
        if rbb_reboot; then
            printf 'reboot command returned 0\n'
        else
            printf 'reboot command FAILED rc=%s\n' "$?"
        fi
    ) </dev/null >>"$STATE_DIR/reboot.log" 2>&1 &
    exit 0
fi

if ! test_result_valid_name "$TESTNAME"; then
    log_error "Invalid --result-name $TESTNAME"
    exit 1
fi
RES_FILE="./$TESTNAME.res"
case "$STATE_DIR" in
    /*) ;;
    *) STATE_DIR="$(pwd)/$STATE_DIR" ;;
esac
# The result id names the phase: only the last verify publishes $TESTNAME, the
# verdict over every cycle, so an arm phase or an intermediate cycle can never
# stand in for it, also when it ends early. The file name stays $TESTNAME.res
# for send-to-lava.sh.
ARM_ID="${TESTNAME}_Arm"
# rbb_verify_id: result id of the verify phase the state is waiting for
rbb_verify_id() {
    rbb_vd=$(rbb_state_get cycles_done)
    rbb_vt=$(rbb_state_get cycles_total)
    case "$rbb_vd" in ''|*[!0-9]*) rbb_vd=0 ;; esac
    case "$rbb_vt" in ''|*[!0-9]*) rbb_vt=0 ;; esac
    if [ $((rbb_vd + 1)) -lt "$rbb_vt" ]; then
        printf '%s_Cycle%s' "$TESTNAME" $((rbb_vd + 1))
    else
        printf '%s' "$TESTNAME"
    fi
}
case "$PHASE" in
    arm) RESULT_ID="$ARM_ID" ;;
    verify) RESULT_ID=$(rbb_verify_id) ;;
    *) RESULT_ID="$TESTNAME" ;;
esac
test_result_init "$RESULT_ID" "$RES_FILE" || exit 1
# an arm that ends at a gate below must not leave an earlier pending reboot
[ "$PHASE" = arm ] && rm -f "$STATE_DIR/state.env" 2>/dev/null
trap 'test_result_finish FAIL "$RESULT_ID interrupted"' HUP INT TERM

log_info "------------------- Starting $TESTNAME Testcase ----------------------------"
if [ -n "$ARG_ERROR" ]; then
    usage
    test_result_finish FAIL "Invalid or incomplete argument: $ARG_ERROR"
fi
case "$PHASE" in
    arm|verify|auto) ;;
    *) test_result_finish FAIL "Unsupported --phase $PHASE, use arm, verify, trigger or auto" ;;
esac
rbb_valid_count --cycles "$CYCLES" 1 100 || test_result_finish FAIL "--cycles must be a decimal between 1 and 100"
rbb_valid_count --boot-timeout "$BOOT_TO" 1 3600 || test_result_finish FAIL "--boot-timeout must be a decimal between 1 and 3600"
rbb_valid_count --restore-timeout "$RESTORE_TO" 0 3600 || test_result_finish FAIL "--restore-timeout must be a decimal between 0 and 3600"
rbb_valid_count --reboot-delay "$REBOOT_DELAY" 0 3600 || test_result_finish FAIL "--reboot-delay must be a decimal between 0 and 3600"
rbb_valid_count --max-running-uptime "$MAX_RUNNING_UPTIME" 0 86400 || test_result_finish FAIL "--max-running-uptime must be a decimal between 0 and 86400"
rbb_valid_count --state-max-age "$STATE_MAX_AGE" 1 31536000 || test_result_finish FAIL "--state-max-age must be a decimal between 1 and 31536000"

# auto: verify a fresh pending reboot, otherwise start a new run
if [ "$PHASE" = auto ]; then
    PHASE=arm
    RESULT_ID="$ARM_ID"
    if [ "$(rbb_state_get pending)" = 1 ]; then
        if rbb_state_fresh; then
            log_info "Pending reboot state is fresh: $RBB_FRESH_WHY"
            PHASE=verify
            RESULT_ID=$(rbb_verify_id)
        else
            log_warn "Discarding a stale pending state ($RBB_FRESH_WHY), arming a new run"
        fi
    fi
    # nothing is recorded yet, so the result restarts under the resolved id
    test_result_init "$RESULT_ID" "$RES_FILE" || exit 1
fi

# A verify phase runs after an arm that passed as root with a writable state
# directory, so losing either across the reboot is a FAIL of that cycle.
if [ "${RBB_UID:-$(id -u 2>/dev/null)}" != 0 ]; then
    [ "$PHASE" = verify ] && test_result_finish FAIL "Not root in the verify phase, the arm phase that reached the reboot ran as root"
    test_result_finish SKIP "Not root, the suite reads systemd state and reboots the target"
fi
if ! mkdir -p "$STATE_DIR" 2>/dev/null || [ ! -w "$STATE_DIR" ]; then
    if [ "$PHASE" = verify ] && [ -d "$STATE_DIR/baseline" ]; then
        log_info "State directory filesystem: $(path_fs_type "$STATE_DIR" "$RBB_MOUNTS" || printf unknown)"
        awk -v p="$STATE_DIR" '$2 == "/" || index(p, $2 "/") == 1 { print "    [MOUNT] " $0 }' "$RBB_MOUNTS" 2>/dev/null
        test_result_finish FAIL "State directory $STATE_DIR was writable at arm and is read-only after the reboot (filesystem remounted read-only?)"
    fi
    test_result_finish SKIP "No writable persistent state directory: cannot create or write $STATE_DIR"
fi
log_info "Tunables: PHASE=$PHASE STATE_DIR=$STATE_DIR CYCLES=$CYCLES BOOT_TO=$BOOT_TO RESTORE_TO=$RESTORE_TO boot_id=$(rbb_boot_id) kernel=$(uname -r)"
rbb_seed_clock

OUT_DIR=$(test_create_run_directory "$(pwd)/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create diagnostics under $(pwd)/results"

# --- arm ------------------------------------------------------------------------
if [ "$PHASE" = arm ]; then
    # first, so an arm that ends early leaves no earlier pending reboot for the trigger
    rm -f "$STATE_DIR/kpi.tsv" "$STATE_DIR/state.env" "$STATE_DIR/failed-units.base" "$STATE_DIR/pstore.base" \
        "$STATE_DIR/boots.tsv" "$STATE_DIR/reboot.log"
    rm -rf "$STATE_DIR/baseline"
    fst=$(path_fs_type "$STATE_DIR" "$RBB_MOUNTS" || printf unknown)
    case "$fst" in
        tmpfs|ramfs|devtmpfs)
            test_result_finish SKIP "$STATE_DIR is on $fst and does not survive a reboot, no persistent state directory"
            ;;
    esac
    if ! rbb_have systemctl; then
        test_result_finish SKIP "systemctl is not available, the image has no systemd to judge the boot with"
    fi
    rbb_wait_running "$BOOT_TO"
    case "$RBB_SYS_STATE" in
        running|degraded) ;;
        *) test_result_finish FAIL "Baseline system state is '$RBB_SYS_STATE' after ${BOOT_TO}s, a reboot comparison needs a settled system" ;;
    esac
    rbb_failed_units "$STATE_DIR/failed-units.base"
    printf '%s\n' "$RBB_SYS_STATE" >"$STATE_DIR/system-state.base"
    rbb_pstore_list >"$STATE_DIR/pstore.base"
    rbb_snapshot "$STATE_DIR/baseline" || test_result_finish FAIL "Cannot write the baseline under $STATE_DIR"
    log_info "Baseline system state: $RBB_SYS_STATE, failed units: $(wc -l <"$STATE_DIR/failed-units.base" | tr -d ' ')"
    log_file_with_label FAILED-UNITS-BASE "$STATE_DIR/failed-units.base" 30
    log_file_with_label REMOTEPROC-BASE "$STATE_DIR/baseline/remoteproc.txt" 30
    log_file_with_label NET-CARRIER-BASE "$STATE_DIR/baseline/net-carrier.txt" 30
    log_file_with_label BLOCK-BASE "$STATE_DIR/baseline/block.txt" 30
    log_file_with_label NODES-BASE "$STATE_DIR/baseline/nodes.txt" 30
    log_info "Baseline bound drivers: $(wc -l <"$STATE_DIR/baseline/drivers.txt" | tr -d ' ')"
    if [ "$RBB_SYS_STATE" = degraded ]; then
        log_warn "Baseline is degraded, verify accepts degraded only with failed units inside the baseline set"
    fi
    # boots.tsv: cycle, boot_id, cycle verdict, uptime at running; cycle 0 is the arm boot
    arm_ms=$(rbb_boot_finish_ms)
    printf '0\t%s\tarm\t%s\n' "$(rbb_boot_id)" "${arm_ms:--}" >"$STATE_DIR/boots.tsv" ||
        test_result_finish FAIL "Cannot write $STATE_DIR/boots.tsv"
    rbb_state_write 0 1 armed || test_result_finish FAIL "Cannot write $STATE_DIR/state.env"
    log_info "[REBOOT-CYCLE] cycle=0/$CYCLES phase=arm boot_id=$(rbb_boot_id) boot_finished=${arm_ms:-unknown}ms running_polled_uptime=${RBB_RUN_UP}s system=$RBB_SYS_STATE"
    test_result_finish PASS "Armed at boot_id $(rbb_boot_id): baseline recorded, $CYCLES reboot cycle(s) to verify; this is the arm result, the verdict is $TESTNAME from the last verify phase"
fi

# --- verify ---------------------------------------------------------------------
# A verify phase runs only after an armed reset; without one it has nothing to
# compare, which is a setup failure of the job, not a reason to skip.
if [ ! -d "$STATE_DIR/baseline" ] || [ -z "$(rbb_state_get cycles_total)" ] || [ ! -s "$STATE_DIR/boots.tsv" ]; then
    test_result_finish FAIL "No armed baseline in $STATE_DIR: the arm phase did not run or did not pass before this verify phase"
fi
if [ "$(rbb_state_get pending)" != 1 ]; then
    test_result_finish FAIL "No reboot is pending in $STATE_DIR (status $(rbb_state_get status), $(rbb_state_get cycles_done)/$(rbb_state_get cycles_total) cycles done): this verify phase has no reset before it"
fi
CYCLES=$(rbb_state_get cycles_total)
done_before=$(rbb_state_get cycles_done)
case "$done_before" in ''|*[!0-9]*) done_before=0 ;; esac
cycle=$((done_before + 1))
last=0
[ "$cycle" -ge "$CYCLES" ] && last=1
# RESULT_ID was resolved from the same state by rbb_verify_id
vstart=$(get_monotonic_seconds)
old_boot=$(rbb_state_get boot_id)
new_boot=$(rbb_boot_id)
log_info "Verify cycle $cycle/$CYCLES (result $RESULT_ID): previous boot_id=$old_boot current boot_id=$new_boot uptime=$(rbb_uptime)s"

if [ "$old_boot" = "$new_boot" ]; then
    # same boot_id: triggered_up is an uptime of this same boot
    trig=$(rbb_state_get triggered_up)
    case "$trig" in ''|*[!0-9]*) trig="" ;; esac
    if [ -n "$trig" ]; then
        deadline=$((trig + REBOOT_DELAY + RBB_GRACE))
        log_info "Reboot has not happened yet (boot_id unchanged), waiting until uptime ${deadline}s (triggered at ${trig}s, delay ${REBOOT_DELAY}s + grace ${RBB_GRACE}s, now $(get_monotonic_seconds)s)"
        while [ "$(get_monotonic_seconds)" -lt "$deadline" ] && [ "$(rbb_boot_id)" = "$old_boot" ]; do
            sleep 2
        done
        new_boot=$(rbb_boot_id)
    fi
fi

vfail=0
rbb_fail() {
    vfail=1
    test_result_record FAIL "$1"
}
c_boot=PASS c_running=- c_units=- c_restore=- c_restart=- c_pstore=- c_bootlog=- c_kpi=-
t_running=- t_restore=-
RBB_RUN_UP=- kpi_ms=- kpi_src=-
if [ "$old_boot" = "$new_boot" ]; then
    log_file_with_label REBOOT-LOG "$STATE_DIR/reboot.log" 20
    rbb_fail "Cycle $cycle/$CYCLES: boot_id $new_boot did not change, the target did not reboot"
    c_boot=FAIL-unchanged
elif awk -F'\t' -v b="$new_boot" '$2 == b { f = 1 } END { exit !f }' "$STATE_DIR/boots.tsv"; then
    log_file_with_label BOOTS "$STATE_DIR/boots.tsv" 110
    rbb_fail "Cycle $cycle/$CYCLES: boot_id $new_boot was already recorded by an earlier phase, this is not a new boot"
    c_boot=FAIL-repeated
elif ! rbb_have systemctl; then
    rbb_fail "Cycle $cycle/$CYCLES: systemctl was available at arm and is missing after the reboot"
    c_boot=FAIL-no-systemctl
else
    test_result_record PASS "Cycle $cycle/$CYCLES: new boot_id $new_boot (previous $old_boot)"
fi

if [ "$c_boot" = PASS ]; then
    # 1. the system reaches running within BOOT_TO
    t_wait0=$(get_monotonic_seconds)
    rbb_wait_running "$BOOT_TO"
    t_running=$(($(get_monotonic_seconds) - t_wait0))
    # KPI: when systemd finished the boot, not when this phase first polled
    # (that is after LAVA's login and the test shell start)
    kpi_ms=$(rbb_boot_finish_ms)
    kpi_src=systemd-FinishTimestampMonotonic
    if [ -z "$kpi_ms" ]; then
        kpi_ms=$((RBB_RUN_UP * 1000))
        kpi_src=polled-uptime
    fi
    log_info "Boot finished at ${kpi_ms} ms of uptime (source $kpi_src), first polled running state at ${RBB_RUN_UP}s"
    base_state=$(cat "$STATE_DIR/system-state.base" 2>/dev/null)
    rbb_failed_units "$OUT_DIR/failed-units.now"
    grep -vxF -f "$STATE_DIR/failed-units.base" "$OUT_DIR/failed-units.now" >"$OUT_DIR/failed-units.new" 2>/dev/null
    if [ ! -s "$STATE_DIR/failed-units.base" ]; then
        cp "$OUT_DIR/failed-units.now" "$OUT_DIR/failed-units.new"
    fi
    case "$RBB_SYS_STATE" in
        running)
            test_result_record PASS "Cycle $cycle/$CYCLES: is-system-running reached running at uptime ${RBB_RUN_UP}s"
            c_running=PASS
            ;;
        degraded)
            if [ "$base_state" = degraded ] && [ ! -s "$OUT_DIR/failed-units.new" ]; then
                test_result_record PASS "Cycle $cycle/$CYCLES: degraded as in the baseline, no new failed unit (uptime ${RBB_RUN_UP}s)"
                c_running=PASS
            else
                rbb_fail "Cycle $cycle/$CYCLES: system is degraded (baseline '$base_state'), failed units: $(tr '\n' ' ' <"$OUT_DIR/failed-units.now")"
                c_running=FAIL
            fi
            ;;
        *)
            rbb_fail "Cycle $cycle/$CYCLES: is-system-running is '$RBB_SYS_STATE' after ${BOOT_TO}s, it did not reach running"
            c_running=FAIL
            rbb_systemctl list-jobs --no-pager 2>&1 | head -n 20 | sed 's/^/    [JOBS] /'
            ;;
    esac
    # 2. no failed unit beyond the baseline
    if [ -s "$OUT_DIR/failed-units.new" ]; then
        log_file_with_label FAILED-UNITS-NEW "$OUT_DIR/failed-units.new" 30
        for fu in $(head -n 5 "$OUT_DIR/failed-units.new"); do
            rbb_systemctl status --no-pager --lines=5 "$fu" 2>&1 | head -n 12 | sed 's/^/    [UNIT] /'
        done
        rbb_fail "Cycle $cycle/$CYCLES: new failed unit(s) beyond the baseline: $(tr '\n' ' ' <"$OUT_DIR/failed-units.new")"
        c_units=FAIL
    else
        test_result_record PASS "Cycle $cycle/$CYCLES: no failed unit beyond the baseline ($(wc -l <"$STATE_DIR/failed-units.base" | tr -d ' ') baseline)"
        c_units=PASS
    fi
    # 3. remoteprocs, interfaces, block devices, device nodes, drivers, polled
    rstart=$(get_monotonic_seconds)
    while :; do
        rbb_snapshot "$OUT_DIR/current" || break
        if rbb_compare "$STATE_DIR/baseline" "$OUT_DIR/current" "$OUT_DIR/regressions.txt"; then
            break
        fi
        if [ $(($(get_monotonic_seconds) - rstart)) -ge "$RESTORE_TO" ]; then
            break
        fi
        sleep 3
    done
    t_restore=$(($(get_monotonic_seconds) - rstart))
    log_info "Restore check took ${t_restore}s (limit ${RESTORE_TO}s)"
    log_file_with_label REMOTEPROC-NOW "$OUT_DIR/current/remoteproc.txt" 30
    log_file_with_label NET-CARRIER-NOW "$OUT_DIR/current/net-carrier.txt" 30
    log_file_with_label BLOCK-NOW "$OUT_DIR/current/block.txt" 30
    log_file_with_label NODES-NOW "$OUT_DIR/current/nodes.txt" 30
    log_info "Bound drivers now: $(wc -l <"$OUT_DIR/current/drivers.txt" | tr -d ' ') baseline: $(wc -l <"$STATE_DIR/baseline/drivers.txt" | tr -d ' ')"
    if [ -s "$OUT_DIR/regressions.txt" ]; then
        log_file_with_label REGRESSIONS "$OUT_DIR/regressions.txt" 40
        rbb_fail "Cycle $cycle/$CYCLES: baseline not restored within ${RESTORE_TO}s: $(head -n 3 "$OUT_DIR/regressions.txt" | tr '\n' ';')"
        c_restore=FAIL
    else
        test_result_record PASS "Cycle $cycle/$CYCLES: remoteprocs, interfaces with carrier, block devices, device nodes and bound drivers match the baseline"
        c_restore=PASS
    fi
    # 4. this run's warm reboot made the new boot: the trigger of the previous
    # boot logged its request (written and synced before the reboot command,
    # so a power reset, watchdog bite or crash before it leaves no line), and
    # a persistent journal that holds the previous boot shows its shutdown
    if grep -F "reboot requested boot_id=$old_boot " "$STATE_DIR/reboot.log" >"$OUT_DIR/reboot-request.txt" 2>/dev/null; then
        test_result_record PASS "Cycle $cycle/$CYCLES: the trigger of boot $old_boot requested this reboot: $(head -n 1 "$OUT_DIR/reboot-request.txt")"
        c_restart=PASS
    else
        log_file_with_label REBOOT-LOG "$STATE_DIR/reboot.log" 20
        rbb_fail "Cycle $cycle/$CYCLES: $STATE_DIR/reboot.log has no reboot request from boot $old_boot, the target was reset by something other than this run's warm reboot (power reset, watchdog or crash)"
        c_restart=FAIL-no-request
    fi
    prev_journal="$OUT_DIR/journal-prev-boot.log"
    prev_index=""
    if rbb_have journalctl; then
        prev_index=$(rbb_journalctl --list-boots --no-pager 2>/dev/null | journal_boot_index "$old_boot") || prev_index=""
    fi
    if [ "$prev_index" = -1 ] && rbb_journalctl -b -1 --no-pager >"$prev_journal" 2>&1 && [ -s "$prev_journal" ]; then
        # end-of-shutdown markers of the system manager (PID 1), journald and
        # the kernel only, in the tail of that boot: target stops such as the
        # initrd switch-root happen in every boot, and a user manager reaches
        # its own Shutdown target when a login session ends
        if tail -n 300 "$prev_journal" |
            grep -E 'systemd\[1\]: Reached target (System Reboot|System Shutdown|Late Shutdown Services|Final Step|Reboot|Shutdown)|systemd-journald\[[0-9]+\]: Journal stopped|systemd-shutdown\[1\]|reboot: Restarting system' |
            tail -n 6 >"$OUT_DIR/reboot-reason.txt" && [ -s "$OUT_DIR/reboot-reason.txt" ]; then
            log_file_with_label REBOOT-REASON "$OUT_DIR/reboot-reason.txt" 10
            test_result_record PASS "Cycle $cycle/$CYCLES: the persistent journal of boot $old_boot shows an orderly shutdown"
        else
            tail -n 12 "$prev_journal" | sed 's/^/    [PREV-JOURNAL] /'
            rbb_fail "Cycle $cycle/$CYCLES: the persistent journal of boot $old_boot ends without an orderly shutdown (no reboot or shutdown target, systemd-shutdown or journal stop line)"
            c_restart=FAIL-no-shutdown
        fi
        # fault signatures only in kernel messages, a service may log the same words
        if rbb_journalctl -k -b -1 --no-pager 2>/dev/null |
            grep -E 'Kernel panic|Oops[: ]|Unable to handle kernel|Internal error: ' >"$OUT_DIR/prev-panic.txt"; then
            log_file_with_label PREV-BOOT-FAULT "$OUT_DIR/prev-panic.txt" 20
            rbb_fail "Cycle $cycle/$CYCLES: the kernel log of boot $old_boot records a panic or oops"
            c_restart=FAIL-panic
        fi
    else
        log_info "The journal holds no previous boot $old_boot (index '${prev_index:-none}', volatile or rotated journal), the reboot request above is the restart evidence"
        [ "$c_restart" = PASS ] && c_restart=PASS-volatile-journal
    fi
    rbb_pstore_list >"$OUT_DIR/pstore.now"
    grep -vxF -f "$STATE_DIR/pstore.base" "$OUT_DIR/pstore.now" >"$OUT_DIR/pstore.new" 2>/dev/null
    [ -s "$STATE_DIR/pstore.base" ] || cp "$OUT_DIR/pstore.now" "$OUT_DIR/pstore.new"
    pcrash=0
    while read -r pf pck; do
        [ -n "$pf" ] || continue
        log_info "New pstore record: $pf (cksum $pck)"
        case "${pf##*/}" in
            dmesg-*|dmesg.txt)
                if grep -qE 'Kernel panic|Oops[: ]|Unable to handle kernel|BUG: |Internal error: ' "$pf" 2>/dev/null; then
                    pcrash=1
                    grep -E 'Kernel panic|Oops[: ]|Unable to handle kernel|BUG: |Internal error: ' "$pf" | head -n 5 | sed "s|^|    [PSTORE $pf] |"
                fi
                ;;
        esac
    done <"$OUT_DIR/pstore.new"
    # the next cycle compares with this boot, so one crash record is reported once
    cp "$OUT_DIR/pstore.now" "$STATE_DIR/pstore.base" || rbb_fail "Cannot update $STATE_DIR/pstore.base"
    if [ "$pcrash" -eq 1 ]; then
        rbb_fail "Cycle $cycle/$CYCLES: pstore holds a new crash record (panic or oops), the reboot was not clean"
        c_pstore=FAIL
    else
        test_result_record PASS "Cycle $cycle/$CYCLES: pstore has no new crash record ($(wc -l <"$OUT_DIR/pstore.new" | tr -d ' ') new file(s))"
        c_pstore=PASS
    fi
    # 5. panic or oops in the boot log
    if rbb_dmesg >"$OUT_DIR/dmesg-boot.log" 2>&1 && [ -s "$OUT_DIR/dmesg-boot.log" ]; then
        if grep -E 'Kernel panic|Oops[: ]|Unable to handle kernel|BUG: |Internal error: ' "$OUT_DIR/dmesg-boot.log" >"$OUT_DIR/boot-faults.txt"; then
            log_file_with_label BOOT-FAULT "$OUT_DIR/boot-faults.txt" 30
            rbb_fail "Cycle $cycle/$CYCLES: panic or oops in the boot log"
            c_bootlog=FAIL
        else
            test_result_record PASS "Cycle $cycle/$CYCLES: no panic or oops in the boot log"
            c_bootlog=PASS
        fi
    else
        tail -n 5 "$OUT_DIR/dmesg-boot.log" 2>/dev/null | sed 's/^/    [DMESG] /'
        rbb_fail "Cycle $cycle/$CYCLES: the kernel log of the new boot is unreadable or empty, no fault verdict possible"
        c_bootlog=FAIL-unreadable
    fi
    # 6. KPI: uptime when the system reached running
    printf '%s\t%s\n' "$cycle" "$kpi_ms" >>"$STATE_DIR/kpi.tsv"
    log_info "[REBOOT-KPI] cycle=$cycle boot_finished_ms=$kpi_ms source=$kpi_src goal=${MAX_RUNNING_UPTIME}s (0 = none)"
    c_kpi=PASS
    if [ "$MAX_RUNNING_UPTIME" -gt 0 ] && [ "$kpi_ms" -gt $((MAX_RUNNING_UPTIME * 1000)) ]; then
        rbb_fail "Cycle $cycle/$CYCLES: the boot finished at ${kpi_ms} ms of uptime ($kpi_src), later than the ${MAX_RUNNING_UPTIME}s goal"
        c_kpi=FAIL
    fi
fi

cycle_verdict=PASS
[ "$vfail" -ne 0 ] && cycle_verdict=FAIL
if ! printf '%s\t%s\t%s\t%s\n' "$cycle" "$new_boot" "$cycle_verdict" "$kpi_ms" >>"$STATE_DIR/boots.tsv"; then
    test_result_record FAIL "Cannot append cycle $cycle to $STATE_DIR/boots.tsv"
    cycle_verdict=FAIL
fi
log_info "[REBOOT-CYCLE] cycle=$cycle/$CYCLES boot_id=$new_boot previous_boot_id=$old_boot boot_finished=${kpi_ms}ms($kpi_src) running_polled_uptime=${RBB_RUN_UP}s wait_running=${t_running}s restore=${t_restore}s verify=$(($(get_monotonic_seconds) - vstart))s checks: new_boot=$c_boot running=$c_running failed_units=$c_units restore=$c_restore restart=$c_restart pstore=$c_pstore boot_log=$c_bootlog kpi=$c_kpi verdict=$cycle_verdict"

# Cycles 1 to CYCLES-1 keep a reboot pending even when they fail, so the job's
# remaining login boots and verify phases run and the verdict counts them.
if [ "$last" -eq 0 ]; then
    rbb_state_write "$cycle" 1 "verified-$cycle" || test_result_finish FAIL "Cannot write $STATE_DIR/state.env"
    if [ "$cycle_verdict" = FAIL ]; then
        test_result_finish FAIL
    fi
    test_result_finish PASS "Cycle $cycle/$CYCLES restores the baseline at boot_id $new_boot; the trigger step reboots for cycle $((cycle + 1))"
fi

# Last cycle: the verdict needs CYCLES distinct new boot_ids, verified in
# sequence (cycle 1 to CYCLES, each once), every one with a PASS cycle verdict.
log_file_with_label BOOTS "$STATE_DIR/boots.tsv" 110
summary=$(awk -F'\t' -v total="$CYCLES" '
    NR == 1 { if ($1 != 0 || $3 != "arm") bad = bad " no-arm-record"; seen[$2] = 1; next }
    {
        n++
        if ($1 != n) bad = bad " cycle-" $1 "-out-of-sequence"
        else if ($2 in seen) dup = dup " " $1
        else if ($3 == "PASS") ok++
        if ($3 != "PASS") failed = failed " " $1
        seen[$2] = 1
    }
    END { printf "%d|%d|%s|%s|%s\n", ok, n, failed, dup, bad }' "$STATE_DIR/boots.tsv")
v_ok=${summary%%|*}
summary=${summary#*|}
v_runs=${summary%%|*}
summary=${summary#*|}
v_failed=${summary%%|*}
summary=${summary#*|}
v_dup=${summary%%|*}
v_bad=${summary#*|}
log_info "[REBOOT-VERDICT] verified_new_boots=$v_ok/$CYCLES verify_phases=$v_runs failed_cycles=[${v_failed# }] repeated_boot_ids=[${v_dup# }] sequence_errors=[${v_bad# }]"
if [ -s "$STATE_DIR/kpi.tsv" ]; then
    sort -k2,2n "$STATE_DIR/kpi.tsv" | awk -F'\t' '$2 ~ /^[0-9]+$/ { v[++n] = $2 } END {
        if (n) printf "[REBOOT-KPI] boot_finished_ms samples=%d min=%d median=%d max=%d\n", n, v[1], v[int((n + 1) / 2)], v[n] }'
    cp "$STATE_DIR/kpi.tsv" "$OUT_DIR/kpi.tsv"
    log_file_with_label KPI-TABLE "$OUT_DIR/kpi.tsv" 100
fi
if [ "$v_ok" -eq "$CYCLES" ] && [ "$v_runs" -eq "$CYCLES" ] && [ -z "$v_bad" ] && [ -z "$v_dup" ] && [ -z "$v_failed" ]; then
    rbb_state_write "$cycle" 0 "done" || test_result_finish FAIL "Cannot write $STATE_DIR/state.env"
    test_result_finish PASS "All $CYCLES back-to-back reboot cycles restored the baseline: $v_ok/$CYCLES distinct new boot_ids verified in sequence"
fi
rbb_state_write "$cycle" 0 "failed" || true
test_result_finish FAIL "$v_ok/$CYCLES distinct new boot_ids verified in sequence (verify phases $v_runs, failed cycles [${v_failed# }], repeated boot_ids [${v_dup# }], sequence errors [${v_bad# }])"
