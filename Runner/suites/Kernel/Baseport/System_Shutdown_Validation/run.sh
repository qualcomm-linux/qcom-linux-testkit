#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# System_Shutdown_Validation: destructive, phased validation of an orderly or
# forced power-off. arm records the boot in a state file on persistent
# storage, installs a late shutdown capture unit and publishes
# System_Shutdown_Validation.res. trigger runs as the last YAML step, powers
# the board off, keeps its own System_Shutdown_Trigger.res and does nothing
# unless this boot is armed. verify, after the next boot, judges the shutdown
# from the capture, a persistent journal or a pstore console, and the
# filesystems of the new boot, and publishes System_Shutdown_Validation.res.
# See the README.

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
# shellcheck disable=SC1091
. "$TOOLS/lib_reboot_cycle.sh"

PHASE="auto"
MODE="orderly"
STATE_DIR="/var/lib/system_shutdown_validation"
STATE_DIR_SET=0
SHUTDOWN_WAIT="120"
MIN_SHUTDOWN_WAIT=30
DRY_RUN="0"
# Test hooks, also usable to judge logs collected elsewhere.
PREV_LOG=""
CUR_LOG=""
UNIT_DIR="/run/systemd/system"
BAD_OPT=""
CAPTURE_UNIT="testkit-system-shutdown-capture.service"

usage() {
    cat <<USAGE
Usage: $0 [--phase auto|arm|trigger|verify] [--mode orderly|force]
          [--state-dir DIR] [--shutdown-wait SEC] [--dry-run 0|1]
          [--prev-log FILE] [--cur-log FILE] [--pstore-dir DIR]
          [--mounts-file FILE] [--unit-dir DIR]
This suite powers the board off. arm and verify write System_Shutdown_Validation.res;
trigger does nothing unless this boot is armed, and writes System_Shutdown_Trigger.res
only when the board is still running after --shutdown-wait (at least ${MIN_SHUTDOWN_WAIT}s).
--dry-run 1 installs nothing, powers nothing off and leaves no armed state; run
without root and without --state-dir, it keeps its state under
./results/System_Shutdown_Validation/dry-run-state.
--prev-log, --cur-log, --pstore-dir, --mounts-file and --unit-dir replace the
previous-boot console log, current-boot log, pstore directories, mount table
and runtime unit directory, to judge logs collected elsewhere.
Defaults: phase=auto mode=orderly state-dir=$STATE_DIR shutdown-wait=$SHUTDOWN_WAIT dry-run=0
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --phase) PHASE="${2:-}"; shift 2 || shift ;;
        --mode) MODE="${2:-}"; shift 2 || shift ;;
        --state-dir) STATE_DIR="${2:-}"; STATE_DIR_SET=1; shift 2 || shift ;;
        --shutdown-wait) SHUTDOWN_WAIT="${2:-}"; shift 2 || shift ;;
        --dry-run) DRY_RUN="${2:-}"; shift 2 || shift ;;
        --prev-log) PREV_LOG="${2:-}"; shift 2 || shift ;;
        --cur-log) CUR_LOG="${2:-}"; shift 2 || shift ;;
        --pstore-dir) REBOOT_PSTORE_DIRS="${2:-}"; export REBOOT_PSTORE_DIRS; shift 2 || shift ;;
        --mounts-file) REBOOT_MOUNTS="${2:-}"; shift 2 || shift ;;
        --unit-dir) UNIT_DIR="${2:-}"; shift 2 || shift ;;
        -h|--help) usage; exit 0 ;;
        *) BAD_OPT="$1"; shift ;;
    esac
done

ORD_RE='Reached target[^[]*Power-?[ ]?Off|Starting[^[]*Power-?[ ]?Off|poweroff\.target|systemd-shutdown\['
FAIL_RE='Timed out stopping|Stopping timed out|Failed unmounting|Failed to unmount|Failed deactivating|Failed to stop|\[FAILED\]|stop-sigterm.*timed out|stop-sigkill|Failed with result .timeout'
FS_RE='EXT4-fs \([^)]*\): (recovery complete|orphan cleanup on readonly fs|[0-9]+ orphan inodes? deleted|[0-9]+ truncates? cleaned up)|recovering journal|not cleanly unmounted|run fsck'
POWERDOWN_RE='reboot: Power down'

