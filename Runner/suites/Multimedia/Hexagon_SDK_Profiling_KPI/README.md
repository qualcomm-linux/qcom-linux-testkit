# Hexagon_SDK_Profiling_KPI

KPI of the Hexagon SDK profiling example HLOS round-trip time (us): one warm-up and several samples per domain and PD, median/min/max table. Config 2/overlay build required; SDK payload must be present or the suite SKIPs.

## Standalone usage

```
./run.sh --sdk-dir /opt/hexagon-sdk-examples --samples 5 [--goal-us US]
```

Options map to the YAML params: --samples SAMPLES, --goal-us GOAL_US, plus --sdk-dir SDK_EXAMPLES_DIR,
--sdk-url SDK_EXAMPLES_URL, --example, --skel, --domain-name, --pd-mode, --timeout.
Shared logic lives in Runner/utils/lib_hexagon_profiling.sh; see Hexagon_SDK_Profiling_Validation
for the example flags and report format assumptions.

SKIP: not root, payload or skel missing, no runnable FastRPC domain, PD mode unsupported.
FAIL: example run failure or timeout, invalid measurement, missed supplied goal
(--goal-us must match [0-9]+(.[0-9]+)?), FastRPC/DSP kernel fault.
SKIP also: the example rejects the configured flag or prints a report without
per-call rows (format unconfirmed).

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
