#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause-Clear
# Repeat submit+write+fence cycles and create-to-max/destroy cycles with resource-health checks.

# shellcheck disable=SC2034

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
if [ -z "${__INIT_ENV_LOADED:-}" ]; then
    # shellcheck disable=SC1090
    . "$INIT_ENV"
    __INIT_ENV_LOADED=1
fi

# shellcheck disable=SC1090
. "$INIT_ENV"
# shellcheck disable=SC1091
. "$TOOLS/functestlib.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_display.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kgsl_fence.sh"
TESTNAME="KGSL_Context_Fence_Stability"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# Defaults match the YAML params, they are read by lib_kgsl_fence.sh.
KG_WALL="580"
KG_TIMEOUT_MS="5000"
KG_ITERATIONS="1000"
KG_CYCLES="200"
KG_MAX_CONTEXTS="1024"
KG_MAX_SLAB_KB="32768"
kgslf_parse_args "$TESTNAME" "--timeout-ms --iterations --cycles --max-contexts --max-slab-kb" "$@"
kgslf_run_suite "$TESTNAME" stability