TESTNAME="System_Shutdown_Validation"
case "$PHASE" in
    trigger) TESTNAME="System_Shutdown_Trigger" ;;
esac
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# Verify-phase evidence, kept under the invocation directory.
WORK="$PWD/results/System_Shutdown_Validation/run-$(date +%Y%m%d-%H%M%S 2>/dev/null)-$$"

# shellcheck disable=SC2317 # Invoked through the signal trap.
ssv_on_signal() {
    test_result_finalize FAIL "interrupted by a signal before the verdict"
    exit 1
}
trap ssv_on_signal HUP INT TERM

log_info "Selection: phase=$PHASE mode=$MODE state_dir=$STATE_DIR shutdown_wait=${SHUTDOWN_WAIT}s dry_run=$DRY_RUN"
log_info "Kernel: $(uname -r) arch=$(uname -m) uid=$(id -u)"

if [ -n "$BAD_OPT" ]; then
    usage
    test_result_finish FAIL "unknown option: $BAD_OPT"
fi
case "$PHASE" in
    auto|arm|trigger|verify) ;;
    *) test_result_finish FAIL "invalid --phase '$PHASE' (auto, arm, trigger, verify)" ;;
esac
case "$MODE" in
    orderly|force) ;;
    *) test_result_finish FAIL "invalid --mode '$MODE' (orderly, force)" ;;
esac
case "$SHUTDOWN_WAIT" in
    ''|*[!0-9]*) test_result_finish FAIL "invalid --shutdown-wait '$SHUTDOWN_WAIT' (seconds)" ;;
esac
if [ "$SHUTDOWN_WAIT" -lt "$MIN_SHUTDOWN_WAIT" ]; then
    test_result_finish FAIL "--shutdown-wait $SHUTDOWN_WAIT is below ${MIN_SHUTDOWN_WAIT}s: systemctl poweroff returns before the power-off completes"
fi
case "$DRY_RUN" in
    0|1) ;;
    *) test_result_finish FAIL "invalid --dry-run '$DRY_RUN' (0 or 1)" ;;
esac
# A dry run without root cannot write the system state dir, and never powers
# off, so its state stays under the invocation directory.
if [ "$DRY_RUN" = 1 ] && [ "$STATE_DIR_SET" -eq 0 ] && [ "$(id -u)" != 0 ]; then
    STATE_DIR="$PWD/results/System_Shutdown_Validation/dry-run-state"
    log_info "Dry run without root: state dir $STATE_DIR"
fi
if ! reboot_state_init "$STATE_DIR"; then
    test_result_finish FAIL "cannot create or write the state dir $STATE_DIR"
fi
# Absolute and symlink-free from here: the capture unit needs it.
STATE_DIR="$REBOOT_STATE_DIR"
CAPTURE_SCRIPT="$STATE_DIR/shutdown-capture.sh"
CAPTURE_JOURNAL="$STATE_DIR/shutdown-journal.log"
CAPTURE_JOBS="$STATE_DIR/shutdown-jobs.log"

CUR_BOOT=$(reboot_boot_id)
if [ -z "$CUR_BOOT" ]; then
    test_result_finish FAIL "cannot read the boot ID from /proc/sys/kernel/random/boot_id"
fi

# st <key>: one field of the arm state, empty when unset.
st() {
    reboot_state_get "$1" 2>/dev/null || true
}

# ssv_disarm: remove the capture unit and the arm state of this suite.
ssv_disarm() {
    if [ -n "$(st capture)" ] && [ "$(st capture)" != none ]; then
        systemd_shutdown_hook_remove "$UNIT_DIR" "$(st capture)" || log_warn "cannot remove $UNIT_DIR/$(st capture)"
    fi
    rm -f "$REBOOT_STATE_FILE" "$CAPTURE_SCRIPT" "$CAPTURE_JOURNAL" "$CAPTURE_JOURNAL.err" "$CAPTURE_JOBS" "$CAPTURE_JOBS.err"
    sync
}

