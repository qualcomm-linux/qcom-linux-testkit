# Hexagon_SDK_Profiling_Stability

Sustained repetition of the Hexagon SDK profiling example (default, powerboost, uncached) per domain and PD, checking every iteration and file-descriptor/SUnreclaim slab health. Config 2/overlay build required; the SDK example tree comes from `--sdk-dir` or the CI-staged `--app-dir`, otherwise the suite SKIPs.

## Payload

No image ships the Hexagon SDK examples. The suite uses `--sdk-dir DIR` (YAML
`SDK_DIR`, an example tree you pushed to the target), else `--app-dir DIR` (YAML
`APP_FALLBACK_DIR`, the top directory of the `hexagon-sdk-examples.tar.gz` payload
the CI controller staged). Nothing is downloaded on the target. Layout:
`profiling/profiling`, `profiling/libprofiling.so` and `profiling/libprofiling_skel.so`,
or `profiling/hexagon_v<NN>/libprofiling_skel.so` per Hexagon architecture. The
directory matching the architecture each DSP runs (read from the ELF header of its
firmware, else of its FastRPC shell) is put first on `DSP_LIBRARY_PATH` and
`ADSP_LIBRARY_PATH`, and the example directory on `LD_LIBRARY_PATH`, for that
domain's runs only. No payload: SKIP naming both options. A given path without the
example, or a payload without a skeleton for any runnable domain: FAIL.

## Standalone usage

```
./run.sh --sdk-dir /path/to/hexagon-sdk-examples --iterations 20
```

Options map to the YAML params: --iterations ITERATIONS, --max-mem-drop-kb MAX_MEM_DROP_KB, plus --sdk-dir SDK_DIR,
--app-dir APP_FALLBACK_DIR, --example, --skel, --domain-name, --pd-mode, --timeout.
An empty DOMAIN_NAME runs every supported domain. `--help` prints the usage and exits 0.
Shared logic lives in Runner/utils/lib_hexagon_profiling.sh; see Hexagon_SDK_Profiling_Validation
for the payload contract of the example (flags and report rows).

SKIP: not root, no payload given through --sdk-dir or --app-dir, no runnable FastRPC domain, PD mode unsupported.
FAIL: run failure, unparsable report, FastRPC fds still held by the example's own processes after the runs, a change in the FastRPC daemon count or daemon fd/thread growth beyond 2 over their usage after the first iteration, or SUnreclaim slab growth above --max-mem-drop-kb (default 64 MB, an operator bound, values printed), invalid
measurement or missed supplied goal (KPI), FastRPC/remoteproc kernel fault or crash/recovery
of the domain in its kernel log window (per domain, `results/<name>/*/kfaults_<domain>/`),
unreadable kernel log, option without a value.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
