#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# System_Shutdown_Validation: destructive, phased validation of an orderly
# power-off (systemctl poweroff). arm records the boot in a state file on
# persistent storage, installs a late shutdown capture unit and publishes
# System_Shutdown_Validation.res. trigger runs as the last YAML step, powers
# the board off, keeps its own System_Shutdown_Trigger.res and does nothing
# unless this boot is armed. verify, after the next boot, judges the systemd
# stop sequence from the capture, a persistent journal or a pstore console,
# and the clean filesystems of the new boot, and publishes
# System_Shutdown_Validation.res. System_Shutdown_Force_Validation covers
# the forced power-off. See the README.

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
Usage: $0 [--phase auto|arm|trigger|verify]
          [--state-dir DIR] [--shutdown-wait SEC] [--dry-run 0|1]
          [--prev-log FILE] [--cur-log FILE] [--pstore-dir DIR]
          [--mounts-file FILE] [--unit-dir DIR]
This suite powers the board off with 'systemctl poweroff'. arm and verify write
System_Shutdown_Validation.res; trigger does nothing unless this boot is armed, and
writes System_Shutdown_Trigger.res only when the board is still running after
--shutdown-wait (at least ${MIN_SHUTDOWN_WAIT}s).
--dry-run 1 installs nothing, powers nothing off and leaves no armed state; run
without root and without --state-dir, it keeps its state under
./results/System_Shutdown_Validation/dry-run-state.
--prev-log, --cur-log, --pstore-dir, --mounts-file and --unit-dir replace the
previous-boot console log, current-boot log, pstore directories, mount table
and runtime unit directory, to judge logs collected elsewhere.
Defaults: phase=auto state-dir=$STATE_DIR shutdown-wait=$SHUTDOWN_WAIT dry-run=0
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --phase) PHASE="${2:-}"; shift 2 || shift ;;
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

TESTNAME="System_Shutdown_Validation"
case "$PHASE" in
    trigger) TESTNAME="System_Shutdown_Trigger" ;;
esac
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# Verify-phase evidence, kept under the invocation directory.
WORK="$PWD/results/System_Shutdown_Validation/run-$(date +%Y%m%d-%H%M%S 2>/dev/null)-$$"

# shellcheck disable=SC2317 # Invoked through the signal trap.
on_signal() {
    test_result_finalize FAIL "interrupted by a signal before the verdict"
    exit 1
}
trap on_signal HUP INT TERM

log_info "Selection: phase=$PHASE mode=orderly state_dir=$STATE_DIR shutdown_wait=${SHUTDOWN_WAIT}s dry_run=$DRY_RUN"
log_info "Kernel: $(uname -r) arch=$(uname -m) uid=$(id -u)"

if [ -n "$BAD_OPT" ]; then
    usage
    test_result_finish FAIL "unknown option: $BAD_OPT"
fi
case "$PHASE" in
    auto|arm|trigger|verify) ;;
    *) test_result_finish FAIL "invalid --phase '$PHASE' (auto, arm, trigger, verify)" ;;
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

CUR_BOOT=$(reboot_boot_id)
if [ -z "$CUR_BOOT" ]; then
    test_result_finish FAIL "cannot read the boot ID from /proc/sys/kernel/random/boot_id"
fi

