# Hexagon_SDK_QPrintf_Concurrency

Concurrency of the Hexagon SDK qprintf example: overlapping clients on every runnable FastRPC domain and PD, each verified independently for exit 0, success line and qprintf lines, with a clean kernel log. Overlay build required (PR54670). Shares Runner/utils/lib_hexagon_qprintf.sh
with Hexagon_SDK_QPrintf_Validation, which is its functional partner.

## Standalone usage

    ./run.sh [--examples-dir DIR] [--examples-url URL] [--example NAME]
             [--domain-name NAME] [--pd-mode both|signed-only|unsigned-only]
             [--farf-mask MASK] [--timeout SEC] [--max-clients N]

Defaults match the YAML params. SKIP: not root, payload or skel missing, no
runnable domain, fewer than two domain/PD targets. Failures print the example output head and the
first failing client. Evidence: results/Hexagon_SDK_QPrintf_Concurrency/.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Scope: one client per distinct domain/PD target, run together; needs at least 2 targets (counted before launch, SKIP otherwise; `--max-clients` must be >= 2). Only each client's own output is credited, the shared journal is not. Several clients on one domain and PD are an open gap.
