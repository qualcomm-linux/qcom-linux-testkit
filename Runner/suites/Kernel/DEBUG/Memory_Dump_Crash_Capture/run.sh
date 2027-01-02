#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate that a kernel panic is captured as a crash dump with the Memory
# Dump V2 table registered: the dump table and CPUSS register dump are set
# up, crash dumps are enabled, and the target panics so boot firmware keeps
# it in crash dump mode for the host to collect the dump.
#
# --phase arm checks the dump set-up, records it and arms the panic. Its
# result is published by the next YAML step, then --phase trigger panics in
# the foreground, so the crash happens inside the test action of whichever
# workflow runs the definition, never after the job moved on. The dump itself
# is collected and checked by the host (LAVA's ramdump step), not by this
# script. --phase verify only applies when the target booted Linux again
# afterwards and confirms that the panic reset it.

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

TESTNAME="Memory_Dump_Crash_Capture"
RES_FILE="$SCRIPT_DIR/$TESTNAME.res"
# The trigger phase runs after the arm result was published and must not
# replace it, so it keeps its own result file.
case " $* " in
    *" --phase trigger "*) RES_FILE="$SCRIPT_DIR/$TESTNAME-trigger.res" ;;
esac
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
# shellcheck disable=SC2034 # Consumed by check_dependencies.
CHECK_DEPS_RECOVER=0

PHASE=arm
STATE_DIR="$PWD/results/$TESTNAME/state"
REQUIRED=0
PANIC_TIMEOUT=5
PANIC_ARMED=0
ORIGINAL_MODE=""
ORIGINAL_PANIC=""
ORIGINAL_REBOOT_MODE=""
# A dump job ends in crash dump mode; a fallback reboot is only useful when
# the job boots Linux again after this phase.
REBOOT_FALLBACK=0
DEV="$CRASHDUMP_MEMDUMP_DEVICE"

usage() {
    cat <<EOF
Usage: $0 [--phase arm|trigger|verify] [--state-dir DIR]
          [--panic-timeout SECONDS] [--required 0|1] [--fallback-reboot 0|1]
          [--help]

  --phase            arm checks the dump set-up and arms a panic; trigger,
                     run after the arm result is published, panics so the
                     target stays in crash dump mode; verify checks a later
                     Linux boot (default $PHASE).
  --state-dir        State shared by the phases; it must survive the reset
                     (default \$PWD/results/$TESTNAME/state).
  --panic-timeout    kernel.panic seconds before the panic resets the target
                     into crash dump mode (default $PANIC_TIMEOUT).
  --required         1 reports FAIL instead of SKIP when Memory Dump V2 is
                     not enabled in the kernel (default $REQUIRED).
  --fallback-reboot  1 reboots the target when arm does not trigger the
                     panic (default $REBOOT_FALLBACK).

The panic stops the target in crash dump mode; it needs a host that collects
the dump and power cycles the target.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --phase|--state-dir|--panic-timeout|--required|--fallback-reboot)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --phase) PHASE=$2 ;;
                --state-dir) STATE_DIR=$2 ;;
                --panic-timeout) PANIC_TIMEOUT=$2 ;;
                --required) REQUIRED=$2 ;;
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
case "$PHASE" in
    arm|trigger|verify) ;;
    *) test_result_finish FAIL "--phase must be arm, trigger or verify, got '$PHASE'" ;;
esac
case "$PANIC_TIMEOUT" in
    ''|0|*[!0-9]*) test_result_finish FAIL "--panic-timeout must be a positive number of seconds, got '$PANIC_TIMEOUT'" ;;
esac
case "$REQUIRED$REBOOT_FALLBACK" in
    00|01|10|11) ;;
    *) test_result_finish FAIL "--required and --fallback-reboot must be 0 or 1, got '$REQUIRED' and '$REBOOT_FALLBACK'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr grep head cat dmesg find; then
    test_result_finish SKIP "Image-provided utilities for crash dump validation are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
reboot_state_init "$STATE_DIR" || test_result_finish FAIL "Cannot use state directory $STATE_DIR"
log_info "Phase $PHASE, evidence $OUT_DIR, state $REBOOT_STATE_DIR"

