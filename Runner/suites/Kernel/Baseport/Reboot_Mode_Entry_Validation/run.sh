#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Validate a "reboot <mode>" request into the boot firmware's bootloader
# (fastboot) or EDL mode: a bound reboot-mode provider registers the mode, the
# kernel takes the request, and the target stays out of Linux until the lab
# power-cycles it, then boots Linux again.
#
# Three phases share one state directory. --phase arm checks the provider and
# records the boot. Its result is published by the next YAML step, then
# --phase trigger requests the reboot in the foreground, inside the same test
# action. The job then power-cycles the target, with the lab controller, and
# --phase verify runs in the next boot. It requires that Linux did not boot in
# between, which is what happens when the firmware ignores the mode.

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

# Each mode is its own test, so both can run in one job.
TESTNAME="Reboot_Mode_Entry_Validation"
case " $* " in
    *" --mode bootloader "*) TESTNAME="${TESTNAME}_Bootloader" ;;
    *" --mode edl "*) TESTNAME="${TESTNAME}_EDL" ;;
esac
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
MODE=""
STATE_DIR="$PWD/results/$TESTNAME/state"
# The lab power-cycles the target after the request; an orderly reboot when
# the arm phase does not request the mode is only useful without that.
REBOOT_FALLBACK=0

usage() {
    cat <<EOF
Usage: $0 --mode bootloader|edl [--phase arm|trigger|verify]
          [--state-dir DIR] [--fallback-reboot 0|1] [--help]

  --mode             Reboot mode to request: bootloader (fastboot) or edl.
  --phase            arm checks that a bound provider registers the mode;
                     trigger, run after the arm result is published, requests
                     "reboot <mode>"; verify runs after the lab power-cycled
                     the target (default $PHASE).
  --state-dir        State shared by the phases; it must survive the reset
                     (default \$PWD/results/$TESTNAME/state).
  --fallback-reboot  1 reboots the target normally when arm does not request
                     the mode (default $REBOOT_FALLBACK).

The target stays in the requested mode until the lab power-cycles it, for
example with LAVA's hard_reset command, before --phase verify.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --mode|--phase|--state-dir|--fallback-reboot)
            [ "$#" -ge 2 ] || test_result_finish FAIL "$1 needs a value"
            case "$1" in
                --mode) MODE=$2 ;;
                --phase) PHASE=$2 ;;
                --state-dir) STATE_DIR=$2 ;;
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
case "$MODE" in
    bootloader|edl) ;;
    *) test_result_finish FAIL "--mode must be bootloader or edl, got '$MODE'" ;;
esac
case "$REBOOT_FALLBACK" in
    0|1) ;;
    *) test_result_finish FAIL "--fallback-reboot must be 0 or 1, got '$REBOOT_FALLBACK'" ;;
esac

if ! CHECK_DEPS_NO_EXIT=1 check_dependencies awk sed tr grep head cat dmesg find sort; then
    test_result_finish SKIP "Image-provided utilities for reboot mode validation are unavailable"
fi
OUT_DIR=$(test_create_run_directory "$PWD/results/$TESTNAME") ||
    test_result_finish FAIL "Cannot create evidence under CWD=$PWD"
reboot_state_init "$STATE_DIR" || test_result_finish FAIL "Cannot use state directory $STATE_DIR"
log_info "Phase $PHASE, mode $MODE, evidence $OUT_DIR, state $REBOOT_STATE_DIR"

# cleanup
# Remove the journal mount unit of an arm phase that did not record its
# reboot request (reboot_arm_cleanup).
cleanup() {
    [ "$PHASE" != arm ] || reboot_arm_cleanup "$OUT_DIR"
    return 0
}
# shellcheck disable=SC2034 # Consumed by shared finalization.
TEST_RESULT_CLEANUP=cleanup
trap cleanup 0
trap 'test_result_finish FAIL "Reboot mode validation interrupted"' HUP INT TERM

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
    reboot_verify_start "the power cycle" "'reboot $MODE'"
    armed_mode=$(reboot_state_get mode || true)
    [ "$armed_mode" = "$MODE" ] ||
        test_result_finish FAIL "The arm phase requested '${armed_mode:-none}', not '$MODE'; use the same --mode and --state-dir"
    marker=$(reboot_state_get marker || true)
    [ -n "$marker" ] ||
        test_result_finish FAIL "The arm phase recorded no kernel log marker, so the boots in between cannot be counted; rerun --phase arm"
    offset=$(reboot_marker_boot_log "$marker" "$OUT_DIR/armed-boot-kernel.log")
    case $? in
        0)
            if [ "$offset" -eq 1 ]; then
                test_result_record PASS "Linux did not boot between 'reboot $MODE' and the power cycle, the target stayed out of Linux"
            else
                test_result_record FAIL "Linux booted $((offset - 1)) time(s) between 'reboot $MODE' and the power cycle: the boot firmware did not enter $MODE and booted Linux instead"
            fi
            ;;
        1) test_result_record FAIL "No boot in the journal holds the arm marker $marker, so the boots since 'reboot $MODE' cannot be counted" ;;
        *) test_result_finish FAIL "The journal keeps no earlier boot (arm phase journal: $(reboot_state_get journal || printf 'no record')), so whether the target stayed in $MODE cannot be checked" ;;
    esac
    # The kernel prints the restart command after journald has stopped, so
    # only a pstore console record of the armed boot can hold it.
    if records=$(reboot_pstore_find "Restarting system with command '$MODE'" console); then
        log_info "The previous boot ended in the kernel restart with command '$MODE': $(printf '%s\n' "$records" | tr '\n' ' ')"
    else
        log_info "No pstore console record holds the kernel restart message for '$MODE'"
    fi
    log_info "That the firmware entered $MODE, rather than hanging, is shown by the host: the console or USB state before the power cycle"
    test_result_finish
