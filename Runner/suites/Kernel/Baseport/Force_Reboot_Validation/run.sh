#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Force_Reboot_Validation: phased check of an unclean `reboot -f`.
# arm    records the boot id, a kernel log marker in a journal kept across
#        the reset (reboot_mark_boot binds it below the state directory when
#        /var/log is volatile), the pstore backend and a synced payload, then
#        schedules `reboot -f` (no orderly service stop).
# verify requires a new boot id within a timeout, an intact payload, no
#        filesystem error in the new boot and no pstore crash record of the
#        armed boot, then reads the armed boot's log after the marker from
#        the journal, or from a pstore console record holding the marker, and
#        requires no orderly stop sequence and no kernel oops in it. When no
#        such log exists the cycle passes on its proven checks and the result
#        names the unproven ones. Each verify arms the next cycle until
#        ITERATIONS cycles were verified.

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
# shellcheck disable=SC1090,SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_system.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_reboot_cycle.sh"

TESTNAME=${FORCE_REBOOT_TESTNAME:-Force_Reboot_Validation}
RES_DIR=${FORCE_REBOOT_RES_DIR:-$SCRIPT_DIR}
PHASE=verify
STATE_DIR=/var/lib/$TESTNAME
ITERATIONS=${FORCE_REBOOT_DEFAULT_ITERATIONS:-1}
DELAY=5
BOOT_TIMEOUT=300
TRIGGER=background
REQUIRE_PREV_LOG=0
PAYLOAD_KIB=1024
POLL_SECONDS=2
KPI_MODE=${FORCE_REBOOT_KPI:-0}
MAX_BOOT_SECONDS=""
WARMUP=1
PSTORE_MOUNTED=0
# 1 when the job still expects a boot after this run: an orderly fallback
# reboot then follows any result that schedules no forced reset.
FRV_RESET_EXPECTED=0
# Verify steps the job still runs after a reset that is not issued, and the
# step that stopped the run; frv_finish records them for the later verifies.
FRV_LEFT=""
FRV_STOPPED=""
FRV_AUTO=0

usage() {
    cat <<EOF
Usage: $0 [--phase arm|verify|auto] [--state-dir DIR] [--iterations N]
          [--delay S] [--boot-timeout S] [--trigger background|foreground|none]
          [--require-prev-log 0|1] [--payload-kib N] [--max-boot-seconds S]
          [--warmup N] [--fallback-reboot 0|1] [--help]

Destructive: reboots the target with 'reboot -f' (no service stop, no unmount).
  --phase P            arm records state and schedules the reset; verify checks
                       the boot that followed and arms the next cycle; auto
                       runs verify when an armed cycle is recorded, else arm
                       (default verify)
  --state-dir DIR      persistent directory for the cycle state, the payload
                       and, on a volatile /var/log, the journal kept across
                       the reset; must not be tmpfs/ramfs (default $STATE_DIR)
  --iterations N       reset cycles to verify (default 1)
  --delay S            seconds between arm and the reset (default 5)
  --boot-timeout S     verify waits this long for a boot id change (default 300)
  --trigger T          background: detached reset after arm exits; foreground:
                       reset after the .res file is written (standalone only,
                       a LAVA step that sends the result later loses it);
                       none: the user runs 'reboot -f' (default background)
  --require-prev-log 0|1  1 fails a cycle whose previous boot log (journal or
                       pstore console) is unavailable; 0 passes it on the
                       proven checks and names the unproven ones (default 0)
  --payload-kib N      synced payload verified after every reset (default 1024)
  --max-boot-seconds S KPI mode only: FAIL when the median time-to-ready after a
                       forced reset exceeds S (default none, report only)
  --warmup N           KPI mode only: leading cycles excluded from the
                       statistics (default 1)
  --fallback-reboot 0|1  1 schedules an orderly reboot when arm, or a verify
                       with cycles left, ends without scheduling reboot -f, so
                       the next boot step of a job proceeds (default 1)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --phase|--state-dir|--iterations|--delay|--boot-timeout|--trigger|--require-prev-log|--payload-kib|--max-boot-seconds|--warmup|--fallback-reboot)
            if [ "$#" -lt 2 ]; then
                RES_FILE="$RES_DIR/$TESTNAME.res"
                test_result_init "$TESTNAME" "$RES_FILE" || exit 1
                test_result_finish FAIL "$1 needs a value"
            fi
            case "$1" in
                --phase) PHASE=$2 ;;
                --state-dir) STATE_DIR=$2 ;;
                --iterations) ITERATIONS=$2 ;;
                --delay) DELAY=$2 ;;
                --boot-timeout) BOOT_TIMEOUT=$2 ;;
                --trigger) TRIGGER=$2 ;;
                --require-prev-log) REQUIRE_PREV_LOG=$2 ;;
                --payload-kib) PAYLOAD_KIB=$2 ;;
                --max-boot-seconds) MAX_BOOT_SECONDS=$2 ;;
                --warmup) WARMUP=$2 ;;
                --fallback-reboot) REBOOT_FALLBACK=$2 ;;
            esac
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            RES_FILE="$RES_DIR/$TESTNAME.res"
            test_result_init "$TESTNAME" "$RES_FILE" || exit 1
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done

# The recorded cycle decides the phase for auto, before the result name is set.
if [ "$PHASE" = auto ]; then
    FRV_AUTO=1
    PHASE=arm
    if reboot_state_init "$STATE_DIR" && [ "$(reboot_state_get armed || true)" = 1 ]; then
        PHASE=verify
    fi
fi
if [ "$PHASE" = arm ]; then
    TESTNAME="${TESTNAME}_Arm"