trigger_command() {
    if [ "$MODE" = "force" ]; then
        printf '%s\n' "poweroff -f"
    elif command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        printf '%s\n' "systemctl poweroff"
    elif command -v shutdown >/dev/null 2>&1; then
        printf '%s\n' "shutdown -h now"
    else
        printf '%s\n' "poweroff"
    fi
}

# trigger_skip <reason>: nothing is armed on this boot, so there is nothing
# to power off. This step also follows the verify phase and an arm phase that
# did not pass; it publishes no result there, so it cannot hide or replace the
# published arm or verify result.
trigger_skip() {
    log_info "Trigger: $1, nothing to trigger"
    rm -f "$RES_FILE"
    exit 0
}

if [ "$PHASE" = auto ]; then
    if [ ! -s "$REBOOT_STATE_FILE" ]; then
        PHASE=armtrigger
    elif [ "$(st state)" = armed ] && [ "$(st boot_id)" = "$CUR_BOOT" ]; then
        PHASE=trigger
    else
        PHASE=verify
    fi
    log_info "auto phase resolved to $PHASE"
fi

# ---- arm ----
if [ "$PHASE" = arm ] || [ "$PHASE" = armtrigger ]; then
    if [ "$DRY_RUN" != 1 ] && [ "$(id -u)" != 0 ]; then
        test_result_finish SKIP "powering the board off needs root (uid $(id -u)), run as root, or with --dry-run 1 (state under ./results unless --state-dir is given)"
    fi
    pa_fs=$(path_fs_type "$STATE_DIR" "$REBOOT_MOUNTS" || true)
    pa_dev=$(path_block_device "$STATE_DIR" || true)
    log_info "State dir $STATE_DIR is on filesystem type '${pa_fs:-unknown}', block device ${pa_dev:-none}"
    case "$pa_fs" in
        tmpfs|ramfs|devtmpfs)
            # A dry run never powers off, so a volatile state dir is enough.
            if [ "$DRY_RUN" = 1 ]; then
                log_info "Dry run: state dir on volatile $pa_fs accepted"
            else
                test_result_finish SKIP "state dir $STATE_DIR is on volatile $pa_fs, pass --state-dir on persistent storage"
            fi ;;
    esac
    ssv_disarm
    reboot_state_reset || test_result_finish FAIL "cannot write $REBOOT_STATE_FILE"
    pa_capture=none
    if [ "$DRY_RUN" = 1 ]; then
        log_info "Dry run: the shutdown capture unit is not installed"
    elif systemd_service_is_applicable; then
        # ExecStop of the capture unit. It captures only the power-off that
        # this boot armed and triggered, from the journal cursor the trigger
        # saved, so a manual stop or another shutdown writes nothing.
        if ! cat >"$CAPTURE_SCRIPT" <<EOF
#!/bin/sh
# Written by System_Shutdown_Validation (arm phase), ExecStop of $CAPTURE_UNIT.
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
    \$t journalctl --no-pager -q --after-cursor="\$c" -o short-monotonic >'$CAPTURE_JOURNAL.tmp' 2>'$CAPTURE_JOURNAL.err'
else
    \$t journalctl --no-pager -q -b -o short-monotonic >'$CAPTURE_JOURNAL.tmp' 2>'$CAPTURE_JOURNAL.err'
