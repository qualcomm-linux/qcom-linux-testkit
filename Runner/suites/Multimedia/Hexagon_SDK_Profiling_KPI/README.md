# Hexagon_SDK_Profiling_KPI

KPI of the Hexagon SDK profiling example HLOS round-trip time (us): one warm-up and several samples per domain and PD, median/min/max table. Config 2/overlay build required; the SDK example tree comes from `--sdk-dir` or the CI-staged `--app-dir`, otherwise the suite SKIPs.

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
./run.sh --sdk-dir /path/to/hexagon-sdk-examples --samples 5 [--goal-us US]
```

Options map to the YAML params: --samples SAMPLES, --goal-us GOAL_US, plus --sdk-dir SDK_DIR,
--app-dir APP_FALLBACK_DIR, --example, --skel, --domain-name, --pd-mode, --timeout.
An empty DOMAIN_NAME runs every supported domain. `--help` prints the usage and exits 0.
Shared logic lives in Runner/utils/lib_hexagon_profiling.sh; see Hexagon_SDK_Profiling_Validation
for the payload contract of the example (flags and report rows).

SKIP: not root, no payload given through --sdk-dir or --app-dir, no runnable FastRPC domain, PD mode unsupported.
FAIL: example run failure or timeout, invalid measurement, missed supplied goal
(--goal-us must match [0-9]+(.[0-9]+)?), FastRPC/remoteproc kernel fault or crash/recovery
of the domain in its kernel log window (per domain, `results/<name>/*/kfaults_<domain>/`),
unreadable kernel log, option without a value.
A provided example that rejects its flags or prints no per-call rows does
not follow the payload contract and FAILs.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
