#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Force_Reboot_Boot_Time_KPI: time to boot readiness after a forced reset.
# Runs the Force_Reboot_Validation phased runner in KPI mode: every cycle
# also records systemd's FinishTimestampMonotonic (seconds since the kernel
# started) and the last verify prints median, min and max after the warm-up.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
FORCE_REBOOT_TESTNAME=Force_Reboot_Boot_Time_KPI
FORCE_REBOOT_RES_DIR=$SCRIPT_DIR
FORCE_REBOOT_DEFAULT_ITERATIONS=5
FORCE_REBOOT_KPI=1
export FORCE_REBOOT_TESTNAME FORCE_REBOOT_RES_DIR FORCE_REBOOT_DEFAULT_ITERATIONS FORCE_REBOOT_KPI
exec sh "$SCRIPT_DIR/../Force_Reboot_Validation/run.sh" "$@"