fi

# Arm phase.
reboot_state_reset || test_result_finish FAIL "Cannot write $REBOOT_STATE_FILE"
reboot_state_set mode "$MODE" || true
if [ "$(id -u)" -ne 0 ]; then
    reboot_arm_finish SKIP "Requesting 'reboot $MODE' needs root" "$OUT_DIR/trigger.log"
fi
if ! nodes=$(reboot_mode_dt_nodes); then
    reboot_arm_finish SKIP "The running device tree declares no reboot modes, so 'reboot $MODE' is not passed to the boot firmware on this target" "$OUT_DIR/trigger.log"
fi
providers=""
unbound=""
dmesg >"$OUT_DIR/kernel.log" 2>/dev/null || : >"$OUT_DIR/kernel.log"
for node in $nodes; do
    reboot_mode_dt_names "$node" | grep -qx -- "$MODE" || continue
    compat=$(dt_property_text "$node" compatible 2>/dev/null || true)
    label=${node##*/}
    [ -z "$compat" ] || label="$label (compatible '$compat')"
    why=""
    if ! dev=$(find_device_for_dt_node "$node" | head -n 1) || [ -z "$dev" ]; then
        why="$label declares '$MODE' but no device was created for it"
    elif ! drv=$(platform_device_driver_name "$dev"); then
        why="${dev##*/} for $label has no driver, $(reboot_mode_unbound_reason "$dev" "$OUT_DIR/kernel.log")"
    elif registered=$(reboot_mode_class_modes "$drv" 2>/dev/null) && [ -n "$registered" ] &&
         ! printf '%s\n' "$registered" | grep -qx -- "$MODE"; then
        why="$drv is bound but did not register '$MODE' (registered: $(printf '%s\n' "$registered" | tr '\n' ' ' | sed 's/ $//'))"
    fi
    if [ -n "$why" ]; then
        log_warn "$why"
        unbound="$unbound${unbound:+; }$why"
        continue
    fi
    providers="$providers ${dev##*/}($drv)"
done
providers=${providers# }
if [ -z "$providers" ]; then
    # A mode the device tree declares but no driver serves is unusable, not
    # absent: FAIL, as Reboot_Mode_Provider_Validation reports it too.
    if [ -n "$unbound" ]; then
        reboot_arm_finish FAIL "The device tree declares '$MODE' but no bound reboot-mode provider registers it, so 'reboot $MODE' cannot be requested: $unbound (Reboot_Mode_Provider_Validation has the provider details)" "$OUT_DIR/trigger.log"
    fi
    reboot_arm_finish SKIP "No reboot-mode provider in the device tree declares '$MODE' on this target" "$OUT_DIR/trigger.log"
fi
test_result_record PASS "'$MODE' is registered by $providers"

reboot_mark_boot "$TESTNAME" "$REBOOT_STATE_DIR"
case $? in
    0) log_info "Marker $(reboot_state_get marker || true) is in the $(reboot_state_get journal || true) journal" ;;
    1) reboot_arm_finish FAIL "$REBOOT_REASON, so the verify phase could not count the boots in between; 'reboot $MODE' was not requested" "$OUT_DIR/trigger.log" ;;
    *) reboot_arm_finish FAIL "$REBOOT_REASON; the verify phase could not count the boots in between, so 'reboot $MODE' was not requested" "$OUT_DIR/trigger.log" ;;
esac
reboot_snapshot "$OUT_DIR" || reboot_arm_finish FAIL "Cannot record the boot state in $REBOOT_STATE_FILE" "$OUT_DIR/trigger.log"
reboot_arm_pending reboot "$MODE" ||
    reboot_arm_finish FAIL "Cannot record the pending reboot in $REBOOT_STATE_FILE" "$OUT_DIR/trigger.log"
reboot_arm_finish PASS "Armed: 'reboot $MODE' follows in --phase trigger after this result is published; power-cycle the target, then run --phase verify" "$OUT_DIR/trigger.log"
