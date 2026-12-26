# Hexagon_SDK_Profiling_Stability

Sustained repetition of the Hexagon SDK profiling example (default, powerboost, uncached) per domain and PD, checking every iteration and file-descriptor/SUnreclaim slab health. Config 2/overlay build required; SDK payload must be present or the suite SKIPs.

## Standalone usage

```
./run.sh --sdk-dir /opt/hexagon-sdk-examples --iterations 20
```

Options map to the YAML params: --iterations ITERATIONS, --max-mem-drop-kb MAX_MEM_DROP_KB, plus --sdk-dir SDK_EXAMPLES_DIR,
--sdk-url SDK_EXAMPLES_URL, --example, --skel, --domain-name, --pd-mode, --timeout.
Shared logic lives in Runner/utils/lib_hexagon_profiling.sh; see Hexagon_SDK_Profiling_Validation
for the example flags and report format assumptions.

SKIP: not root, payload or skel missing, no runnable FastRPC domain, PD mode unsupported.
FAIL: run failure, unparsable report, FastRPC device fd growth in the example's own processes, or SUnreclaim slab growth above --max-mem-drop-kb (default 64 MB, an operator bound, values printed), invalid
measurement or missed supplied goal (KPI), FastRPC/DSP kernel fault.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
