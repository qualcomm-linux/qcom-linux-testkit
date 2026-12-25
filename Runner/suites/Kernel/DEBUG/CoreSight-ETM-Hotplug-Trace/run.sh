#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Trace across CPU hotplug: after each CPU offline/online the ETM/ETE source is enabled again and a capture holds its trace ID.
# The test engine is Runner/utils/lib_coresight_hotplug.sh.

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
. "$TOOLS/coresight_common.sh"

# shellcheck disable=SC2034 # Read by the sourced engine.
TESTNAME="CoreSight-ETM-Hotplug-Trace"
# shellcheck disable=SC2034
HOTPLUG_DEFAULT_CYCLES=3
# shellcheck disable=SC2034
HOTPLUG_DEFAULT_CONCURRENT=0
# shellcheck disable=SC2034
HOTPLUG_DEFAULT_CPUS=all
# shellcheck disable=SC2034
HOTPLUG_DEFAULT_MAX_SECONDS=900
# shellcheck disable=SC2034
HOTPLUG_REQUIRE_PEER=0
# shellcheck disable=SC2034
HOTPLUG_FD_CHECK=0
# shellcheck disable=SC1091
. "$TOOLS/lib_coresight_hotplug.sh"
