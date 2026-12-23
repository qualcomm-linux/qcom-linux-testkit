#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate an orderly reboot through the kernel restart path: a requested
# reboot shuts the system down without a crash, resets the target and Linux
# boots again. The previous boot's log must end in the kernel restart, and no
# crash record may be left in the persistent store.
#
# Two phases share one state directory. --phase arm records the boot, writes
# a marker to the kernel log and schedules the reboot after --delay seconds,
# so its result is published first. --phase verify runs in the next boot.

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

TESTNAME="Warm_Reboot_Cycle_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

PHASE=arm
STATE_DIR="$PWD/results/$TESTNAME/state"
PSTORE_MOUNTED=0

usage() {
    cat <<EOF
Usage: $0 [--phase arm|verify] [--state-dir DIR] [--delay SECONDS]
          [--fallback-reboot 0|1] [--help]

  --phase      arm schedules an orderly reboot, verify checks the next boot
               (default $PHASE).
  --state-dir  State shared by both phases; it must survive the reboot
               (default \$PWD/results/$TESTNAME/state).
  --delay      Seconds between the arm result and the reboot, so the result
               is published first (default $REBOOT_DELAY).
  --fallback-reboot
               1 still reboots the target when arm SKIPs or FAILs, so a job
               waiting for the next boot proceeds (default $REBOOT_FALLBACK).

Run --phase arm, wait for the target to boot again, then run --phase verify
from the same directory.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --phase|--state-dir|--delay|--fallback-reboot)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --phase) PHASE=$2 ;;
                --state-dir) STATE_DIR=$2 ;;
                --delay) REBOOT_DELAY=$2 ;;
                --fallback-reboot) REBOOT_FALLBACK=$2 ;;
            esac
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            test_result_finish FAIL "Unsupported option: $1, see --help"
            ;;
    esac
done
reboot_phase_valid "$PHASE" || test_result_finish FAIL "--phase must be arm or verify, got '$PHASE'"
case "$REBOOT_DELAY" in
    ''|*[!0-9]*) test_result_finish FAIL "--delay must be a number of seconds, got '$REBOOT_DELAY'" ;;
esac
case "$REBOOT_FALLBACK" in
    0|1) ;;
    *) test_result_finish FAIL "--fallback-reboot must be 0 or 1, got '$REBOOT_FALLBACK'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr grep head cat dmesg find od dd; then
    test_result_finish SKIP "Image-provided utilities for reboot cycle validation are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
reboot_state_init "$STATE_DIR" || test_result_finish FAIL "Cannot use state directory $STATE_DIR"
log_info "Phase $PHASE, evidence $OUT_DIR, state $REBOOT_STATE_DIR"

# cleanup
# Delete the UEFI variable probe and the journal mount unit of an arm phase
# that did not schedule its reboot (reboot_arm_cleanup), the probe in the
# verify phase whatever its result, and unmount a pstore mounted by this run.
cleanup() {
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
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Reboot cycle validation interrupted"' HUP INT TERM

if pstore_state=$(reboot_pstore_mount); then
    [ "$pstore_state" = mounted ] && PSTORE_MOUNTED=1
fi

if [ "$PHASE" = arm ]; then
    reboot_state_reset || test_result_finish FAIL "Cannot write $REBOOT_STATE_FILE"
    if [ "$(id -u)" -ne 0 ]; then
        reboot_arm_finish SKIP "Rebooting the target needs root" "$OUT_DIR/trigger.log"
    fi
    reboot_mark_boot "$TESTNAME" "$REBOOT_STATE_DIR"
    case $? in
        0) log_info "Marker $(reboot_state_get marker || true) is in the $(reboot_state_get journal || true) journal" ;;
        1) log_warn "$REBOOT_REASON, the previous boot's log is not matched to this run" ;;
        *) log_warn "$REBOOT_REASON; the previous boot's shutdown log will not be checked" ;;
    esac
    backend=$(reboot_pstore_backend "$OUT_DIR/boot-kernel.log" || true)
    reboot_state_set pstore_backend "$backend"
    dmesg_frontend=unknown
    [ -z "$backend" ] || dmesg_frontend=$(reboot_pstore_dmesg_frontend "$backend")
    reboot_state_set pstore_dmesg "$dmesg_frontend"
    log_info "pstore backend: ${backend:-none}, crash dump records: $dmesg_frontend"
    if [ "$backend" = efi_pstore ]; then
        # efi_pstore keeps records only if the variable store keeps runtime
        # writes across the reset; the verify phase checks this probe.
        reboot_efi_probe_arm "$OUT_DIR" ||
            log_warn "No UEFI variable persistence probe: $(reboot_state_get efi_probe || true)"
    fi
    reboot_snapshot "$OUT_DIR" || reboot_arm_finish FAIL "Cannot record the boot state in $REBOOT_STATE_FILE" "$OUT_DIR/trigger.log"
    if ! reboot_schedule "$REBOOT_DELAY" reboot "$OUT_DIR/trigger.log"; then
        reboot_arm_finish FAIL "Could not start the delayed reboot, setsid and nohup are unavailable" "$OUT_DIR/trigger.log"
    fi
    reboot_arm_finish PASS "Armed: orderly reboot in ${REBOOT_DELAY}s; run --phase verify after the next boot" "$OUT_DIR/trigger.log"
