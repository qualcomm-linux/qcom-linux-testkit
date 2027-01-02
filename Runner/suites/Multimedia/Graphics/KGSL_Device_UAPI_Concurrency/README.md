# KGSL_Device_UAPI_Concurrency

Level: concurrency. Build: Config 2 / overlay image (kgsl module, `/dev/kgsl-3d0`).
Scenario: Several GPU clients query properties at the same time on one device.

N threads (default one per CPU, max 8) start on a barrier. Even workers open their own fd, odd workers share the main fd. Each runs VERSION, DEVICE_INFO and MMU_ENABLE rounds and compares every answer with a reference taken before the start. The common window of all workers (max start to min end) must be at least half of the shortest worker, otherwise the run is invalid and FAILs. The case also keeps the fd, per-process counter and GPU-fault guards.

Uses the bundled `Runner/utils/kgsl_uapi_client.py` and `Runner/utils/lib_kgsl.sh`.

| Option | Default | Purpose |
| --- | --- | --- |
| `--device` | `/dev/kgsl-3d0` | KGSL node |
| `--case-timeout` | `300` | Deadline in seconds |
| `--threads` | `auto` | Worker threads, at least 2; `auto` (or `0`) detects min(nproc,8), at least 2, and the client prints the count used |
| `--iterations` | `3000` | Rounds of three getproperty calls per worker |

## Standalone usage

```
cd Runner/suites/Multimedia/Graphics/KGSL_Device_UAPI_Concurrency
./run.sh
```

YAML parameters map to the options above with the same defaults; `THREADS: null` keeps the runtime detection. Needs `python3`;
no network or LAVA. Result: `KGSL_Device_UAPI_Concurrency.res`, evidence under `results/KGSL_Device_UAPI_Concurrency/run-*`.

SKIP: `/dev/kgsl-3d0` absent and no `msm_kgsl` module for the running
kernel (base image), `python3` missing, UAPI major < 3. With the module
installed but no device node the suite FAILs.
A bad option FAILs.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