# st <key>: one field of the arm state, empty when unset.
st() {
    reboot_state_get "$1" 2>/dev/null || true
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
                test_result_finish FAIL "state dir $STATE_DIR is on volatile $pa_fs and would not survive the power-off, pass --state-dir on persistent storage"
            fi ;;
    esac
    shutdown_disarm "$UNIT_DIR"
    reboot_state_reset || test_result_finish FAIL "cannot write $REBOOT_STATE_FILE"
    pa_capture=none
    if [ "$DRY_RUN" = 1 ]; then
        log_info "Dry run: the shutdown capture unit is not installed"
    elif systemd_service_is_applicable; then
        if ! shutdown_capture_install "$UNIT_DIR" "$CAPTURE_UNIT" "System_Shutdown_Validation"; then
            shutdown_disarm "$UNIT_DIR"
            test_result_finish FAIL "$SHUTDOWN_REASON"
        fi
        pa_capture="$CAPTURE_UNIT"
        log_info "Shutdown capture: $UNIT_DIR/$CAPTURE_UNIT is active; at power-off its ExecStop saves the journal from the trigger on to $SHUTDOWN_CAPTURE_JOURNAL after every normal service stopped"
    else
        log_warn "No shutdown capture: ${SYSTEMD_SERVICE_APPLICABILITY_REASON:-systemd is not PID 1}; verify needs a persistent journal or a pstore console"
    fi

    if ! { reboot_state_set mode orderly &&
           reboot_state_set boot_id "$CUR_BOOT" &&
           reboot_state_set capture "$pa_capture" &&
           reboot_state_set dry_run "$DRY_RUN" &&
           reboot_state_set fs_type "${pa_fs:-unknown}" &&
           reboot_state_set fs_dev "$pa_dev" &&
           reboot_state_set state armed; }; then
        shutdown_disarm "$UNIT_DIR"
        test_result_finish FAIL "cannot write the arm state $REBOOT_STATE_FILE"
    fi
    sync
    if [ "$(st boot_id)" != "$CUR_BOOT" ] || [ "$(st mode)" != orderly ]; then
        log_file_with_label STATE "$REBOOT_STATE_FILE"
        shutdown_disarm "$UNIT_DIR"
        test_result_finish FAIL "arm state readback mismatch in $REBOOT_STATE_FILE (expected mode=orderly boot_id=$CUR_BOOT), the state dir does not keep what was written"
    fi
    log_file_with_label STATE "$REBOOT_STATE_FILE"
    test_result_record PASS "armed mode=orderly boot_id=$CUR_BOOT capture=$pa_capture dry_run=$DRY_RUN state=$REBOOT_STATE_FILE"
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
    if [ "$(st mode)" != orderly ]; then
        test_result_finish FAIL "armed mode '$(st mode)' is not orderly, the state dir $STATE_DIR was armed by another suite"
    fi
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        pt_cmd="systemctl poweroff"
    elif command -v shutdown >/dev/null 2>&1; then
        pt_cmd="shutdown -h now"
    else
        pt_cmd="poweroff"
    fi
    if [ "$DRY_RUN" = 1 ]; then
        shutdown_disarm "$UNIT_DIR"
        test_result_finish PASS "dry run: would execute '$pt_cmd'; the capture unit and the arm state are removed"
    fi
    if [ "$(st dry_run)" = 1 ]; then
        shutdown_disarm "$UNIT_DIR"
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
    shutdown_trigger "$pt_cmd" "$SHUTDOWN_WAIT" System_Shutdown_Validation "$RES_FILE"
    test_result_finish FAIL "$SHUTDOWN_REASON"
fi

# ---- verify ----
shutdown_verify_load "$WORK" "$UNIT_DIR"
case $? in
    0) ;;
    2) test_result_finish FAIL "no arm state in $REBOOT_STATE_FILE, so no power-off can be checked (run --phase arm and trigger first)" ;;
    *) test_result_finish FAIL "cannot create the evidence directory $WORK, run from a writable directory (arm state consumed, arm again)" ;;
esac
log_info "Evidence directory: $WORK"
log_file_with_label STATE "$WORK/state.env"
log_info "Current boot_id=$CUR_BOOT"
if [ "$SV_MODE" != orderly ]; then
    test_result_finish FAIL "arm state has mode '$SV_MODE', not orderly: the state dir $STATE_DIR was armed by another suite"
fi
if [ "$SV_DRY" = 1 ]; then
    test_result_finish SKIP "the arm state is from a dry run, which never powers the board off (removed, arm again without --dry-run)"
fi
if [ "$CUR_BOOT" = "$SV_BOOT" ]; then
    case "$SV_STATE" in
        armed) test_result_finish FAIL "armed but the power-off was never triggered on this boot, arm and trigger again" ;;
        aborted) test_result_finish FAIL "the trigger did not power the board off: $SV_REASON" ;;
    esac
    test_result_finish FAIL "boot_id unchanged ($CUR_BOOT) after the orderly power-off trigger: the board did not power off and restart"
fi
case "$SV_STATE" in
    triggered) ;;
    timeout) test_result_record FAIL "the orderly power-off did not complete: $SV_REASON; the board was reset by other means" ;;
    armed) test_result_finish FAIL "armed boot $SV_BOOT was reset before the trigger ran, so no power-off was tested (the job reset the board or ended the arm action early)" ;;
    aborted) test_result_finish FAIL "the trigger did not power the board off: $SV_REASON" ;;
    *) test_result_finish FAIL "arm state has invalid state '$SV_STATE'" ;;
esac
test_result_record PASS "new boot detected: $SV_BOOT -> $CUR_BOOT"

# Previous-boot evidence, each source cut to the lines after the trigger.
shutdown_prev_evidence "$WORK" "$PREV_LOG"
pv_ws="$WORK/shutdown.log"
pv_console="$WORK/console.log"
pv_unproven=""
if [ "$SHUTDOWN_EV_CAP_FAILED" -eq 1 ]; then
    test_result_record FAIL "the shutdown capture is incomplete: journalctl exited with rc=${SV_CAP_RC:-unknown} (124 is the 20 s timeout), so the stop jobs after the trigger are not in it"
fi
if [ "$SV_CAPTURE" = none ] && [ "$SHUTDOWN_EV_LINES" -eq 0 ] && [ "$SHUTDOWN_EV_CONSOLE" -eq 0 ]; then
    test_result_finish_skip_unless_failed "no shutdown evidence: no systemd capture unit was armed, no persistent journal of boot $SV_BOOT and no pstore console record with the trigger mark"
