#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate kernel panic recovery through the restart path: with crash dump
# collection switched off, a panic resets the target after kernel.panic
# seconds and Linux boots again, the boot restores the configured download
# mode, and the persistent store kept the log of the panicked boot.
#
# Two phases share one state directory. --phase arm records the boot,
# switches crash dumps off, writes a marker to the kernel log and schedules
# the panic after --delay seconds, so its result is published first.
# --phase verify runs in the next boot.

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
. "$TOOLS/lib_reboot_cycle.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_crashdump.sh"

TESTNAME="Panic_Warm_Reset_Pstore_Validation"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

PHASE=arm
STATE_DIR="$PWD/results/$TESTNAME/state"
PANIC_TIMEOUT=5
PANIC_ARMED=0
ORIGINAL_MODE=""
ORIGINAL_PANIC=""
PSTORE_MOUNTED=0

usage() {
    cat <<EOF
Usage: $0 [--phase arm|verify] [--state-dir DIR] [--delay SECONDS]
          [--panic-timeout SECONDS] [--fallback-reboot 0|1] [--help]

  --phase            arm switches crash dumps off and schedules a panic,
                     verify checks the next boot (default $PHASE).
  --state-dir        State shared by both phases; it must survive the reset
                     (default \$PWD/results/$TESTNAME/state).
  --delay            Seconds between the arm result and the panic, so the
                     result is published first (default $REBOOT_DELAY).
  --panic-timeout    kernel.panic seconds before the panic resets the target
                     (default $PANIC_TIMEOUT).
  --fallback-reboot  1 reboots the target when arm does not trigger the
                     panic, so a job waiting for the next boot proceeds
                     (default $REBOOT_FALLBACK).

Run --phase arm, wait for the target to boot again, then run --phase verify
from the same directory.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --phase|--state-dir|--delay|--panic-timeout|--fallback-reboot)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --phase) PHASE=$2 ;;
                --state-dir) STATE_DIR=$2 ;;
                --delay) REBOOT_DELAY=$2 ;;
                --panic-timeout) PANIC_TIMEOUT=$2 ;;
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
case "$PANIC_TIMEOUT" in
    ''|0|*[!0-9]*) test_result_finish FAIL "--panic-timeout must be a positive number of seconds, got '$PANIC_TIMEOUT'" ;;
esac
case "$REBOOT_FALLBACK" in
    0|1) ;;
    *) test_result_finish FAIL "--fallback-reboot must be 0 or 1, got '$REBOOT_FALLBACK'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr grep head cat dmesg find; then
    test_result_finish SKIP "Image-provided utilities for panic recovery validation are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
reboot_state_init "$STATE_DIR" || test_result_finish FAIL "Cannot use state directory $STATE_DIR"
log_info "Phase $PHASE, evidence $OUT_DIR, state $REBOOT_STATE_DIR"

# cleanup
# Undo the arm changes when no panic was scheduled, and unmount a pstore
# mounted by this run.
cleanup() {
    cleanup_rc=0
    if [ "$PANIC_ARMED" -eq 0 ]; then
        if [ -n "$ORIGINAL_MODE" ] && ! crashdump_mode_set "$ORIGINAL_MODE" "$OUT_DIR" restore; then
            log_fail "Could not restore download_mode=$ORIGINAL_MODE: $CRASHDUMP_REASON"
            cleanup_rc=1
        fi
        if [ -n "$ORIGINAL_PANIC" ] && ! printf '%s\n' "$ORIGINAL_PANIC" >/proc/sys/kernel/panic 2>/dev/null; then
            log_fail "Could not restore kernel.panic=$ORIGINAL_PANIC"
            cleanup_rc=1
        fi
        ORIGINAL_MODE=""
        ORIGINAL_PANIC=""
    fi
    if [ "$PSTORE_MOUNTED" -eq 1 ]; then
        umount /sys/fs/pstore 2>/dev/null || log_warn "Could not unmount the pstore mounted by this test"
        PSTORE_MOUNTED=0
    fi
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Panic recovery validation interrupted"' HUP INT TERM

if pstore_state=$(reboot_pstore_mount); then
    [ "$pstore_state" = mounted ] && PSTORE_MOUNTED=1
else
    log_warn "pstore is not mounted at /sys/fs/pstore and could not be mounted"
fi

if [ "$PHASE" = arm ]; then
    reboot_state_reset || test_result_finish FAIL "Cannot write $REBOOT_STATE_FILE"
    if [ "$(id -u)" -ne 0 ]; then
        reboot_arm_finish SKIP "Triggering a panic needs root" "$OUT_DIR/trigger.log"
    fi
    if [ ! -w /proc/sysrq-trigger ]; then
        reboot_arm_finish SKIP "/proc/sysrq-trigger is not writable (CONFIG_MAGIC_SYSRQ), a panic cannot be triggered" "$OUT_DIR/trigger.log"
    fi
    if ! mode_file=$(crashdump_param_file download_mode); then
        reboot_arm_finish SKIP "qcom_scm exposes no download_mode parameter, so crash dump mode cannot be switched off and a panic could leave the target in crash dump mode" "$OUT_DIR/trigger.log"
    fi
    ORIGINAL_MODE=$(crashdump_attr_read "$mode_file" || true)
    boot_mode=$(crashdump_mode_boot_default || printf '%s\n' "$ORIGINAL_MODE")
    reboot_state_set mode_before "$ORIGINAL_MODE"
    reboot_state_set boot_mode "$boot_mode"
    backend=$(reboot_pstore_backend || true)
    reboot_state_set pstore_backend "$backend"
    log_info "download_mode=$ORIGINAL_MODE (boot default $boot_mode), pstore backend: ${backend:-none}"

    ORIGINAL_PANIC=$(cat /proc/sys/kernel/panic 2>/dev/null || true)
    if ! printf '%s\n' "$PANIC_TIMEOUT" >/proc/sys/kernel/panic 2>/dev/null ||
       [ "$(cat /proc/sys/kernel/panic 2>/dev/null)" != "$PANIC_TIMEOUT" ]; then
        reboot_arm_finish FAIL "Could not set kernel.panic=$PANIC_TIMEOUT (it is $(cat /proc/sys/kernel/panic 2>/dev/null)), a panic would not reset the target" "$OUT_DIR/trigger.log"
    fi
    if ! crashdump_mode_set off "$OUT_DIR" off; then
        reboot_arm_finish FAIL "Crash dump collection could not be switched off: $CRASHDUMP_REASON" "$OUT_DIR/trigger.log"
    fi
    marker=$(reboot_marker_token "$TESTNAME")
    if reboot_write_marker "$marker"; then
        reboot_state_set marker "$marker"
    else
        log_warn "Could not write a marker to /dev/kmsg, the pstore record is matched by the panic message only"
    fi
    reboot_snapshot "$OUT_DIR" || reboot_arm_finish FAIL "Cannot record the boot state in $REBOOT_STATE_FILE" "$OUT_DIR/trigger.log"
    if ! reboot_schedule "$REBOOT_DELAY" panic "$OUT_DIR/trigger.log"; then
        reboot_arm_finish FAIL "Could not start the delayed panic, setsid and nohup are unavailable" "$OUT_DIR/trigger.log"
    fi
    PANIC_ARMED=1
    reboot_arm_finish PASS "Armed: crash dumps off, kernel.panic=$PANIC_TIMEOUT, panic in ${REBOOT_DELAY}s; run --phase verify after the next boot" "$OUT_DIR/trigger.log"
fi

# Verify phase.
reboot_verify_load
case $? in
    0) ;;
    2) test_result_finish SKIP "$REBOOT_REASON" ;;
    *) test_result_finish FAIL "$REBOOT_REASON" ;;