fi
jrc=\$?
mv -f '$CAPTURE_JOURNAL.tmp' '$CAPTURE_JOURNAL'
printf 'capture_boot_id=%s\ncapture_uptime=%s\ncapture_journal_rc=%s\n' "\$cur" "\$up" "\$jrc" >>"\$f"
sync
\$t systemctl list-jobs --no-legend --no-pager >'$CAPTURE_JOBS' 2>'$CAPTURE_JOBS.err'
printf 'capture_jobs_rc=%s\n' "\$?" >>"\$f"
sync
exit 0
EOF
        then
            test_result_finish FAIL "cannot write the capture script $CAPTURE_SCRIPT"
        fi
        if ! systemd_shutdown_hook_install "$UNIT_DIR" "$CAPTURE_UNIT" "$STATE_DIR" "$(command -v sh)" "$CAPTURE_SCRIPT"; then
            test_result_finish FAIL "cannot install the late shutdown capture unit $UNIT_DIR/$CAPTURE_UNIT: $SYSTEMD_SHUTDOWN_HOOK_REASON"
        fi
        pa_capture="$CAPTURE_UNIT"
        log_info "Shutdown capture: $UNIT_DIR/$CAPTURE_UNIT is active; at power-off its ExecStop saves the journal from the trigger on to $CAPTURE_JOURNAL after every normal service stopped"
    else
        log_warn "No shutdown capture: ${SYSTEMD_SERVICE_APPLICABILITY_REASON:-systemd is not PID 1}; verify needs a persistent journal or a pstore console"
    fi

    if ! { reboot_state_set mode "$MODE" &&
           reboot_state_set boot_id "$CUR_BOOT" &&
           reboot_state_set capture "$pa_capture" &&
           reboot_state_set dry_run "$DRY_RUN" &&
           reboot_state_set fs_type "${pa_fs:-unknown}" &&
           reboot_state_set fs_dev "$pa_dev" &&
           reboot_state_set state armed; }; then
        ssv_disarm
        test_result_finish FAIL "cannot write the arm state $REBOOT_STATE_FILE"
    fi
    sync
    if [ "$(st boot_id)" != "$CUR_BOOT" ] || [ "$(st mode)" != "$MODE" ]; then
        log_file_with_label STATE "$REBOOT_STATE_FILE"
        ssv_disarm
        test_result_finish FAIL "arm state readback mismatch in $REBOOT_STATE_FILE (expected mode=$MODE boot_id=$CUR_BOOT), the state dir does not keep what was written"
    fi
    log_file_with_label STATE "$REBOOT_STATE_FILE"
    test_result_record PASS "armed mode=$MODE boot_id=$CUR_BOOT capture=$pa_capture dry_run=$DRY_RUN state=$REBOOT_STATE_FILE"
    test_result_finalize
    if [ "$PHASE" = arm ]; then
        exit 0
    fi
    # Standalone single-command flow: the arm result is published, trigger next.
    TESTNAME="System_Shutdown_Trigger"
    RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
    test_result_init "$TESTNAME" "$RES_FILE" || exit 1
    PHASE=trigger
fi

