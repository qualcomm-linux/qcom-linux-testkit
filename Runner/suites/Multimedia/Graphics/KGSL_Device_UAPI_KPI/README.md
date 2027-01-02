# KGSL_Device_UAPI_KPI

Level: kpi. Build: Config 2 / overlay image (kgsl module, `/dev/kgsl-3d0`).
Scenario: Property queries are on the GPU driver start-up path of every GL/Vulkan client.

200 warm-up calls, then RUNS runs of CALLS timed ioctl calls (perf_counter_ns around each call, data verified). Per-run min/p50/p99/max and the median row are printed and saved to `results/KGSL_Device_UAPI_KPI/run-*/kgsl_getproperty_latency.tsv`. Goals are optional and never defaulted from one run: PASS when the measurement completed with verified data and the median p99 is within the generic 10 ms sanity bound (GETPROPERTY copies 16 bytes, a longer p99 is a stall in the driver, not a board goal); FAIL when that bound or a supplied goal is missed or a call fails. Workload: getproperty VERSION, overlay build.

Uses the bundled `Runner/utils/kgsl_uapi_client.py` and `Runner/utils/lib_kgsl.sh`.

| Option | Default | Purpose |
| --- | --- | --- |
| `--device` | `/dev/kgsl-3d0` | KGSL node |
| `--case-timeout` | `300` | Deadline in seconds |
| `--runs` | `5` | Measured runs |
| `--iterations` | `2000` | Calls per run |
| `--max-p50-us` | `0` | Optional goal for the median p50, 0 = report only |
| `--max-p99-us` | `0` | Optional goal for the median p99, 0 = report only |

## Standalone usage

```
cd Runner/suites/Multimedia/Graphics/KGSL_Device_UAPI_KPI
./run.sh
```

YAML parameters map to the options above with the same defaults. Needs `python3`;
no network or LAVA. Result: `KGSL_Device_UAPI_KPI.res`, evidence under `results/KGSL_Device_UAPI_KPI/run-*`.

SKIP: `/dev/kgsl-3d0` absent and no `msm_kgsl` module for the running
kernel (base image), `python3` missing, UAPI major < 3. With the module
installed but no device node the suite FAILs.
A bad option FAILs.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
