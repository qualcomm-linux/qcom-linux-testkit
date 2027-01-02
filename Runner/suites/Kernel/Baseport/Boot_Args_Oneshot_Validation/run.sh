#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate that kernel arguments set from Linux reach the next boot and are
# restored: arm a unique marker argument for one boot (OSTree kargs, a one-shot
# systemd-boot entry or a one-shot GRUB entry), require it on /proc/cmdline
# after the reboot, restore the boot configuration and require the baseline
# command line on the boot after that. The sequencing lives in Runner/utils/lib_bootargs.sh.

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
. "$TOOLS/lib_bootargs.sh"

TESTNAME="Boot_Args_Oneshot_Validation"
RES_FILE="$PWD/$TESTNAME.res"
PHASE=check
STATE_DIR="/var/lib/testkit/$TESTNAME"
BOOT_ARGS=auto
EXPECT=""
REBOOT_DELAY=20
ARG_ERROR=""

# usage
# Print supported options without executing validation.
usage() {
    cat <<EOF
Usage: $0 [options]
Validate kernel arguments set from Linux for one boot and their restore.
  --phase check|arm|verify|trigger|restore
                         check (default): require --expect on this boot,
                           never changes the boot configuration.
                         arm: DESTRUCTIVE, set --args for the next boot.
                         verify: run twice, on the argument boot (checks and
                           restores) and on the boot after it (checks the
                           restore and publishes the verdict).
                         trigger: last step, reboot when a reboot is pending.
                         restore: undo an armed boot configuration.
  --state-dir <dir>      Persistent state across reboots (default: $STATE_DIR)
  --args <list|auto>     Arguments the arm phase sets (default auto: the
                           harmless marker testkit.oneshot=<boot id prefix>)
  --expect <list>        Arguments the check phase requires on /proc/cmdline
  --reboot-delay <s>     Seconds between trigger returning and the reboot
                           (default: $REBOOT_DELAY)
Standalone: ./run.sh --phase arm; ./run.sh --phase trigger; after each of the
next two boots ./run.sh --phase verify; ./run.sh --phase trigger.
EOF
}

# parse_args <arguments>...
# Parse options before touching runtime state. Errors are kept in ARG_ERROR
# so the trigger phase never writes a result file.
parse_args() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --help ]; then
            usage
            PHASE=help
            return 0
        fi
        if [ "$#" -lt 2 ]; then
            ARG_ERROR="Missing value for $1"
            return 0
        fi
        case "$1" in
            --phase) PHASE="$2" ;;
            --state-dir) STATE_DIR="$2" ;;
            --args) BOOT_ARGS="$2" ;;
            --expect) EXPECT="$2" ;;
            --reboot-delay) REBOOT_DELAY="$2" ;;
            *)
                ARG_ERROR="Unknown option=$1"
                return 0
                ;;
        esac
        shift 2
    done
}

# finish_precondition <SKIP|FAIL> <reason>
# End a run whose preconditions fail. In the arm phase the shared driver
# publishes <TESTNAME>_Arm and still requests the reboot the harness waits
# for, so the verify phases carry the verdict. A FAIL in the verify or restore
# phase also goes through the driver, which restores the boot configuration
# and keeps the reboot sequence going; other results finish directly.
finish_precondition() {
    case "$PHASE" in
        arm)
            if [ "$1" = FAIL ]; then
                # shellcheck disable=SC2034 # Read by bootargs_phase_main.
                BOOTARGS_ARM_FAIL="$2"
            else
                # shellcheck disable=SC2034 # Read by bootargs_phase_main.
                BOOTARGS_ARM_SKIP="$2"
            fi
            bootargs_phase_main arm "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" ""
            exit 0
            ;;
        verify|restore)
            if [ "$1" = FAIL ]; then
                # The driver still restores, advances the sequence and
                # requests the reboot, then publishes this FAIL.
                # shellcheck disable=SC2034 # Read by bootargs_phase_main.
                BOOTARGS_PHASE_FAIL="$2"
                bootargs_phase_main "$PHASE" "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" ""
                exit 0
            fi
            ;;
    esac
    test_result_finish "$1" "$2"
}

parse_args "$@"
[ "$PHASE" = help ] && exit 0
case "$REBOOT_DELAY" in
    ''|*[!0-9]*)
        delay_ok=0
        ;;
    *)
        delay_ok=1
        [ "$REBOOT_DELAY" -le 3600 ] || delay_ok=0
        ;;
esac
if [ "$delay_ok" = 0 ] && [ -z "$ARG_ERROR" ]; then
    ARG_ERROR="Invalid --reboot-delay=$REBOOT_DELAY, use 0..3600 seconds"
fi
if [ "$PHASE" = trigger ]; then
    if [ -n "$ARG_ERROR" ]; then
        log_warn "$ARG_ERROR, a pending reboot uses a 20 s delay"
        REBOOT_DELAY=20
    fi
    bootargs_phase_main trigger "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" ""
    exit 0
fi
test_result_init "$TESTNAME" "$RES_FILE" || exit 1
[ -z "$ARG_ERROR" ] || finish_precondition FAIL "$ARG_ERROR"
case "$PHASE" in
    arm|restore)
        if [ "$(id -u 2>/dev/null)" != 0 ]; then
            finish_precondition SKIP "Changing the boot configuration needs root (--phase $PHASE)"
        fi
        if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr tee od dd sync; then
            finish_precondition SKIP "Required tools are missing from the image: awk, sed, tr, tee, od, dd and sync"
        fi
        ;;
esac

case "$PHASE" in
    check)
        cmdline="$(cat /proc/cmdline 2>/dev/null)" ||
            test_result_finish FAIL "/proc/cmdline is unreadable"
        log_info "[BOOTARGS] /proc/cmdline: $cmdline"
        log_info "[BOOTARGS] LoaderEntrySelected=$(bootargs_efivar LoaderEntrySelected) LoaderInfo=$(bootargs_efivar LoaderInfo)"
        if [ -z "$EXPECT" ]; then
            test_result_finish SKIP "Nothing to check: run the arm and verify phases (the YAML's testkit.reboot sequence), or pass --expect"
        fi
        bootargs_valid_args "$EXPECT" || test_result_finish FAIL "Invalid --expect '$EXPECT'"
        for token in $EXPECT; do
            if bootargs_has_token "$token" "$cmdline"; then
                test_result_record PASS "$token is on the kernel command line"
            else
                test_result_record FAIL "$token is not on the kernel command line"
            fi
        done
        test_result_finish
        ;;
    arm)
        if [ "$BOOT_ARGS" = auto ]; then
            marker="$(system_boot_id 2>/dev/null | tr -cd '0-9a-f' | cut -c1-12)"
            [ -n "$marker" ] || marker=armed
            BOOT_ARGS="testkit.oneshot=$marker"
            log_info "[BOOTARGS] --args auto: marker $BOOT_ARGS (a module-style parameter the kernel ignores)"
        fi
        bootargs_phase_main arm "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" "$BOOT_ARGS"
        ;;
    verify)
        bootargs_init "$STATE_DIR" || test_result_finish FAIL "Cannot create $STATE_DIR"
        armed="$(bootargs_state_get args)"
        bootargs_phase_main verify "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" "" \
            "$SCRIPT_DIR/run.sh" --phase check --expect "$armed"
        ;;
    restore)
        bootargs_phase_main restore "$TESTNAME" "$RES_FILE" "$STATE_DIR" "$REBOOT_DELAY" ""
        ;;
    *)
        test_result_finish FAIL "Unsupported --phase $PHASE, use check, arm, verify, trigger or restore"
        ;;
esac
exit 0