esac
pre_id=$(reboot_state_get pre_boot_id || true)
reboot_verify_new_boot
case $? in
    0) test_result_record PASS "Linux booted again after the panic (boot $pre_id -> $(reboot_boot_id))" ;;
    1) test_result_finish FAIL "This is still the armed boot $pre_id: the panic did not happen or did not reset the target" ;;
    *) test_result_finish FAIL "The boot ID is unknown, a new boot cannot be confirmed" ;;
esac
if secs=$(reboot_seconds_since_arm); then
    log_info "This boot started ${secs}s after the arm phase, including the ${REBOOT_DELAY}s delay and the panic timeout"
fi

boot_mode=$(reboot_state_get boot_mode || true)
mode_now=$(crashdump_attr_read "$CRASHDUMP_PARAM_DIR/download_mode" || printf 'unreadable\n')
if [ -n "$boot_mode" ] && [ "$mode_now" = "$boot_mode" ]; then
    test_result_record PASS "The new boot restored download_mode=$mode_now"
elif [ -n "$boot_mode" ]; then
    test_result_record FAIL "download_mode is $mode_now after the reset, expected the boot default $boot_mode"
fi

marker=$(reboot_state_get marker || true)
backend=$(reboot_state_get pstore_backend || true)
reboot_pstore_list "$OUT_DIR/pstore-after.txt"
if [ -z "$backend" ]; then
    test_result_record SKIP "No pstore backend was registered, the panicked boot's log cannot be kept; enable ramoops (CONFIG_PSTORE_RAM with a ramoops reserved-memory region) or efi_pstore with writable UEFI variables"
elif [ -n "$marker" ] && records=$(reboot_pstore_find "$marker"); then
    record=$(printf '%s\n' "$records" | head -n 1)
    cp "$record" "$OUT_DIR/pstore-record.txt" 2>/dev/null || true
    if grep -qE 'sysrq triggered crash|Trigger a crash|Kernel panic - not syncing' "$record"; then
        test_result_record PASS "The $backend pstore record $record kept the panicked boot's log with the panic"
    else
        test_result_record FAIL "The $backend pstore record $record has the marker but not the panic message, see pstore-record.txt"
    fi
elif [ -z "$marker" ] && records=$(reboot_pstore_find 'sysrq triggered crash'); then
    test_result_record PASS "The $backend pstore record $(printf '%s\n' "$records" | head -n 1) kept the panic"
else
    test_result_record FAIL "The $backend pstore backend kept no record of the panic (looked in $REBOOT_PSTORE_DIRS, see pstore-after.txt); the kernel could not write it at panic time"
fi

if reboot_previous_boot_log "$OUT_DIR/previous-boot-kernel.log"; then
    if [ -n "$marker" ] && grep -qF -- "$marker" "$OUT_DIR/previous-boot-kernel.log"; then
        log_info "The persistent journal also kept the armed boot's kernel log up to the marker"
    fi
fi

test_result_finish
