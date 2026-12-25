#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Force_Reboot_Stability: repeated forced resets (default 3 cycles). It runs
# the Force_Reboot_Validation phased runner under its own result name, so every
# cycle repeats the same per-boot checks and the first failing cycle is named.

SCRIPT_DIR="$(
    cd "$(dirname "$0")" || exit 1
    pwd
)"
FORCE_REBOOT_TESTNAME=Force_Reboot_Stability
FORCE_REBOOT_RES_DIR=$SCRIPT_DIR
FORCE_REBOOT_DEFAULT_ITERATIONS=3
export FORCE_REBOOT_TESTNAME FORCE_REBOOT_RES_DIR FORCE_REBOOT_DEFAULT_ITERATIONS
exec sh "$SCRIPT_DIR/../Force_Reboot_Validation/run.sh" "$@"
