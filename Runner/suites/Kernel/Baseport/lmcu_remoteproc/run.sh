#!/bin/sh

# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Entry point for run-test.sh, which locates a suite by its run.sh. LMCU is
# registered by Linux as the lpaicp remoteproc and is validated by the shared DSP
# runner, so this script holds no test logic. Extra arguments such as --ssr are
# passed through.
SCRIPT_DIR="$(
  cd "$(dirname "$0")" || exit 1
  pwd
)"

exec "$SCRIPT_DIR/../cdsp_remoteproc/run.sh" --firmware lpaicp --testname lmcu_remoteproc "$@"