# cleanup
# Undo the arm changes when no panic was scheduled.
cleanup() {
    [ "$PANIC_ARMED" -eq 0 ] || return 0
    cleanup_rc=0
    if [ -n "$ORIGINAL_MODE" ] && ! crashdump_mode_set "$ORIGINAL_MODE" "$OUT_DIR" restore; then
        log_fail "Could not restore download_mode=$ORIGINAL_MODE: $CRASHDUMP_REASON"
        cleanup_rc=1
    fi
    if [ -n "$ORIGINAL_PANIC" ] && ! printf '%s\n' "$ORIGINAL_PANIC" >/proc/sys/kernel/panic 2>/dev/null; then
        log_fail "Could not restore kernel.panic=$ORIGINAL_PANIC"
        cleanup_rc=1
    fi
    if [ -n "$ORIGINAL_REBOOT_MODE" ] &&
       ! reboot_kernel_mode_set "$ORIGINAL_REBOOT_MODE" "$OUT_DIR/reboot-mode-restore.err"; then
        log_fail "Could not restore the kernel reboot mode $ORIGINAL_REBOOT_MODE"
        cleanup_rc=1
    fi
    ORIGINAL_MODE=""
    ORIGINAL_PANIC=""
    ORIGINAL_REBOOT_MODE=""
    return "$cleanup_rc"
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Crash dump validation interrupted"' HUP INT TERM

if [ "$PHASE" = trigger ]; then
    reboot_trigger_pending "$OUT_DIR/trigger.log"
    case $? in
        2)
            log_info "$REBOOT_REASON, nothing to trigger"
            exit 0
            ;;
    esac
    test_result_finish FAIL "$REBOOT_REASON"
fi

if [ "$PHASE" = verify ]; then
    reboot_verify_start "the crash dump panic" "the panic"
    if mode=$(crashdump_attr_read "$CRASHDUMP_PARAM_DIR/download_mode") && boot_mode=$(crashdump_mode_boot_default); then
        if [ "$mode" = "$boot_mode" ]; then
            test_result_record PASS "download_mode is back at the boot default $boot_mode"
        else
            test_result_record FAIL "download_mode is $mode after the reset, the kernel command line requests $boot_mode"
        fi
    fi
    log_info "Arm phase: download_mode before $(reboot_state_get mode_before || printf 'not recorded'), SDI $(reboot_state_get sdi_state || printf 'not recorded')"
    log_info "The crash dump itself is checked by the host that collected it, not by this phase"
    test_result_finish
fi

# Arm phase.
reboot_state_reset || test_result_finish FAIL "Cannot write $REBOOT_STATE_FILE"
if [ "$(id -u)" -ne 0 ]; then
    reboot_arm_finish SKIP "Triggering a kernel panic needs root" "$OUT_DIR/trigger.log"
fi
if [ ! -w /proc/sysrq-trigger ]; then
    reboot_arm_finish SKIP "/proc/sysrq-trigger is not writable (CONFIG_MAGIC_SYSRQ disabled), a panic cannot be triggered" "$OUT_DIR/trigger.log"
fi

crashdump_memdump_ready "$OUT_DIR"
case $? in
    0) test_result_record PASS "msm_mem_dump is bound to the Memory Dump V2 driver" ;;
    1)
        [ "$REQUIRED" -eq 1 ] && reboot_arm_finish FAIL "$CRASHDUMP_REASON" "$OUT_DIR/trigger.log"
        reboot_arm_finish SKIP "$CRASHDUMP_REASON" "$OUT_DIR/trigger.log"
        ;;
    *) reboot_arm_finish FAIL "$CRASHDUMP_REASON" "$OUT_DIR/trigger.log" ;;
esac
if [ -s "$OUT_DIR/memdump-errors.log" ]; then
    reboot_arm_finish FAIL "Memory Dump V2 setup reported a failure, the dump would be incomplete: $(head -n 1 "$OUT_DIR/memdump-errors.log")" "$OUT_DIR/trigger.log"
fi
if grep -q 'MSM Memory Dump \(base\|apps data\) table set up' "$OUT_DIR/memdump-kernel.log" 2>/dev/null; then
    test_result_record PASS "The dump table was registered with the firmware"
else
    log_warn "The kernel log no longer shows the dump table set-up message, its registration was not confirmed from the log"
