# Module_Signature_Reject_KPI

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Level: KPI. Build: image base (no overlay or debug config needed). Requires root, python3 and an installed, unloaded, dependency-free module under /lib/modules/$(uname -r).

## Standalone usage

```sh
cd Runner/suites/Kernel/KPI/Module_Signature_Reject_KPI
./run.sh --samples 15
cat Module_Signature_Reject_KPI.res
```

The YAML parameters map one to one to the options below, with the same defaults. No LAVA, network or controller is needed.

## Parameters

- `--samples` (`SAMPLES`), default `15`
- `--warmup` (`WARMUP`), default `3`
- `--max-reject-us` (`MAX_REJECT_US`), default `auto/none`

## Behaviour

Workload: finit_module on a damaged copy of one signed module, rejected in the signature check before ELF parsing. Variants: `tamper` (full PKCS#7 digest check), `badlen` (early reject) and, when enforcement is on, `strip`. Every sample, including warm-up, must be rejected with the expected errno or the run FAILs as an invalid measurement. Median, min and max (microseconds) are printed and written to `results/Module_Signature_Reject_KPI/run-*/reject_latency.csv`. `--max-reject-us` is an optional goal, never defaulted. SKIP when the candidate module is unsigned.
