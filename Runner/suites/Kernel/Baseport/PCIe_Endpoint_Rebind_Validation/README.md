# PCIe_Endpoint_Rebind_Validation
Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Level: functional. Build: base image (no debug build needed). Disruptive to the tested endpoint only (a Wi-Fi or Ethernet link on it drops), not a reset.

## Overview

Runs `CYCLES` driver unbind/bind cycles and `CYCLES` remove + rescan cycles on each safe endpoint, then a plain rescan. Each cycle must restore the same BDF, vendor:device and class, bind the same driver again and not lower the link speed or width. The PCI function set must be identical at the end. The qcom PCIe controller drivers are only inspected: `unbind` is reported as offered or unsupported (upstream pcie-qcom suppresses bind attributes) and never exercised.

The root file system block device, the default-route network device and bridges are never touched. Storage endpoints are skipped when the root device cannot be traced to a block device, unless `--allow-storage 1`. Cleanup always rescans the bus and rebinds drivers left unbound.

## Parameters

| YAML param | Option | Default | Meaning |
|---|---|---|---|
| CYCLES | --cycles | 3 | number of cycles per endpoint and method |
| TIMEOUT | --timeout | 20 | seconds to wait for remove, re-enumeration and settle |
| BDFS | --bdfs | unset | endpoints to test, default every safe one |
| EXCLUDE | --exclude | unset | endpoints never touched |
| ALLOW_STORAGE | --allow-storage | 0 | 1 also tests storage endpoints when the root device cannot be traced |

## Result and SKIP conditions

- PASS: every cycle restored the endpoint and the kernel log is clean.
- FAIL: endpoint not re-enumerated, identity, driver or link changed for the worse, a write was handled wrongly, new AER, SMMU fault or oops lines, or a bad option.
- SKIP: no PCI bus, not root, no endpoint that is safe to unbind, or a method the driver does not offer (no bound driver or no unbind attribute). A kernel log that cannot be read skips only the kernel log check.

Evidence is written to `results/PCIe_Endpoint_Rebind_Validation/` (PCI tree, baselines, per-cycle tables, kernel log lines) and every step prints to the console.

## Standalone usage

Run as root on the target, without LAVA or network:

```
cd Runner/suites/Kernel/Baseport/PCIe_Endpoint_Rebind_Validation
./run.sh --bdfs "0000:01:00.0"
cat PCIe_Endpoint_Rebind_Validation.res
```

The YAML params map to the options above with the same defaults.
