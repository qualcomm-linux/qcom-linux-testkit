# KGSL_Device_UAPI_Stability

Level: stability. Build: Config 2 / overlay image (kgsl module, `/dev/kgsl-3d0`).
Scenario: A GL or compositor client repeatedly opens the device, queries properties and maps the memstore.

Open gap: context create/destroy and GPUOBJ alloc/free cycling are not exercised here.

Every iteration compares getproperty answers with a reference; every open/close cycle maps and reads the memstore and requires the fd count back at baseline. At the end the thread count must equal the baseline and the sysfs node must still exist. RSS is reported, not gated: the Python allocator and the page cache move it without a KGSL leak. The first failing iteration is named in the FAIL reason. Per-process counters and GPU faults are guarded as in the validation suite.

Uses the bundled `Runner/utils/kgsl_uapi_client.py` and `Runner/utils/lib_kgsl.sh`.

| Option | Default | Purpose |
| --- | --- | --- |
| `--device` | `/dev/kgsl-3d0` | KGSL node |
| `--case-timeout` | `900` | Deadline in seconds |
| `--iterations` | `1000` | getproperty rounds per cycle |
| `--open-iterations` | `50` | open, getproperty, memstore mmap, close cycles per round |
| `--max-slab-growth-kb` | `0` | FAIL when SUnreclaim grows more than this many kB over the run; 0 = report only |
| `--duration` | `0` | Seconds to keep repeating rounds, 0 = one round; `--case-timeout` must be at least the duration plus 60 |

## Standalone usage

```
cd Runner/suites/Multimedia/Graphics/KGSL_Device_UAPI_Stability
./run.sh
```

YAML parameters map to the options above with the same defaults. Needs `python3`;
no network or LAVA. Result: `KGSL_Device_UAPI_Stability.res`, evidence under `results/KGSL_Device_UAPI_Stability/run-*`.

SKIP: `/dev/kgsl-3d0` absent and no `msm_kgsl` module for the running
kernel (base image), `python3` missing, UAPI major < 3. With the module
installed but no device node the suite FAILs.
A bad option FAILs.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
