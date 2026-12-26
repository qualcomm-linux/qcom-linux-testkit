#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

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
# shellcheck disable=SC1091
. "$TOOLS/lib_display.sh"
# shellcheck disable=SC1091
. "$TOOLS/lib_kgsl.sh"
TESTNAME="KGSL_GPU_Memory_Stability"
RES_FILE="$PWD/$TESTNAME.res"
test_result_init "$TESTNAME" "$RES_FILE" || exit 1

# shellcheck disable=SC2034 # consumed by lib_kgsl.sh
KGSL_DEVICE=/dev/kgsl-3d0
# shellcheck disable=SC2034
KGSL_TIMEOUT=900
# shellcheck disable=SC2034
KGSL_ITERATIONS=10000
# shellcheck disable=SC2034
KGSL_DURATION=0
# shellcheck disable=SC2034
KGSL_WORKERS=0
# shellcheck disable=SC2034
KGSL_SAMPLES=20
# shellcheck disable=SC2034
KGSL_WARMUP=3
# shellcheck disable=SC2034
KGSL_MAX_MEDIAN_US=0

kgsl_parse_args "device timeout iterations duration" "Repeat KGSL alloc/free and check counters return to baseline." "$@"
kgsl_run stability "$TESTNAME" "$TOOLS"