fi
RES_FILE="$RES_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# With --phase auto the YAML sends whichever result file exists, so the
# other phase's file of an earlier run is removed.
if [ "$FRV_AUTO" = 1 ]; then
    case "$TESTNAME" in
        *_Arm) rm -f "$RES_DIR/${TESTNAME%_Arm}.res" ;;
        *) rm -f "$RES_DIR/${TESTNAME}_Arm.res" ;;
    esac
fi

# frv_finish <PASS|FAIL|SKIP> [message]
# Publish the result. When the job still expects a boot and no reboot -f was
# scheduled, reboot_arm_finish schedules the orderly fallback reboot first,
# so the next boot action of the job does not wait for a reset that never
# comes (--fallback-reboot 0 disables it).
frv_finish() {
    if [ "$FRV_RESET_EXPECTED" = 1 ]; then
        if [ "$1" != PASS ] && [ -n "$FRV_LEFT" ]; then
            reboot_state_set verifies_left "$FRV_LEFT" || true
            reboot_state_set stopped_at "$FRV_STOPPED ($1)" || true
        fi
        ff_log=/dev/null
        [ -z "${OUT_DIR:-}" ] || ff_log="$OUT_DIR/trigger.log"
        reboot_arm_finish "$1" "${2:-}" "$ff_log"
    fi
    test_result_finish "$1" "${2:-}"
}

reboot_phase_valid "$PHASE" || frv_finish FAIL "--phase must be arm, verify or auto, got '$PHASE'"
for frv_opt in "ITERATIONS:$ITERATIONS" "DELAY:$DELAY" "BOOT_TIMEOUT:$BOOT_TIMEOUT" "PAYLOAD_KIB:$PAYLOAD_KIB" "WARMUP:$WARMUP"; do
    frv_val=${frv_opt#*:}
    if ! is_unsigned_number "$frv_val"; then
        frv_finish FAIL "${frv_opt%%:*} must be an unsigned integer, got '$frv_val'"
    fi
done
if [ "$ITERATIONS" -lt 1 ] || [ "$PAYLOAD_KIB" -lt 1 ]; then
    frv_finish FAIL "--iterations and --payload-kib must be at least 1"
fi
if [ -n "$MAX_BOOT_SECONDS" ] && ! is_unsigned_number "$MAX_BOOT_SECONDS"; then
    frv_finish FAIL "--max-boot-seconds must be an unsigned integer, got '$MAX_BOOT_SECONDS'"
fi
case "$REBOOT_FALLBACK" in
    0|1) ;;
    *) frv_finish FAIL "--fallback-reboot must be 0 or 1, got '$REBOOT_FALLBACK'" ;;
esac
case "$TRIGGER" in
    background|foreground|none) ;;
    *) frv_finish FAIL "--trigger must be background, foreground or none, got '$TRIGGER'" ;;
esac
case "$REQUIRE_PREV_LOG" in
    0|1) ;;
    *) frv_finish FAIL "--require-prev-log must be 0 or 1, got '$REQUIRE_PREV_LOG'" ;;
