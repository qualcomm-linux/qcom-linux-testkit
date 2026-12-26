# Hexagon_SDK_QPrintf_Stability

Stability of the Hexagon SDK qprintf example: ITERATIONS repeated runs on every runnable FastRPC domain and PD, each checking exit 0, success line and qprintf lines, plus endpoint presence and kernel errors. Overlay build required (PR54670). Shares Runner/utils/lib_hexagon_qprintf.sh
with Hexagon_SDK_QPrintf_Validation, which is its functional partner.

## Standalone usage

    ./run.sh [--examples-dir DIR] [--examples-url URL] [--example NAME]
             [--domain-name NAME] [--pd-mode both|signed-only|unsigned-only]
             [--farf-mask MASK] [--timeout SEC] [--iterations N]

Defaults match the YAML params. SKIP: not root, payload or skel missing, no
runnable domain. Failures print the example output head and the
first failing iteration. Evidence: results/Hexagon_SDK_QPrintf_Stability/.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Scope: repeated-run correctness (every iteration checks exit, success line and qprintf lines), endpoint presence and kernel errors. Daemon fd, thread and slab growth are not measured; MemAvailable is logged for information only.
