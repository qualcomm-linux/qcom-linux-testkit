# PCIe_Endpoint_Rebind_Latency_KPI
Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Level: kpi. Build: base image (no debug build needed). Disruptive to the tested endpoint only (a Wi-Fi or Ethernet link on it drops), not a reset.

## Overview

Workload: remove + rescan and driver unbind/bind of the endpoint with the board idle. Latency is polled every 100 ms, so the resolution is 100 ms. Samples run in rounds, each round taking every endpoint through one cycle. Without goals the suite is PASS when the measurement completed with verified data. When the time budget stops it early the suite is FAIL and names the number of samples taken; the statistics of those samples are still reported.

The root file system block device, the default-route network device and bridges are never touched. Storage endpoints are skipped when the root device cannot be traced to a block device, unless `--allow-storage 1`. Cleanup always rescans the bus and rebinds drivers left unbound.

## Parameters

| YAML param | Option | Default | Meaning |
|---|---|---|---|
| SAMPLES | --samples | 10 | measured samples per endpoint |
| WARMUP | --warmup | 1 | discarded warm-up cycles |
| TIMEOUT | --timeout | 20 | seconds per step |
| TIME_BUDGET | --time-budget | 840 | seconds of run time; a sample round that could end later is not started and the cut measurement is FAIL with the samples taken |
| MAX_REENUM_MS | --max-reenum-ms | unset | optional median re-enumeration goal in ms |
| MAX_REBIND_MS | --max-rebind-ms | unset | optional median rebind goal in ms |
| BDFS | --bdfs | unset | endpoints to test, default every safe one |
| EXCLUDE | --exclude | unset | endpoints never touched |
| ALLOW_STORAGE | --allow-storage | 0 | 1 also tests storage endpoints when the root device cannot be traced |

## Result and SKIP conditions

- PASS: every cycle restored the endpoint and the kernel log is clean.
- FAIL: endpoint not re-enumerated, identity, driver or link changed for the worse, a write was handled wrongly, new AER, SMMU fault or oops lines, or a bad option.
- SKIP: no PCI bus, not root, no endpoint that is safe to unbind, or a method the driver does not offer (no bound driver or no unbind attribute). A kernel log that cannot be read skips only the kernel log check.

Evidence is written to `results/PCIe_Endpoint_Rebind_Latency_KPI/` (PCI tree, baselines, per-cycle tables, kernel log lines) and every step prints to the console.

## Standalone usage

Run as root on the target, without LAVA or network:

```
cd Runner/suites/Kernel/Baseport/PCIe_Endpoint_Rebind_Latency_KPI
./run.sh --bdfs "0000:01:00.0"
cat PCIe_Endpoint_Rebind_Latency_KPI.res
```

The YAML params map to the options above with the same defaults.