# ---- trigger ----
if [ "$PHASE" = trigger ]; then
    if [ ! -s "$REBOOT_STATE_FILE" ]; then
        trigger_skip "no arm state in $REBOOT_STATE_FILE (arm did not pass, or verify already consumed it)"
    fi
    if [ "$CUR_BOOT" != "$(st boot_id)" ]; then
        trigger_skip "armed boot $(st boot_id) is not the current boot $CUR_BOOT (the target already reset)"
    fi
    if [ "$(st state)" != armed ]; then
        trigger_skip "arm state is '$(st state)', not armed"
    fi
    if [ "$(st mode)" != "$MODE" ]; then
        test_result_finish FAIL "armed mode '$(st mode)' differs from --mode $MODE"
    fi
    pt_cmd=$(trigger_command)
    if [ "$DRY_RUN" = 1 ]; then
        ssv_disarm
        test_result_finish PASS "dry run: would execute '$pt_cmd' (mode=$MODE); the capture unit and the arm state are removed"
    fi
    if [ "$(st dry_run)" = 1 ]; then
        ssv_disarm
        trigger_skip "this boot was armed by a dry run, which never powers the board off (arm state removed, arm again without --dry-run)"
    fi
    if [ "$(id -u)" != 0 ]; then
        test_result_finish FAIL "root is required to power the board off"
    fi
    pt_capture=$(st capture)
    if [ "$pt_capture" != none ] && ! systemd_service_is_active "$pt_capture"; then
        pt_reason="shutdown capture unit $pt_capture was not active before the power-off ($(systemctl is-active "$pt_capture" 2>/dev/null || true))"
        reboot_state_set reason "$pt_reason" || true
        reboot_state_set state aborted || log_warn "cannot record the abort in $REBOOT_STATE_FILE"
        sync
        test_result_finish FAIL "$pt_reason, the board was not powered off"
    fi
    # The shutdown window: the journal cursor first, then a kernel log mark
    # and the uptime, so every later line of every source is after the trigger.
    pt_cursor=""
    if command -v journalctl >/dev/null 2>&1; then
        pt_cursor=$(journalctl -q -n 1 --show-cursor -o cat --no-pager 2>/dev/null | sed -n 's/^-- cursor: //p' | tail -n 1)
    fi
    pt_mark=$(reboot_marker_token System_Shutdown_Validation)
    if ! reboot_write_marker "$pt_mark"; then
        pt_mark=""
    fi
    pt_up=$(awk '{ print $1 }' /proc/uptime 2>/dev/null || true)
    log_info "Trigger window: uptime=${pt_up:-unknown}s kernel log mark=${pt_mark:-none (no writable /dev/kmsg)} journal cursor=${pt_cursor:-none}"
    if ! { reboot_state_set cursor "$pt_cursor" &&
           reboot_state_set marker "$pt_mark" &&
           reboot_state_set trigger_uptime "$pt_up" &&
           reboot_state_set state triggered; }; then
        test_result_finish FAIL "cannot update the arm state $REBOOT_STATE_FILE"
    fi
    sync
    # The power-off stops the login session that runs this step. That signal
    # is the expected outcome, not an interrupted test, so publish nothing.
    trap 'log_info "Trigger: stopped by the power-off sequence"; rm -f "$RES_FILE"; exit 0' HUP INT TERM
    log_info "Triggering $MODE power-off: $pt_cmd (boot_id=$CUR_BOOT)"
    # shellcheck disable=SC2086
    $pt_cmd
    pt_rc=$?
    log_info "Trigger command returned rc=$pt_rc, waiting up to ${SHUTDOWN_WAIT}s for power-off"
    pt_i=0
    while [ "$pt_i" -lt "$SHUTDOWN_WAIT" ]; do
        sleep 1
        pt_i=$((pt_i + 1))
    done
    # Keep the outcome for the verify phase after the board was reset by other means.
    pt_reason="board still running ${SHUTDOWN_WAIT}s after '$pt_cmd' (rc=$pt_rc)"
    reboot_state_set reason "$pt_reason" || true
    reboot_state_set state timeout || log_warn "cannot record the power-off timeout in $REBOOT_STATE_FILE"
    sync
    test_result_finish FAIL "$pt_reason"
fi

# ---- verify ----
if [ ! -s "$REBOOT_STATE_FILE" ]; then
    test_result_finish SKIP "no arm state in $REBOOT_STATE_FILE, nothing to verify (run --phase arm and trigger first)"
fi
V_MODE=$(st mode)
V_BOOT=$(st boot_id)
V_STATE=$(st state)
V_REASON=$(st reason)
V_CAPTURE=$(st capture)
V_MARK=$(st marker)
V_UP=$(st trigger_uptime)
V_FS=$(st fs_type)
V_DEV=$(st fs_dev)
V_DRY=$(st dry_run)
V_CAP_BOOT=$(st capture_boot_id)
V_CAP_UP=$(st capture_uptime)
V_CAP_RC=$(st capture_journal_rc)
# Consume the arm state and the capture on every outcome, keeping them as evidence.
if ! mkdir -p "$WORK" 2>/dev/null || [ ! -w "$WORK" ]; then
    ssv_disarm
    test_result_finish FAIL "cannot create the evidence directory $WORK, run from a writable directory (arm state consumed, arm again)"
fi
for pv_f in "$REBOOT_STATE_FILE" "$CAPTURE_JOURNAL" "$CAPTURE_JOURNAL.err" "$CAPTURE_JOBS" "$CAPTURE_JOBS.err"; do
    if [ -f "$pv_f" ]; then
        cp "$pv_f" "$WORK/" 2>/dev/null || true
    fi
done
ssv_disarm
log_info "Evidence directory: $WORK"
log_file_with_label STATE "$WORK/state.env"
log_info "Current boot_id=$CUR_BOOT"
case "$V_MODE" in
    orderly|force) ;;
    *) test_result_finish FAIL "arm state has invalid mode '$V_MODE'" ;;
esac
if [ "$V_DRY" = 1 ]; then
    test_result_finish SKIP "the arm state is from a dry run, which never powers the board off (removed, arm again without --dry-run)"