fi
if [ -e "$DEV/register_config" ]; then
    {
        printf 'format_version=%s\n' "$(crashdump_attr_read "$DEV/format_version" || true)"
        printf 'core_reg_num=%s\n' "$(crashdump_attr_read "$DEV/core_reg_num" || true)"
        cat "$DEV/register_config" 2>/dev/null
    } >"$OUT_DIR/cpuss-register-dump.txt"
    log_info "The dump includes the CPUSS register dump, its configuration is in cpuss-register-dump.txt"
else
    log_info "This SoC's dump table has no CPUSS register dump"
fi

mode_file=$(crashdump_param_file download_mode) ||
    reboot_arm_finish FAIL "qcom_scm exposes no download_mode parameter, crash dumps cannot be enabled" "$OUT_DIR/trigger.log"
mode=$(crashdump_attr_read "$mode_file" || printf 'unreadable\n')
reboot_state_set mode_before "$mode" || true
if crashdump_mode_collects "$mode"; then
    test_result_record PASS "Crash dumps are enabled (download_mode=$mode)"
else
    ORIGINAL_MODE=$mode
    if ! crashdump_mode_set full "$OUT_DIR" enable; then
        reboot_arm_finish FAIL "Could not enable crash dumps: $CRASHDUMP_REASON" "$OUT_DIR/trigger.log"
    fi
    test_result_record PASS "download_mode parameter set to full (was $mode; applied state not readable)"
fi
crashdump_sdi_state >/dev/null
reboot_state_set sdi_state "$CRASHDUMP_SDI_STATE" || true
log_info "SDI: $CRASHDUMP_SDI_STATE ($CRASHDUMP_REASON)"

# qcom_scm arms crash dump mode for a warm reset only (qcom_scm_probe()); a
# cold reset, the kernel default, boots Linux again without a dump.
if reboot_mode=$(reboot_kernel_mode_get); then
    reboot_state_set reboot_mode_before "$reboot_mode" || true
    case "$reboot_mode" in
        warm|soft)
            test_result_record PASS "The panic restart requests a $reboot_mode reset, which keeps the crash dump mode"
            ;;
        *)
            ORIGINAL_REBOOT_MODE=$reboot_mode
            if ! reboot_kernel_mode_set warm "$OUT_DIR/reboot-mode.err"; then
                reboot_arm_finish FAIL "Could not select a warm reset for the panic restart ($REBOOT_KERNEL_MODE_FILE is $(reboot_kernel_mode_get || printf 'unreadable'), $(cat "$OUT_DIR/reboot-mode.err" 2>/dev/null)); a $reboot_mode reset boots Linux again without a crash dump" "$OUT_DIR/trigger.log"
            fi
            test_result_record PASS "Selected a warm reset for the panic restart (reboot mode $reboot_mode -> warm), crash dump mode is kept only across a warm reset"
            ;;
    esac
else
    log_warn "$REBOOT_KERNEL_MODE_FILE is unavailable, the panic restart uses the kernel's boot-time reset type (reboot=); crash dump mode needs a warm reset"
fi

ORIGINAL_PANIC=$(cat /proc/sys/kernel/panic 2>/dev/null || true)
if ! printf '%s\n' "$PANIC_TIMEOUT" >/proc/sys/kernel/panic 2>/dev/null; then
    reboot_arm_finish FAIL "Cannot set kernel.panic=$PANIC_TIMEOUT, the panic would not reset the target into crash dump mode" "$OUT_DIR/trigger.log"
fi

marker=$(reboot_marker_token "$TESTNAME")
if reboot_write_marker "$marker"; then
    reboot_state_set marker "$marker"
else
    log_warn "Could not write a marker to /dev/kmsg, the dump is not matched to this run"
fi
reboot_snapshot "$OUT_DIR" || reboot_arm_finish FAIL "Cannot record the boot state in $REBOOT_STATE_FILE" "$OUT_DIR/trigger.log"
reboot_arm_pending panic || reboot_arm_finish FAIL "Cannot record the pending panic in $REBOOT_STATE_FILE" "$OUT_DIR/trigger.log"
PANIC_ARMED=1
reboot_arm_finish PASS "Armed: kernel panic with download_mode=$(crashdump_attr_read "$mode_file" || true) and a $(reboot_kernel_mode_get || printf 'default') reset, triggered by --phase trigger after this result is published; the host's crash dump collection validates the dump${marker:+ (marker $marker)}" "$OUT_DIR/trigger.log"