fi

# Orderly stop sequence, from the capture unit the arm phase installed.
if [ "$SV_CAPTURE" != none ]; then
    if [ "$SHUTDOWN_EV_CAP" -eq 1 ]; then
        pv_ms=$(kernel_seconds_delta_ms "$SV_UP" "$SV_CAP_UP" 2>/dev/null || true)
        test_result_record PASS "systemd stopped every normal service and reached the late capture point (${pv_ms:-unknown} ms after the trigger)"
    else
        test_result_record FAIL "orderly power-off but $SV_CAPTURE never ran its stop command: systemd did not complete its stop sequence (or could not write $STATE_DIR)"
    fi
fi

pv_target=""
if grep -q 'poweroff\.target' "$WORK/shutdown-jobs.log" 2>/dev/null; then
    pv_target="poweroff.target job queued at the capture point"
elif grep -Eq "$SHUTDOWN_ORDER_RE" "$pv_ws"; then
    pv_target="$(grep -E "$SHUTDOWN_ORDER_RE" "$pv_ws" | head -n 1)"
fi
pv_other=$(grep -oE '(reboot|halt|kexec)\.target' "$WORK/shutdown-jobs.log" 2>/dev/null | head -n 1)
if [ -n "$pv_target" ]; then
    test_result_record PASS "power-off target: $pv_target"
elif [ -n "$pv_other" ]; then
    log_file_with_label JOBS "$WORK/shutdown-jobs.log" 20
    test_result_record FAIL "the shutdown ran $pv_other, not a power-off"
elif [ "$SHUTDOWN_EV_CAP" -eq 1 ]; then
    pv_unproven="$pv_unproven; power-off target (no job list or log line)"
else
    test_result_record FAIL "the previous boot has no systemd Power-Off target or shutdown message after the orderly power-off trigger"
fi
if [ "$SHUTDOWN_EV_LINES" -gt 0 ] && { [ "$SHUTDOWN_EV_JOURNAL" -eq 1 ] || [ -s "$pv_console" ]; }; then
    if grep -Eq "$SHUTDOWN_STOPFAIL_RE" "$pv_ws"; then
        grep -E "$SHUTDOWN_STOPFAIL_RE" "$pv_ws" >"$WORK/stopjob.log"
        log_file_with_label_escaped STOPJOB "$WORK/stopjob.log" 30
        test_result_record FAIL "failed or timed-out stop jobs during the orderly shutdown (see [STOPJOB] lines)"
    else
        test_result_record PASS "no failed or timed-out stop jobs in $SHUTDOWN_EV_LINES lines after the trigger"
    fi
    if grep -q 'A stop job is running' "$pv_ws"; then
        grep 'A stop job is running' "$pv_ws" >"$WORK/slow.log"
        log_warn "slow stop job reported during shutdown:"
        log_file_with_label_escaped SLOW "$WORK/slow.log" 10
    fi
else
    pv_unproven="$pv_unproven; stop jobs (no complete log after the trigger)"
fi

# The kernel prints this after systemd-shutdown stopped journald, so only a
# console record can hold it. Units that stop after the capture (mounts,
# swap, session scopes, DefaultDependencies=no services) are only in a
# console record too.
if [ "$SHUTDOWN_EV_CONSOLE" -eq 1 ]; then
    if grep -q "$SHUTDOWN_POWERDOWN_RE" "$pv_console"; then
        test_result_record PASS "previous boot ends with '$SHUTDOWN_POWERDOWN_RE' (console record)"
    else
        test_result_record FAIL "'$SHUTDOWN_POWERDOWN_RE' missing from the console record of this power-off (last line: $(tail -n 1 "$pv_console" 2>/dev/null))"
    fi
else
    pv_unproven="$pv_unproven; kernel power-down and the unmounts and units that stop after the capture point (no console record)"
fi

# Current boot: an orderly power-off unmounts cleanly, so nothing recovers.
if shutdown_current_boot_log "$WORK/cur.log" "$CUR_LOG"; then
    pv_complete=1
else
    pv_complete=0
fi
if [ -s "$WORK/cur.log.fs" ]; then
    test_result_record FAIL "filesystem recovery or orphan cleanup after an orderly shutdown (see [FSRECOVERY] lines)"
elif [ "$pv_complete" -eq 1 ]; then
    test_result_record PASS "no filesystem recovery or orphan cleanup messages in the current boot"
else
    pv_unproven="$pv_unproven; filesystem recovery (current boot log does not reach the boot banner)"
fi

if [ "${TEST_RESULT_FAIL_COUNT:-0}" -eq 0 ] && [ -n "$pv_unproven" ]; then
    test_result_finalize PASS "$TESTNAME PASS: passed=${TEST_RESULT_PASS_COUNT:-0}; not proven: ${pv_unproven#; }"
else
    test_result_finalize
fi
exit 0
