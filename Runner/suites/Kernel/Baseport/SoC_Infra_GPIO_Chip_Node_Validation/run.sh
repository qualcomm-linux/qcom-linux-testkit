#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Validate that the expected GPIO chip (gpiochip0 by default) is registered, as
# listed in the debugfs gpio file (/sys/kernel/debug/gpio).

# ---------- Repo env + helpers ----------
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

# Only source once (idempotent)
# NOTE: We intentionally **do not export** any new vars. They stay local to this shell.
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"

TESTNAME="SoC_Infra_GPIO_Chip_Node_Validation"
RES_FILE="./$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# The GPIO chip that must be registered. Chips are numbered in registration order,
# so gpiochip0 is the first one the kernel registered.
EXPECTED_GPIOCHIP="${EXPECTED_GPIOCHIP:-gpiochip0}"

COPY_FILE="./gpio_debugfs.log"
CHIPS_FILE="./gpio_chips.log"
READ_ERR_FILE="./gpio_debugfs_read_error.log"

log_info "--------------------------------------------------------------------------"
log_info "Starting $TESTNAME"

# The shared package recovery runs when the image allows it, and the test skips
# when a utility is still missing.
if ! CHECK_DEPS_NO_EXIT=1 check_dependencies cat grep; then
    test_result_finish "SKIP" "$TESTNAME SKIP: required base utilities are unavailable"
fi

# Start from empty artifacts, so no file of an earlier run stays beside this result.
if ! printf '' >"$COPY_FILE" || ! printf '' >"$CHIPS_FILE" || ! printf '' >"$READ_ERR_FILE"; then
    test_result_finish "FAIL" "$TESTNAME FAIL: cannot create the log files in $(pwd)"
fi

# The value becomes part of a regular expression and of two paths, so only the
# gpiochip<number> form is accepted.
if ! printf '%s\n' "$EXPECTED_GPIOCHIP" | grep -Eq '^gpiochip[0-9]+$'; then
    test_result_finish "FAIL" "$TESTNAME FAIL: EXPECTED_GPIOCHIP must have the form gpiochip<number>, got: $EXPECTED_GPIOCHIP"
fi

# debugfs is an optional interface. It needs CONFIG_DEBUG_FS, a mount and root.
# An unavailable interface is a SKIP, not a FAIL. FAIL is kept below for the cases
# where the interface is present and the chip is missing or the file is unusable.
if ! debugfs_root=$(socinfra_debugfs_root); then
    test_result_finish "SKIP" "$TESTNAME SKIP: debugfs is not mounted or not readable, so the GPIO chip list is unavailable (mount -t debugfs debugfs /sys/kernel/debug, run as root)"
fi
gpio_file="$debugfs_root/gpio"
if [ ! -e "$gpio_file" ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: $gpio_file does not exist, the kernel does not expose the GPIO chip list in debugfs"
fi
if [ ! -r "$gpio_file" ]; then
    test_result_finish "SKIP" "$TESTNAME SKIP: $gpio_file is not readable, run as root"
fi

# From here the interface exists, so a failure is a FAIL. The content is copied
# once and every later step reads the copy.
log_info "Reading $gpio_file"
if ! cat "$gpio_file" >"$COPY_FILE" 2>"$READ_ERR_FILE"; then
    log_file_with_label "GPIO-READ-ERROR" "$READ_ERR_FILE" 10
    test_result_finish "FAIL" "$TESTNAME FAIL: $gpio_file exists but cannot be read (details in $READ_ERR_FILE)"
fi
if [ ! -s "$COPY_FILE" ]; then
    test_result_finish "FAIL" "$TESTNAME FAIL: $gpio_file is empty, so no GPIO chip is registered"
fi

# One header line per chip, at the start of the line. The rest of the header
# differs between kernel versions ("gpiochip0: GPIOs 0-175, parent: ..." on older
# kernels, "gpiochip0: 12 GPIOs, parent: ..." on newer ones), so only the name and
# the colon are matched. grep returns 1 when nothing matches and 2 or more when it
# fails, and only the first case is a normal outcome.
grep -E '^gpiochip[0-9]+:' "$COPY_FILE" >"$CHIPS_FILE"
chips_rc=$?
if [ "$chips_rc" -gt 1 ]; then
    test_result_finish "FAIL" "$TESTNAME FAIL: cannot scan $COPY_FILE for GPIO chips (grep rc=$chips_rc)"
fi
chip_total=$(grep -c '' "$CHIPS_FILE" 2>/dev/null)
case "$chip_total" in
    ''|*[!0-9]*)
        test_result_finish "FAIL" "$TESTNAME FAIL: cannot count the GPIO chips in $CHIPS_FILE"
        ;;
esac
log_info "GPIO chips listed in $gpio_file: $chip_total (artifacts: $CHIPS_FILE, $COPY_FILE)"
log_file_with_label "GPIO-CHIPS" "$CHIPS_FILE" 50

# Other views of the same chip, shown to help with a failure. They are not part
# of the verdict, because the character device needs CONFIG_GPIO_CDEV.
sysfs_state="absent"
[ -e "/sys/bus/gpio/devices/$EXPECTED_GPIOCHIP" ] && sysfs_state="present"
cdev_state="absent"
[ -e "/dev/$EXPECTED_GPIOCHIP" ] && cdev_state="present"
log_info "Cross-check, not part of the verdict: /sys/bus/gpio/devices/$EXPECTED_GPIOCHIP is $sysfs_state, /dev/$EXPECTED_GPIOCHIP is $cdev_state"

match_line=$(grep -E "^${EXPECTED_GPIOCHIP}:" "$CHIPS_FILE")
match_rc=$?
case "$match_rc" in
    0)
        log_info "Found: $match_line"
        test_result_record "PASS" "$EXPECTED_GPIOCHIP is registered in $gpio_file ($chip_total GPIO chips listed)"
        ;;
    1)
        log_fail "$EXPECTED_GPIOCHIP is not listed in $gpio_file"
        test_result_record "FAIL" "$EXPECTED_GPIOCHIP is not listed in $gpio_file ($chip_total GPIO chips listed, see $CHIPS_FILE; sysfs $sysfs_state, /dev $cdev_state)"
        ;;
    *)
        test_result_finish "FAIL" "$TESTNAME FAIL: cannot search $CHIPS_FILE for $EXPECTED_GPIOCHIP (grep rc=$match_rc)"
        ;;
esac

test_result_finish
