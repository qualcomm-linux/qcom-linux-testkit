#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# FastRPC_Reboot_Consistency_Stability: stability level of the phased FastRPC reboot suite. The phases, checks and
# state handling live in ../FastRPC_Reboot_Consistency/run.sh, this entry point
# only selects the result name, the state directory and the cycle default.
SCRIPT_DIR="$(
  cd "$(dirname "$0")" || exit 1
  pwd
)"
MAIN="$SCRIPT_DIR/../FastRPC_Reboot_Consistency/run.sh"
if [ ! -f "$MAIN" ]; then
    echo "[ERROR] $MAIN is missing, this suite needs FastRPC_Reboot_Consistency" >&2
    exit 1
fi
CYCLES="${CYCLES:-10}"
STATE_DIR="${STATE_DIR:-/var/tmp/FastRPC_Reboot_Consistency_Stability}"
exec sh "$MAIN" --result-name "FastRPC_Reboot_Consistency_Stability" --cycles "$CYCLES" --state-dir "$STATE_DIR" "$@"