fi

# Verify phase.
reboot_verify_start "the reboot" "the reboot request"
if secs=$(reboot_seconds_since_arm "$REBOOT_DELAY"); then
    log_info "This boot started ${secs}s after the arm phase, including the ${REBOOT_DELAY}s delay"
fi

marker=$(reboot_state_get marker || true)
journal=$(reboot_state_get journal || printf 'no record')
if [ -z "$marker" ]; then
    log_info "The arm phase wrote no kernel log marker, the previous boot's shutdown log was not checked"
elif ! reboot_previous_boot_log "$OUT_DIR/previous-boot-kernel.log"; then
    log_info "The journal keeps no previous boot (arm phase journal: $journal), the shutdown log was not checked"
elif ! grep -qF -- "$marker" "$OUT_DIR/previous-boot-kernel.log"; then
    log_warn "The journal's previous boot does not contain this run's marker (arm phase journal: $journal), its shutdown was not checked"
else
    # Only the part after the marker is the shutdown this test requested.
    awk -v m="$marker" 'found { print } index($0, m) { found = 1 }' \
        "$OUT_DIR/previous-boot-kernel.log" >"$OUT_DIR/shutdown-kernel.log"
    # A crash during shutdown fails even when the restart was still reached.
    crash=$(grep -m1 -E 'Kernel panic|Internal error|Oops|BUG:|Unable to handle kernel' "$OUT_DIR/shutdown-kernel.log" || true)
    if [ -n "$crash" ]; then
        test_result_record FAIL "The previous boot crashed during shutdown: $crash"
    elif grep -qE 'reboot: Restarting system' "$OUT_DIR/shutdown-kernel.log"; then
        test_result_record PASS "The previous boot ended in the kernel restart path ($(grep -m1 'reboot: Restarting system' "$OUT_DIR/shutdown-kernel.log" | sed 's/^.*reboot: /reboot: /'))"
    else
        test_result_record PASS "The previous boot's journal holds no crash from the marker until journald stopped ($(wc -l <"$OUT_DIR/shutdown-kernel.log" | tr -d ' ') kernel lines); the restart message itself is printed after the journal stops"
    fi
fi

backend=$(reboot_state_get pstore_backend || true)
dmesg_frontend=$(reboot_state_get pstore_dmesg || printf 'unknown\n')
probe=""
if [ "$backend" = efi_pstore ]; then
    reboot_efi_probe_verify "$OUT_DIR"
    case $? in
        0) probe=kept ;;
        1) probe="lost: $REBOOT_REASON" ;;
        *) probe="unknown: $REBOOT_REASON" ;;
    esac
    log_info "UEFI variable persistence probe: $probe"
fi
reboot_pstore_list "$OUT_DIR/pstore-after.txt"
if [ -n "$marker" ] && records=$(reboot_pstore_find "$marker" dmesg); then
    test_result_record FAIL "The persistent store holds a crash record of the rebooted boot, the shutdown was not clean: $(printf '%s\n' "$records" | head -n 1)"
elif [ -z "$backend" ]; then
    log_info "No pstore backend was registered in the armed boot, crash records were not checked"
elif [ "${dmesg_frontend%%:*}" = no ]; then
    log_info "The $backend pstore backend keeps no crash dump records (${dmesg_frontend#no: }), so its holding none does not show a clean shutdown"
elif [ "$backend" != efi_pstore ] || [ "$probe" = kept ]; then
    test_result_record PASS "The $backend persistent store holds no crash record of the rebooted boot"
elif [ "${probe%%:*}" = lost ]; then
    log_warn "The efi_pstore store holds no crash record of the rebooted boot, but that does not show a clean shutdown: the UEFI variable store does not keep runtime writes across a reset (${probe#*: })"
else
    log_warn "The efi_pstore store holds no crash record of the rebooted boot, but whether it keeps records across a reset is unknown (${probe#*: })"
fi

test_result_finish
