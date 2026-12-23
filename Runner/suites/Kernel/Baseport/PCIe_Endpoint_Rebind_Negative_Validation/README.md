# PCIe_Endpoint_Rebind_Negative_Validation
Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Level: functional (negative/boundary). Build: base image (no debug build needed). Disruptive to the tested endpoint only (a Wi-Fi or Ethernet link on it drops), not a reset.

## Overview

Writes values the PCI core must reject or ignore and asserts the write result and that the endpoint identity, driver and link are unchanged afterwards.

The root file system block device, the default-route network device and bridges are never touched. Storage endpoints are skipped when the root device cannot be traced to a block device, unless `--allow-storage 1`. Cleanup always rescans the bus and rebinds drivers left unbound.

## Parameters

| YAML param | Option | Default | Meaning |
|---|---|---|---|
| TIMEOUT | --timeout | 20 | unused wait ceiling kept for runner symmetry |
| BDFS | --bdfs | unset | endpoints to test, default every safe one |
| EXCLUDE | --exclude | unset | endpoints never touched |
| ALLOW_STORAGE | --allow-storage | 0 | 1 also tests storage endpoints when the root device cannot be traced |

## Result and SKIP conditions

- PASS: every cycle restored the endpoint and the kernel log is clean.
- FAIL: endpoint not re-enumerated, identity, driver or link changed for the worse, a write was handled wrongly, new AER, SMMU fault or oops lines, or a bad option.
- SKIP: no PCI bus, not root, no endpoint that is safe to unbind, or a method the driver does not offer (no bound driver or no unbind attribute). A kernel log that cannot be read skips only the kernel log check.

Evidence is written to `results/PCIe_Endpoint_Rebind_Negative_Validation/` (PCI tree, baselines, per-cycle tables, kernel log lines) and every step prints to the console.

## Standalone usage

Run as root on the target, without LAVA or network:

```
cd Runner/suites/Kernel/Baseport/PCIe_Endpoint_Rebind_Negative_Validation
./run.sh --bdfs "0000:01:00.0"
cat PCIe_Endpoint_Rebind_Negative_Validation.res
```

The YAML params map to the options above with the same defaults.