fi
if [ "$CUR_BOOT" = "$V_BOOT" ]; then
    case "$V_STATE" in
        armed) test_result_finish SKIP "armed but power-off never triggered on this boot, arm again" ;;
        aborted) test_result_finish FAIL "the trigger did not power the board off: $V_REASON" ;;
    esac
    test_result_finish FAIL "boot_id unchanged ($CUR_BOOT) after the $V_MODE trigger: the board did not power off and restart"
fi
case "$V_STATE" in
    triggered) ;;
    timeout) test_result_record FAIL "the $V_MODE power-off did not complete: $V_REASON; the board was reset by other means" ;;
    armed) test_result_finish FAIL "armed boot $V_BOOT was reset before the trigger ran, so no power-off was tested (the job reset the board or ended the arm action early)" ;;
    aborted) test_result_finish FAIL "the trigger did not power the board off: $V_REASON" ;;
    *) test_result_finish FAIL "arm state has invalid state '$V_STATE'" ;;
esac
test_result_record PASS "new boot detected: $V_BOOT -> $CUR_BOOT"

# Previous-boot evidence, each source cut to the lines after the trigger.
pv_ws="$WORK/shutdown.log"
pv_console="$WORK/console.log"
: >"$pv_ws"
: >"$pv_console"
pv_src=""
pv_console_sel=0
pv_journal=0
pv_cap=0
pv_unproven=""
if [ -n "$V_CAP_BOOT" ] && [ "$V_CAP_BOOT" = "$V_BOOT" ]; then
    pv_cap=1
fi
if [ -n "$PREV_LOG" ]; then
    if [ -r "$PREV_LOG" ]; then
        pv_console_sel=1
        log_lines_after_mark "$PREV_LOG" "$V_MARK" "$V_UP" >>"$pv_console" || cat "$PREV_LOG" >>"$pv_console"
        pv_src="file:$PREV_LOG"
    fi
elif [ -n "$V_MARK" ]; then
    # Only a console record holding this trigger's mark is from this power-off.
    for pv_rec in $(reboot_pstore_find "$V_MARK" console || true); do
        pv_console_sel=1
        tr -d '\000' <"$pv_rec" >"$WORK/pstore-console.tmp" 2>/dev/null
        log_lines_after_mark "$WORK/pstore-console.tmp" "$V_MARK" >>"$pv_console" || true
        pv_src="$pv_src pstore:$pv_rec"
    done
    rm -f "$WORK/pstore-console.tmp"
fi
if [ "$pv_cap" -eq 1 ] && [ "$V_CAP_RC" = 0 ]; then
    log_lines_after_mark "$WORK/shutdown-journal.log" "$V_MARK" "$V_UP" >>"$pv_ws" ||
        cat "$WORK/shutdown-journal.log" >>"$pv_ws"
    pv_journal=1
    pv_src="$pv_src capture-journal"
elif [ "$pv_cap" -eq 1 ]; then
    log_file_with_label_escaped CAPTURE_ERR "$WORK/shutdown-journal.log.err" 10
    test_result_record FAIL "the shutdown capture is incomplete: journalctl exited with rc=${V_CAP_RC:-unknown} (124 is the 20 s timeout), so the stop jobs after the trigger are not in it"
elif [ -z "$PREV_LOG" ] && command -v journalctl >/dev/null 2>&1; then
    # A persistent journal, when the image (or a bind) keeps one.
    if [ -n "$V_MARK" ] && pv_off=$(reboot_marker_boot_log "$V_MARK" "$WORK/journal-prev-kernel.log"); then
        journalctl --no-pager -q -b "-$pv_off" -o short-monotonic >"$WORK/journal-prev.log" 2>/dev/null || true
    else
        journalctl --no-pager -q -b "$(printf '%s' "$V_BOOT" | tr -d '-')" -o short-monotonic >"$WORK/journal-prev.log" 2>/dev/null || true
    fi
    if [ -s "$WORK/journal-prev.log" ]; then
        log_lines_after_mark "$WORK/journal-prev.log" "$V_MARK" "$V_UP" >>"$pv_ws" ||
            cat "$WORK/journal-prev.log" >>"$pv_ws"
        pv_journal=1
        pv_src="$pv_src journal"
    else
        log_info "No persistent journal of boot $V_BOOT"
    fi
