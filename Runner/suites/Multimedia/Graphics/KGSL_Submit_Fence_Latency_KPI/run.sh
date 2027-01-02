#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause-Clear
# Measure KGSL submit-to-retire and submit-to-fence-signal latency of NOP IBs.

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
TESTNAME="KGSL_Submit_Fence_Latency_KPI"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# Defaults match the YAML params, they are read by lib_kgsl_fence.sh.
KG_WALL="240"
KG_TIMEOUT_MS="5000"
KG_SAMPLES="200"
KG_WARMUP="20"
KG_GOAL_RETIRE=""
KG_GOAL_FENCE=""
kgslf_parse_args "$TESTNAME" "--timeout-ms --samples --warmup --goal-retire-p99-us --goal-fence-p99-us" "$@"
kgslf_run_suite "$TESTNAME" kpi