esac
case "$STATE_DIR" in
    /*) ;;
    *) frv_finish FAIL "--state-dir must be an absolute path, got '$STATE_DIR'" ;;
esac

# The options are valid: an arm that ends without its forced reset reboots
# for the job's next boot step. With trigger none the user resets the
# target, so there is no fallback. Without persistent state only that first
# boot step is covered, the later verifies cannot know the run stopped.
if [ "$PHASE" = arm ] && [ "$TRIGGER" != none ]; then
    FRV_RESET_EXPECTED=1
fi
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk grep sed cat head wc tr yes find sort; then
    frv_finish SKIP "Image-provided utilities for the forced reboot check are unavailable (awk grep sed cat head wc tr yes find sort)"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    frv_finish FAIL "Cannot create evidence under CWD=$PWD"
log_info "Evidence: $OUT_DIR"
log_info "phase=$PHASE state_dir=$STATE_DIR iterations=$ITERATIONS delay=${DELAY}s boot_timeout=${BOOT_TIMEOUT}s trigger=$TRIGGER require_prev_log=$REQUIRE_PREV_LOG payload=${PAYLOAD_KIB}KiB kpi=$KPI_MODE warmup=$WARMUP max_boot_seconds=${MAX_BOOT_SECONDS:-none}"

if [ "$(id -u 2>/dev/null)" != 0 ]; then
    frv_finish SKIP "reboot -f and the persistent state directory need root"
fi

# The state directory must survive the reset: it holds the cycle state, the
# payload and, on a volatile /var/log, the journal of the armed boot.
if ! reboot_state_init "$STATE_DIR"; then
    frv_finish SKIP "No persistent cycle storage: cannot create or write $STATE_DIR, pass --state-dir on a persistent filesystem"
fi
frv_fs=$(path_fs_type "$REBOOT_STATE_DIR" "$REBOOT_MOUNTS" || printf 'unknown\n')
log_info "State directory $REBOOT_STATE_DIR is on filesystem type '$frv_fs'"
case "$frv_fs" in
    tmpfs|ramfs|devtmpfs|rootfs)
        frv_finish SKIP "No persistent cycle storage: $REBOOT_STATE_DIR is on $frv_fs and is lost by a reset, pass --state-dir on a persistent filesystem"
        ;;
esac

# From here the state is kept, so a stopped arm also records the verify
# steps left for the later verifies.
if [ "$FRV_RESET_EXPECTED" = 1 ]; then
    FRV_LEFT=$ITERATIONS
    FRV_STOPPED="arm of cycle 1/$ITERATIONS"
fi

HISTORY="$REBOOT_STATE_DIR/history"
PAYLOAD="$REBOOT_STATE_DIR/payload.bin"
KPI_FILE="$REBOOT_STATE_DIR/kpi.txt"
UNPROVEN="$REBOOT_STATE_DIR/unproven"
PSTORE_AT_ARM="$REBOOT_STATE_DIR/pstore-at-arm.txt"
FS_AT_ARM="$REBOOT_STATE_DIR/fs-errors-at-arm.txt"

# frv_cleanup
# An arm that did not schedule or record its reset clears the armed cycle,
# so the next verify does not wait for a reset that cannot come, and removes
# the journal mount unit and UEFI probe variable no verify will remove
# (reboot_arm_cleanup). A verify removes the probe whatever its result.
# A pstore mounted by this run is unmounted.
frv_cleanup() {
    if [ "$PHASE" = arm ] && [ -z "$(reboot_state_get trigger || true)" ] &&
       [ -z "$(reboot_state_get pending || true)" ] && [ "$(reboot_state_get armed || true)" = 1 ]; then
        reboot_state_set armed 0 || true
        log_info "Cleanup: cleared the armed cycle because the reset was not scheduled"
    fi
    case "$PHASE" in
        arm) reboot_arm_cleanup "$OUT_DIR" ;;
        verify) reboot_efi_probe_remove "$OUT_DIR" || true ;;
    esac
    if [ "$PSTORE_MOUNTED" -eq 1 ]; then
        umount /sys/fs/pstore 2>/dev/null || log_warn "Could not unmount the pstore mounted by this test"
        PSTORE_MOUNTED=0
    fi
    return 0
}
# shellcheck disable=SC2034 # Run by test_result_finalize.
TEST_RESULT_CLEANUP=frv_cleanup
trap frv_cleanup 0
trap 'test_result_finish FAIL "$TESTNAME was interrupted"' HUP INT TERM

if frv_pstore_state=$(reboot_pstore_mount); then
    [ "$frv_pstore_state" = mounted ] && PSTORE_MOUNTED=1
fi

# frv_sum <file>
# Print a content checksum of <file>.
frv_sum() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" 2>/dev/null | awk '{ print $1 }'
    else
        cksum "$1" 2>/dev/null | awk '{ print $1 "-" $2 }'
    fi
}

# frv_fs_errors <kernel-log>
# Print the filesystem and block error lines of a kernel log without their
# time stamps, and block I/O lines also without device names and block
# numbers (a LUN can enumerate under another name), so two boots compare. Journal replay and orphan
# cleanup are expected after reboot -f and are not errors.
frv_fs_errors() {
    grep -E 'EXT4-fs (\([^)]*\))?:? ?error|EXT4-fs.*(corrupt|inconsistent)|Remounting filesystem read-only|F2FS-fs.*(error|corrupt|inconsistent)|XFS.*(corruption|Metadata)|BTRFS (error|critical)|FAT-fs.*(error|corrupt)|SQUASHFS error|Buffer I/O error|blk_update_request: (I/O|critical)|I/O error, dev [^,]+, sector' \
        "$1" 2>/dev/null |
        sed -E 's/^(\[[^]]*\][[:space:]]*)+//; s/^[A-Z][a-z]{2} [ 0-9][0-9] [0-9:]{8} [^ ]+ kernel: //' |
        sed -E '/Buffer I\/O error|blk_update_request|I\/O error, dev /{s/(dev|device) [A-Za-z0-9_]+/\1 <dev>/g; s/(block|sector) [0-9]+/\1 <n>/g}' || true
}

# frv_arm <cycle> <total>
# Record the cycle, write and sync the payload, mark the boot in a journal
# kept across the reset, and schedule or record the reset.
frv_arm() {
    fa_cycle=$1
    fa_total=$2
    reboot_state_reset || frv_finish FAIL "Cannot write $REBOOT_STATE_FILE"
    if ! command -v reboot >/dev/null 2>&1; then
        frv_finish SKIP "The reboot command is not available, so reboot -f cannot be issued"
    fi
    if ! yes ForceRebootValidationPayload 2>/dev/null | head -c $((PAYLOAD_KIB * 1024)) >"$PAYLOAD"; then
        frv_finish FAIL "Cannot write the ${PAYLOAD_KIB} KiB payload $PAYLOAD"
    fi
    fa_sum=$(frv_sum "$PAYLOAD")
    reboot_mark_boot "${TESTNAME%_Arm}" "$REBOOT_STATE_DIR"
    case $? in
        0) log_info "Marker $(reboot_state_get marker || true) is in the $(reboot_state_get journal || true) journal" ;;
        1) log_warn "$REBOOT_REASON, the previous boot's log cannot be matched to this cycle" ;;
        *) log_warn "$REBOOT_REASON; verify falls back to a pstore console record holding the marker" ;;
    esac
    fa_backend=$(reboot_pstore_backend "$OUT_DIR/boot-kernel.log" || true)
    fa_dmesg=unknown
    [ -z "$fa_backend" ] || fa_dmesg=$(reboot_pstore_dmesg_frontend "$fa_backend")
    log_info "pstore backend: ${fa_backend:-none}, crash dump records: $fa_dmesg"
    # Filesystem error lines and the root mount mode of the armed boot: the
    # verify phase counts only what the reset added.
    frv_fs_errors "$OUT_DIR/boot-kernel.log" >"$FS_AT_ARM"
    if [ -s "$FS_AT_ARM" ]; then
        log_file_with_label "filesystem error lines already in the armed boot (not counted after the reset)" "$FS_AT_ARM" 20
    fi
    fa_root=$(awk '$2 == "/" { o = $4 } END { print o }' "$REBOOT_MOUNTS" 2>/dev/null)
    if [ "$fa_backend" = efi_pstore ]; then
        # efi_pstore keeps records only if the variable store keeps runtime
        # writes across the reset; the verify phase checks this probe.
        reboot_efi_probe_arm "$OUT_DIR" ||
            log_warn "No UEFI variable persistence probe: $(reboot_state_get efi_probe || true)"
    fi
    reboot_snapshot "$OUT_DIR" || frv_finish FAIL "Cannot record the boot state in $REBOOT_STATE_FILE"
    reboot_pstore_list "$PSTORE_AT_ARM"
    if ! { reboot_state_set cycle "$fa_cycle" &&
           reboot_state_set total "$fa_total" &&
           reboot_state_set payload_sum "$fa_sum" &&
           reboot_state_set payload_kib "$PAYLOAD_KIB" &&
           reboot_state_set pstore_backend "$fa_backend" &&
           reboot_state_set pstore_dmesg "$fa_dmesg" &&
           reboot_state_set root_opts "${fa_root:-unknown}" &&
           reboot_state_set armed 1; }; then
        frv_finish FAIL "Cannot write the cycle state $REBOOT_STATE_FILE"
    fi
    printf '%s\n' "$(reboot_boot_id)" >>"$HISTORY"
    sync
    log_info "Armed cycle $fa_cycle/$fa_total: boot_id=$(reboot_state_get pre_boot_id || true) payload_sum=$fa_sum"
    log_file_with_label state "$REBOOT_STATE_FILE" 40
    case "$TRIGGER" in
        none)
            reboot_state_set trigger "manual reboot -f" || true
            log_info "trigger=none: run 'reboot -f' yourself, then rerun this script with --phase verify"
            ;;
        background)
            # Detached, so the reset survives this shell and the YAML step end.
            if ! reboot_schedule "$DELAY" force "$OUT_DIR/trigger.log"; then
                frv_finish FAIL "Could not start the delayed reboot -f, setsid and nohup are unavailable"
            fi
            log_info "Scheduled reboot -f in ${DELAY}s (pid $(reboot_state_get trigger_pid || true))"
            ;;
        foreground)
            reboot_arm_pending force || frv_finish FAIL "Cannot record the pending reboot -f in $REBOOT_STATE_FILE"
            ;;
    esac
}

# frv_foreground_reset <message>
# Publish PASS, then reset in the foreground (reboot_trigger_pending). Only
# returns when the reset did not happen, with the result already published.
frv_foreground_reset() {
    reboot_state_set arm_status PASS || true
    test_result_finalize PASS "$1"
    sync
    sleep "$DELAY"
    log_info "Issuing reboot -f"
    reboot_trigger_pending "$OUT_DIR/trigger.log"
    log_fail "$REBOOT_REASON"
    exit 1
}

# frv_verify_cycle <cycle> <total>
# Check one reset cycle and return 0 when every proven check passed.
frv_verify_cycle() {
    fv_cycle=$1
    fv_total=$2
    fv_old=$(reboot_state_get pre_boot_id || true)
    fv_sum=$(reboot_state_get payload_sum || true)
    fv_marker=$(reboot_state_get marker || true)
    fv_journal=$(reboot_state_get journal || printf 'no record')
    if [ -z "$fv_old" ] || [ -z "$fv_sum" ]; then
        reboot_state_set armed 0 || true
        test_result_record FAIL "Cycle state $REBOOT_STATE_FILE is incomplete (pre_boot_id='$fv_old' payload_sum='$fv_sum')"
        log_file_with_label state "$REBOOT_STATE_FILE" 40
        return 1
    fi
    # The journal mount unit of the arm phase is removed; the bind it made
    # stays for this boot, so the armed boot's journal is still readable.
    reboot_journal_restore || true

    # 1. A new boot id within the timeout.
    fv_waited=0
    fv_now=$(reboot_boot_id)
    while [ "$fv_now" = "$fv_old" ] && [ "$fv_waited" -lt "$BOOT_TIMEOUT" ]; do
        if [ $((fv_waited % 10)) -eq 0 ]; then
            log_info "boot_id still $fv_old after ${fv_waited}s, waiting for the reset"
        fi
        sleep "$POLL_SECONDS"
        fv_waited=$((fv_waited + POLL_SECONDS))
        fv_now=$(reboot_boot_id)
    done
    # The cycle is consumed once the wait is over; a verify killed by the
    # reset during the wait leaves it armed for the next boot.
    reboot_state_set armed 0 || true
    if [ -z "$fv_now" ]; then
        test_result_record FAIL "Cannot read the boot id from /proc/sys/kernel/random/boot_id"
        return 1
    fi
    if [ "$fv_now" = "$fv_old" ]; then
        test_result_record FAIL "Cycle $fv_cycle/$fv_total: no reboot, boot_id is still $fv_old after ${BOOT_TIMEOUT}s"
        return 1
    fi
    if [ -s "$HISTORY" ] && grep -qxF "$fv_now" "$HISTORY"; then
        test_result_record FAIL "Cycle $fv_cycle/$fv_total: boot_id $fv_now was already used by an earlier cycle of this run"
        return 1
    fi
    test_result_record PASS "Cycle $fv_cycle/$fv_total: boot_id changed $fv_old -> $fv_now, uptime $(reboot_uptime_seconds)s"

    fv_ok=0
    # 2. Filesystem: synced payload intact, root writable, no filesystem error.
    if [ ! -f "$PAYLOAD" ]; then
        test_result_record FAIL "Cycle $fv_cycle/$fv_total: payload $PAYLOAD synced before the reset is missing"
        fv_ok=1
    else
        fv_now_sum=$(frv_sum "$PAYLOAD")
        if [ "$fv_now_sum" = "$fv_sum" ]; then
            test_result_record PASS "Cycle $fv_cycle/$fv_total: payload checksum intact ($fv_sum)"
        else
            test_result_record FAIL "Cycle $fv_cycle/$fv_total: payload checksum $fv_now_sum, expected $fv_sum written and synced before the reset"
            fv_ok=1
        fi
    fi
    if printf 'probe %s\n' "$fv_now" >"$REBOOT_STATE_DIR/probe.txt" && sync &&
       [ "$(cat "$REBOOT_STATE_DIR/probe.txt" 2>/dev/null)" = "probe $fv_now" ]; then
        test_result_record PASS "Cycle $fv_cycle/$fv_total: $REBOOT_STATE_DIR is writable after the reset"
    else
        test_result_record FAIL "Cycle $fv_cycle/$fv_total: cannot write and read back $REBOOT_STATE_DIR/probe.txt after the reset"
        fv_ok=1
    fi
    rm -f "$REBOOT_STATE_DIR/probe.txt"
    fv_root_opts=$(awk '$2 == "/" { o = $4 } END { print o }' "$REBOOT_MOUNTS" 2>/dev/null)
    fv_root_arm=$(reboot_state_get root_opts || printf 'unknown\n')
    case ",$fv_root_opts," in
        *,ro,*)
            case ",$fv_root_arm," in
                *,ro,*)
                    log_info "root mount options: $fv_root_opts (read-only in the armed boot too, $fv_root_arm)"
                    ;;
                *)
                    test_result_record FAIL "Cycle $fv_cycle/$fv_total: root is mounted read-only ($fv_root_opts) after the reset, it was '$fv_root_arm' in the armed boot"
                    fv_ok=1
                    ;;
            esac
            ;;
        *)
            log_info "root mount options: ${fv_root_opts:-unknown} (armed boot: $fv_root_arm)"
            ;;
    esac
    kernel_boot_log_capture "$OUT_DIR/cur-kernel.log" ||
        log_warn "The kernel log of this boot does not reach the boot banner (source ${KERNEL_BOOT_LOG_SOURCE:-none}), filesystem errors are checked in what is available"
    # A line the armed boot logged too (an error count kept from an earlier
    # event, a device that fails at every boot) is not caused by the reset.
    frv_fs_errors "$OUT_DIR/cur-kernel.log" >"$OUT_DIR/fs-errors-all.log"
    if [ -f "$FS_AT_ARM" ]; then
        # Per line, only occurrences beyond the armed boot's count are new,
        # so a new error matching a known block I/O line still counts.
        awk 'FILENAME == ARGV[1] { base[$0]++; next } { if (++cur[$0] > base[$0]) print }' "$FS_AT_ARM" "$OUT_DIR/fs-errors-all.log" >"$OUT_DIR/fs-errors.log"
        awk 'FILENAME == ARGV[1] { base[$0]++; next } { if (++cur[$0] <= base[$0]) print }' "$FS_AT_ARM" "$OUT_DIR/fs-errors-all.log" >"$OUT_DIR/fs-errors-known.log"
        if [ -s "$OUT_DIR/fs-errors-known.log" ]; then
            log_file_with_label "filesystem error lines the armed boot logged too (not counted)" "$OUT_DIR/fs-errors-known.log" 20
        fi
    else
        log_warn "No filesystem error baseline of the armed boot ($FS_AT_ARM), every error line of this boot counts"
        cp "$OUT_DIR/fs-errors-all.log" "$OUT_DIR/fs-errors.log"
    fi
    grep -E 'recovering journal|orphan|mounted filesystem|recovery complete|journal replay' "$OUT_DIR/cur-kernel.log" 2>/dev/null | head -n 10 >"$OUT_DIR/fs-replay.log" || true
    if [ -s "$OUT_DIR/fs-replay.log" ]; then
        log_file_with_label "journal replay (expected after reboot -f)" "$OUT_DIR/fs-replay.log" 10
    fi
    if [ -s "$OUT_DIR/fs-errors.log" ]; then
        log_file_with_label "filesystem errors new in this boot" "$OUT_DIR/fs-errors.log" 20
        test_result_record FAIL "Cycle $fv_cycle/$fv_total: $(wc -l <"$OUT_DIR/fs-errors.log" | tr -d ' ') filesystem error lines in the new boot kernel log that the armed boot did not log, see fs-errors.log"
        fv_ok=1
    else
        test_result_record PASS "Cycle $fv_cycle/$fv_total: no new filesystem error in the new boot kernel log beyond journal replay"
    fi

    # 3. pstore: no crash dump of the armed boot. A crash dump record is the
    # armed boot's when it holds the marker, also after systemd-pstore
    # archived it under /var/lib/systemd/pstore, or when it is in
    # /sys/fs/pstore and was not there at the arm (a dump whose kept tail no
    # longer reaches the marker). An archive of a record that predates the
    # arm gets a new path, so archived records count only by the marker.
    fv_backend=$(reboot_state_get pstore_backend || true)
    fv_dmesg=$(reboot_state_get pstore_dmesg || printf 'unknown\n')
    fv_probe=""
    if [ "$fv_backend" = efi_pstore ]; then
        reboot_efi_probe_verify "$OUT_DIR"
        case $? in
            0) fv_probe=kept ;;
            1) fv_probe="lost: $REBOOT_REASON" ;;
            *) fv_probe="unknown: $REBOOT_REASON" ;;
        esac
        log_info "UEFI variable persistence probe: $fv_probe"
    fi
    : >"$OUT_DIR/pstore-crash.txt"
    if [ -n "$fv_marker" ]; then
        reboot_pstore_find "$fv_marker" dmesg >>"$OUT_DIR/pstore-crash.txt" || true
    fi
    reboot_pstore_records dmesg | while IFS= read -r fv_rec; do
        case "$fv_rec" in
            "${REBOOT_PSTORE_DIRS%% *}"/*) ;;
            *) continue ;;
        esac
        awk -v f="$fv_rec" '{ sub(/^[0-9]+ /, "") } $0 == f { found = 1 } END { exit !found }' "$PSTORE_AT_ARM" 2>/dev/null ||
            printf '%s\n' "$fv_rec"
    done >>"$OUT_DIR/pstore-crash.txt"
    sort -u -o "$OUT_DIR/pstore-crash.txt" "$OUT_DIR/pstore-crash.txt"
    # A dmesg record headed Shutdown, Restart, Halt or Poweroff is the dump of
    # an orderly kernel restart (printk.always_kmsg_dump or a ramoops
    # max_reason above panic), not a crash.
    : >"$OUT_DIR/pstore-restart.txt"
    while IFS= read -r fv_rec; do
        [ -n "$fv_rec" ] || continue
        if tr -d '\000' <"$fv_rec" 2>/dev/null | head -n 3 | grep -Eq '^(Shutdown|Restart|Halt|Poweroff)#[0-9]+ Part'; then
            printf '%s\n' "$fv_rec" >>"$OUT_DIR/pstore-restart.txt"
        fi
    done <"$OUT_DIR/pstore-crash.txt"
    if [ -s "$OUT_DIR/pstore-restart.txt" ]; then
        log_file_with_label "pstore restart dumps (not crash records)" "$OUT_DIR/pstore-restart.txt" 20
        awk 'FILENAME == ARGV[1] { seen[$0] = 1; next } !($0 in seen)' "$OUT_DIR/pstore-restart.txt" "$OUT_DIR/pstore-crash.txt" >"$OUT_DIR/pstore-crash.only"
        mv -f "$OUT_DIR/pstore-crash.only" "$OUT_DIR/pstore-crash.txt"
    fi
    fv_pstore_proves=0
    if [ -s "$OUT_DIR/pstore-crash.txt" ]; then
        log_file_with_label "pstore crash records of the armed boot" "$OUT_DIR/pstore-crash.txt" 20
        while IFS= read -r fv_rec; do
            tr -d '\000' <"$fv_rec" 2>/dev/null | head -n 40
        done <"$OUT_DIR/pstore-crash.txt" | head -n 80
        test_result_record FAIL "Cycle $fv_cycle/$fv_total: pstore holds a crash record of the armed boot ($(head -n 1 "$OUT_DIR/pstore-crash.txt")), the previous boot crashed instead of resetting cleanly"
        fv_ok=1
    elif [ -z "$fv_backend" ]; then
        log_info "No pstore backend was registered in the armed boot, crash records were not checked"
    elif [ "${fv_dmesg%%:*}" = no ]; then
        log_info "The $fv_backend pstore backend keeps no crash dump records (${fv_dmesg#no: }), so its holding none does not show the absence of an oops"
    elif [ "$fv_backend" != efi_pstore ] || [ "$fv_probe" = kept ]; then
        fv_pstore_proves=1
        test_result_record PASS "Cycle $fv_cycle/$fv_total: the $fv_backend persistent store, which keeps oops and panic dumps, holds no crash record of the armed boot"
    else
        log_warn "The efi_pstore store holds no crash record of the armed boot, but that does not show the absence of an oops: whether the UEFI variable store keeps runtime writes across a reset is ${fv_probe%%:*} (${fv_probe#*: })"
    fi

    # 4. The armed boot's log after the marker: no orderly stop, no oops.
    : >"$OUT_DIR/prev-boot.log"
    fv_src=""
    fv_off=""
    if [ -n "$fv_marker" ] && fv_off=$(reboot_marker_boot_log "$fv_marker" "$OUT_DIR/prev-kernel.log"); then
        # The whole journal of that boot carries the service manager's stop
        # jobs as well; its kernel part alone is the fallback.
        journalctl -b "-$fv_off" --no-pager -o short-monotonic >"$OUT_DIR/prev-journal.log" 2>/dev/null || true
        if ! grep -qF -- "$fv_marker" "$OUT_DIR/prev-journal.log" 2>/dev/null; then
            cp "$OUT_DIR/prev-kernel.log" "$OUT_DIR/prev-journal.log"
        fi
        awk -v m="$fv_marker" 'found { print } index($0, m) { found = 1 }' \
            "$OUT_DIR/prev-journal.log" >"$OUT_DIR/prev-boot.log"
        fv_src="journal, boot -$fv_off"
        if [ "$fv_off" -gt 1 ]; then
            log_warn "Linux booted $((fv_off - 1)) more time(s) between the armed boot and this one"
        fi
    elif [ -n "$fv_marker" ] && fv_recs=$(reboot_pstore_find "$fv_marker" console); then
        # A console record holds the kernel log only: systemd-shutdown and
        # oops lines are there, the service manager's stop jobs are not.
        fv_src="pstore console"
        while IFS= read -r fv_rec; do
            [ -n "$fv_rec" ] || continue
            tr -d '\000' <"$fv_rec" 2>/dev/null |
                awk -v m="$fv_marker" 'found { print } index($0, m) { found = 1 }' >>"$OUT_DIR/prev-boot.log"
            fv_src="$fv_src $fv_rec"
        done <<EOF
$fv_recs
EOF
    fi
    if [ -n "$fv_src" ]; then
        fv_lines=$(awk 'END { print NR }' "$OUT_DIR/prev-boot.log")
        log_info "Previous boot log after the marker: $fv_lines lines from $fv_src"
        tail -n 15 "$OUT_DIR/prev-boot.log" >"$OUT_DIR/prev-tail.log"
        log_file_with_label "previous boot, last lines" "$OUT_DIR/prev-tail.log" 15
        grep -E 'systemd-shutdown|Reached target.*(Shutdown|Final Step|Reboot|Power-Off)|Sending SIG(TERM|KILL) to remaining processes|Starting (Reboot|Power-Off|System Reboot)|systemd\[1\]: Shutting down' \
            "$OUT_DIR/prev-boot.log" >"$OUT_DIR/prev-orderly.log" 2>/dev/null || true
        if [ -s "$OUT_DIR/prev-orderly.log" ]; then
            log_file_with_label "orderly stop sequence in the previous boot" "$OUT_DIR/prev-orderly.log" 20
            test_result_record FAIL "Cycle $fv_cycle/$fv_total: the previous boot log ($fv_src) shows an orderly stop sequence after the marker, so reboot -f did not skip service shutdown"
            fv_ok=1
        else
            test_result_record PASS "Cycle $fv_cycle/$fv_total: no orderly stop sequence after the marker in the previous boot log ($fv_src, $fv_lines lines)"
        fi
        grep -E 'Internal error: Oops|Unable to handle kernel|Kernel panic - not syncing|Oops: |BUG: (kernel NULL|unable to handle)' \
            "$OUT_DIR/prev-boot.log" >"$OUT_DIR/prev-oops.log" 2>/dev/null || true
        if [ -s "$OUT_DIR/prev-oops.log" ]; then
            log_file_with_label "kernel oops in the previous boot" "$OUT_DIR/prev-oops.log" 30
            test_result_record FAIL "Cycle $fv_cycle/$fv_total: kernel oops or panic after the marker in the previous boot log ($fv_src), see prev-oops.log"
            fv_ok=1
        else
            test_result_record PASS "Cycle $fv_cycle/$fv_total: no kernel oops after the marker in the previous boot log ($fv_src)"
        fi
    else
        fv_why="no journal keeps the armed boot (arm phase journal: $fv_journal) and no pstore console record holds its marker ${fv_marker:-(none was written)}"
        if [ "$REQUIRE_PREV_LOG" = 1 ]; then
            test_result_record FAIL "Cycle $fv_cycle/$fv_total: the previous boot log is required (--require-prev-log 1) but $fv_why"
            fv_ok=1
        else
            fv_missing="no orderly stop"
            if [ "$fv_pstore_proves" -eq 1 ]; then
                log_info "Cycle $fv_cycle/$fv_total: the absence of a kernel oops is shown by the $fv_backend crash records instead"
            else
                fv_missing="$fv_missing, no kernel oops"
            fi
            log_warn "Cycle $fv_cycle/$fv_total: unproven ($fv_missing): $fv_why"
            printf '%s: %s\n' "$fv_cycle" "$fv_missing" >>"$UNPROVEN"
        fi
    fi
    return "$fv_ok"
}

# frv_kpi_sample <cycle>
# Record the time systemd needed to finish booting, in seconds since the kernel
# started (FinishTimestampMonotonic), for the boot that followed the reset.
# Returns 1 when the value is unavailable or zero, with the reason printed.
frv_kpi_sample() {
    fk_val=""
    fk_waited=0
    if ! command -v systemctl >/dev/null 2>&1; then
        log_fail "KPI: systemctl is not available, the time-to-ready of the boot cannot be measured"
        return 1
    fi
    while [ "$fk_waited" -lt 120 ]; do
        fk_val=$(systemctl show -p FinishTimestampMonotonic --value 2>/dev/null)
        case "$fk_val" in
            ''|*[!0-9]*|0) fk_val="" ;;
        esac
        [ -n "$fk_val" ] && break
        sleep 2
        fk_waited=$((fk_waited + 2))
    done
    if [ -z "$fk_val" ]; then
        log_fail "KPI: systemd did not report FinishTimestampMonotonic within 120s, boot readiness cannot be measured"
        return 1
    fi
    fk_sec=$(awk -v v="$fk_val" 'BEGIN { printf "%.3f", v / 1000000 }')
    printf '%s %s\n' "$1" "$fk_sec" >>"$KPI_FILE"
    log_info "KPI sample cycle $1: time-to-ready ${fk_sec}s (systemd FinishTimestampMonotonic)"
    return 0
}

# frv_kpi_report
# Print the per-cycle table and median/min/max over the cycles after the
# warm-up, save it under the evidence directory, and apply the optional goal.
frv_kpi_report() {
    cp "$KPI_FILE" "$OUT_DIR/kpi-samples.txt" 2>/dev/null || true
    log_info "KPI table (workload: forced reset then boot to systemd finish; unit: seconds since kernel start; warm-up cycles excluded: $WARMUP)"
    awk -v w="$WARMUP" '{ printf "  cycle=%s time_to_ready_s=%s %s\n", $1, $2, ($1 <= w ? "(warm-up)" : "") }' "$KPI_FILE"
    awk -v w="$WARMUP" '$1 > w { print $2 }' "$KPI_FILE" >"$OUT_DIR/kpi-measured.txt"
    if ! fr_stats=$(numeric_min_median_max "$OUT_DIR/kpi-measured.txt"); then
        frv_finish FAIL "KPI measurement invalid: no sample after the $WARMUP warm-up cycles, use --iterations greater than --warmup"
    fi
    read -r fr_n fr_min fr_med fr_max <<EOS
$fr_stats
EOS
    log_info "KPI time_to_ready_s samples=$fr_n median=$fr_med min=$fr_min max=$fr_max"
    printf 'median_s=%s min_s=%s max_s=%s samples=%s\n' "$fr_med" "$fr_min" "$fr_max" "$fr_n" >"$OUT_DIR/kpi-summary.txt"
    if [ -n "$MAX_BOOT_SECONDS" ]; then
        if awk -v m="$fr_med" -v g="$MAX_BOOT_SECONDS" 'BEGIN { exit !(m > g) }'; then
            frv_finish FAIL "KPI goal missed: median time-to-ready ${fr_med}s exceeds ${MAX_BOOT_SECONDS}s (min=$fr_min max=$fr_max samples=$fr_n)"
        fi
        log_info "KPI goal met: median ${fr_med}s <= ${MAX_BOOT_SECONDS}s"
    fi
    KPI_SUMMARY="median=${fr_med}s min=${fr_min}s max=${fr_max}s over $fr_n samples"
}

if [ "$PHASE" = arm ]; then
    if [ "$(reboot_state_get armed || true)" = 1 ]; then
        log_warn "Discarding an armed cycle from an earlier run (boot_id=$(reboot_state_get pre_boot_id || true)); arm starts a new run"
    fi
    if [ "$KPI_MODE" = 1 ] && ! command -v systemctl >/dev/null 2>&1; then
        frv_finish SKIP "The KPI reads systemd's FinishTimestampMonotonic, and systemctl is not available, no forced reset was issued"
    fi
    if [ "$KPI_MODE" = 1 ] && [ "$ITERATIONS" -le "$WARMUP" ]; then
        frv_finish FAIL "KPI configuration invalid: --iterations $ITERATIONS must be greater than --warmup $WARMUP, no forced reset was issued"
    fi
    : >"$HISTORY"
    rm -f "$KPI_FILE" "$UNPROVEN"
    frv_arm 1 "$ITERATIONS"
    if [ "$TRIGGER" = foreground ]; then
        frv_foreground_reset "Armed cycle 1/$ITERATIONS, reboot -f follows in ${DELAY}s"
    fi
    frv_finish PASS "Armed cycle 1/$ITERATIONS: reboot -f is scheduled (trigger=$TRIGGER), rerun with --phase verify after the target is back"
fi

# verify
if [ "$(reboot_state_get armed || true)" != 1 ]; then
    # A run that stopped at a failed cycle records how many verify steps of
    # the job are still to come; each one reboots for the next.
    frv_left=$(reboot_state_get verifies_left || true)
    if is_unsigned_number "${frv_left:-}" && [ "$frv_left" -gt 0 ]; then
        frv_left=$((frv_left - 1))
        FRV_STOPPED=$(reboot_state_get stopped_at || true)
        reboot_state_set verifies_left "$frv_left" || true
        if [ "$frv_left" -gt 0 ] && [ "$TRIGGER" != none ]; then
            FRV_RESET_EXPECTED=1
        fi
        frv_finish SKIP "No armed cycle: the run stopped at ${FRV_STOPPED:-an earlier step}, so this cycle was not run"
    fi
    frv_finish SKIP "No armed cycle in $REBOOT_STATE_DIR: the arm phase did not run, did not schedule its reset or its state was lost, so there is no reset to verify"
fi
CYCLE=$(reboot_state_get cycle || true)
TOTAL=$(reboot_state_get total || true)
if ! is_unsigned_number "${CYCLE:-}" || ! is_unsigned_number "${TOTAL:-}"; then
    frv_finish FAIL "Cycle state has an invalid cycle '${CYCLE:-}' or total '${TOTAL:-}', see $REBOOT_STATE_FILE"
fi
# frv_stop
# A failed cycle ends the run. When the job has verify steps left, record
# them, so each reboots for the next, and reboot for the next one now.
frv_stop() {
    rm -f "$HISTORY" "$KPI_FILE" "$UNPROVEN"
    if [ "$CYCLE" -lt "$TOTAL" ] && [ "$TRIGGER" != none ]; then
        FRV_LEFT=$((TOTAL - CYCLE))
        FRV_STOPPED="verify of cycle $CYCLE/$TOTAL"
        FRV_RESET_EXPECTED=1
    fi
}
if ! frv_verify_cycle "$CYCLE" "$TOTAL" || [ "$TEST_RESULT_FAIL_COUNT" -gt 0 ]; then
    frv_stop
    frv_finish FAIL
fi
if [ "$KPI_MODE" = 1 ]; then
    if ! frv_kpi_sample "$CYCLE"; then
        frv_stop
        frv_finish FAIL "KPI measurement invalid for cycle $CYCLE/$TOTAL, see the KPI line above"
    fi
fi
if [ "$CYCLE" -lt "$TOTAL" ]; then
    NEXT=$((CYCLE + 1))
    log_info "Cycle $CYCLE/$TOTAL verified, arming cycle $NEXT/$TOTAL"
    # From here the cleanup is the one of an arm phase: it keeps the probe
    # and journal unit of a scheduled reset for the next verify.
    PHASE=arm
    if [ "$TRIGGER" != none ]; then
        FRV_RESET_EXPECTED=1
        FRV_LEFT=$((TOTAL - CYCLE))
        FRV_STOPPED="arm of cycle $NEXT/$TOTAL"
    fi
    frv_arm "$NEXT" "$TOTAL"
    if [ "$TRIGGER" = foreground ]; then
        frv_foreground_reset "Cycle $CYCLE/$TOTAL verified, cycle $NEXT armed, reboot -f follows in ${DELAY}s"
    fi
    frv_finish PASS "Cycle $CYCLE/$TOTAL verified, cycle $NEXT armed (trigger=$TRIGGER), rerun verify after the next boot"
fi
rm -f "$HISTORY"
UNPROVEN_NOTE=""
if [ -s "$UNPROVEN" ]; then
    log_file_with_label "unproven per cycle" "$UNPROVEN" 64
    UNPROVEN_NOTE="; unproven in cycle(s) $(awk -F': ' '{ printf "%s%s (%s)", sep, $1, $2; sep = ", " }' "$UNPROVEN"), because neither a journal nor a pstore console record kept the armed boot's log (--require-prev-log 1 makes this a FAIL)"
fi
rm -f "$UNPROVEN"
if [ "$KPI_MODE" = 1 ]; then
    frv_kpi_report
    rm -f "$KPI_FILE"
    frv_finish PASS "All $TOTAL forced reboot cycles verified, time-to-ready $KPI_SUMMARY$UNPROVEN_NOTE"
fi
if [ -n "$UNPROVEN_NOTE" ]; then
    frv_finish PASS "All $TOTAL forced reboot cycles verified: new boot id, intact payload, no filesystem error, no pstore crash record$UNPROVEN_NOTE"
fi
frv_finish PASS "All $TOTAL forced reboot cycles verified: new boot id, intact payload, no filesystem error, no pstore crash record, no orderly stop and no oops in the previous boot log"