fi
cat "$pv_console" >>"$pv_ws"
pv_lines=$(awk 'END { print NR }' "$pv_ws")
log_info "Previous-boot evidence after the trigger: capture=$pv_cap (journal rc=${V_CAP_RC:-none}) sources='${pv_src# }' lines=$pv_lines (mark=${V_MARK:-none} trigger_uptime=${V_UP:-unknown})"
if [ "$V_CAPTURE" = none ] && [ "$pv_lines" -eq 0 ] && [ "$pv_console_sel" -eq 0 ]; then
    test_result_finish_skip_unless_failed "no shutdown evidence: no systemd capture unit was armed, no persistent journal of boot $V_BOOT and no pstore console record with the trigger mark"
fi
tail -n 15 "$pv_ws" >"$WORK/shutdown-tail.log"
log_file_with_label_escaped PREV "$WORK/shutdown-tail.log"

# Orderly stop sequence, from the capture unit the arm phase installed.
if [ "$V_CAPTURE" != none ]; then
    if [ "$pv_cap" -eq 1 ]; then
        pv_ms=$(kernel_seconds_delta_ms "$V_UP" "$V_CAP_UP" 2>/dev/null || true)
        if [ "$V_MODE" = orderly ]; then
            test_result_record PASS "systemd stopped every normal service and reached the late capture point (${pv_ms:-unknown} ms after the trigger)"
        else
            test_result_record FAIL "force mode but systemd ran its orderly stop sequence: $V_CAPTURE stopped ${pv_ms:-unknown} ms after the trigger"
        fi
    elif [ "$V_MODE" = orderly ]; then
        test_result_record FAIL "orderly power-off but $V_CAPTURE never ran its stop command: systemd did not complete its stop sequence (or could not write $STATE_DIR)"
    else
        test_result_record PASS "no systemd stop sequence ran: $V_CAPTURE never stopped"
    fi
fi

if [ "$V_MODE" = orderly ]; then
    pv_target=""
    if grep -q 'poweroff\.target' "$WORK/shutdown-jobs.log" 2>/dev/null; then
        pv_target="poweroff.target job queued at the capture point"
    elif grep -Eq "$ORD_RE" "$pv_ws"; then
        pv_target="$(grep -E "$ORD_RE" "$pv_ws" | head -n 1)"
    fi
    pv_other=$(grep -oE '(reboot|halt|kexec)\.target' "$WORK/shutdown-jobs.log" 2>/dev/null | head -n 1)
    if [ -n "$pv_target" ]; then
        test_result_record PASS "power-off target: $pv_target"
    elif [ -n "$pv_other" ]; then
        log_file_with_label JOBS "$WORK/shutdown-jobs.log" 20
        test_result_record FAIL "the shutdown ran $pv_other, not a power-off"
    elif [ "$pv_cap" -eq 1 ]; then
        pv_unproven="$pv_unproven; power-off target (no job list or log line)"
    else
        test_result_record FAIL "orderly mode but the previous boot has no systemd Power-Off target or shutdown message after the trigger"
    fi
    if [ "$pv_lines" -gt 0 ] && { [ "$pv_journal" -eq 1 ] || [ -s "$pv_console" ]; }; then
        if grep -Eq "$FAIL_RE" "$pv_ws"; then
            grep -E "$FAIL_RE" "$pv_ws" >"$WORK/stopjob.log"
            log_file_with_label_escaped STOPJOB "$WORK/stopjob.log" 30
            test_result_record FAIL "failed or timed-out stop jobs during the orderly shutdown (see [STOPJOB] lines)"
        else
            test_result_record PASS "no failed or timed-out stop jobs in $pv_lines lines after the trigger"
        fi
        if grep -q 'A stop job is running' "$pv_ws"; then
            grep 'A stop job is running' "$pv_ws" >"$WORK/slow.log"
            log_warn "slow stop job reported during shutdown:"
            log_file_with_label_escaped SLOW "$WORK/slow.log" 10
        fi
    else
        pv_unproven="$pv_unproven; stop jobs (no complete log after the trigger)"
    fi
else
    if grep -Eq "$ORD_RE" "$pv_ws"; then
        grep -E "$ORD_RE" "$pv_ws" >"$WORK/order.log"
        log_file_with_label_escaped ORDER "$WORK/order.log" 10
        test_result_record FAIL "force mode but the previous boot ran the systemd power-off sequence"
    fi
fi

# The kernel prints this after systemd-shutdown stopped journald, so only a
# console record can hold it. Units that stop after the capture (mounts,
# swap, session scopes, DefaultDependencies=no services) are only in a
# console record too.
if [ "$pv_console_sel" -eq 1 ]; then
    if grep -q "$POWERDOWN_RE" "$pv_console"; then
        test_result_record PASS "previous boot ends with '$POWERDOWN_RE' (console record)"
    else
        test_result_record FAIL "'$POWERDOWN_RE' missing from the console record of this power-off (last line: $(tail -n 1 "$pv_console" 2>/dev/null))"
    fi
else
    pv_unproven="$pv_unproven; kernel power-down (no console record)"
    if [ "$V_MODE" = orderly ]; then
        pv_unproven="$pv_unproven; unmounts and units that stop after the capture point (no console record)"
    fi
fi

# Current boot: filesystem recovery after the power-off.
pv_complete=1
if [ -n "$CUR_LOG" ]; then
    cat "$CUR_LOG" >"$WORK/cur.log" 2>/dev/null
else
    kernel_boot_log_capture "$WORK/cur.log" || pv_complete=0
    if command -v journalctl >/dev/null 2>&1; then
        journalctl --no-pager -q -b 0 -o short-monotonic >>"$WORK/cur.log" 2>/dev/null
    fi
fi
log_info "Current-boot log for the filesystem check: $(awk 'END { print NR }' "$WORK/cur.log") lines, reaches the boot banner: $([ "$pv_complete" -eq 1 ] && echo yes || echo no)"
pv_fs_hits=0
if grep -Eq "$FS_RE" "$WORK/cur.log"; then
    pv_fs_hits=1
    grep -E "$FS_RE" "$WORK/cur.log" | sort -u >"$WORK/fsrecovery.log"
    log_file_with_label_escaped FSRECOVERY "$WORK/fsrecovery.log" 30
fi
if [ "$V_MODE" = orderly ]; then
    if [ "$pv_fs_hits" -eq 1 ]; then
        test_result_record FAIL "filesystem recovery or orphan cleanup after an orderly shutdown (see [FSRECOVERY] lines)"
    elif [ "$pv_complete" -eq 1 ]; then
        test_result_record PASS "no filesystem recovery or orphan cleanup messages in the current boot"
    else
        pv_unproven="$pv_unproven; filesystem recovery (current boot log does not reach the boot banner)"
    fi
else
    # An immediate power-off leaves every read-write ext4 mount with
    # needs_recovery set, so its next mount replays the journal.
    if [ "$V_FS" = ext4 ] && [ -n "$V_DEV" ]; then
        if grep -qF "EXT4-fs ($V_DEV): recovery complete" "$WORK/cur.log"; then
            test_result_record PASS "ext4 on $V_DEV (state dir) replayed its journal in this boot: the forced power-off cut the mounted filesystem"
        elif [ "$pv_complete" -eq 1 ]; then
            test_result_record FAIL "force mode but ext4 on $V_DEV (state dir) logged no 'recovery complete' in this boot: it was cleanly unmounted, so the power-off was not immediate"
        else
            pv_unproven="$pv_unproven; forced cut (current boot log does not reach the boot banner)"
        fi
    else
        pv_unproven="$pv_unproven; forced cut (state dir on ${V_FS:-unknown}${V_DEV:+ $V_DEV}, no ext4 journal replay to observe)"
    fi
fi

if [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ] && [ -n "$pv_unproven" ]; then
    test_result_finalize PASS "$TESTNAME PASS: passed=${TEST_RESULT_PASS_COUNT:-0}; not proven: ${pv_unproven#; }"
else
    test_result_finalize
fi
exit 0
