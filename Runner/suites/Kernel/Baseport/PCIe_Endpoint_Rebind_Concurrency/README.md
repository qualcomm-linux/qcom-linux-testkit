# PCIe_Endpoint_Rebind_Concurrency
Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Level: concurrency. Build: base image (no debug build needed). Disruptive to the tested endpoint only (a Wi-Fi or Ethernet link on it drops), not a reset.

## Overview

Starts all workers together, waits for every PID, and checks each worker's exit record. Rescan serializes in the PCI core, so all writes must succeed while bound devices are not disturbed.

The block devices behind the root file system, every other mounted file system and active swap, the network device that reaches the server of an NFS or CIFS mount (every network endpoint when that server's interface cannot be resolved), the network devices behind every IPv4 and IPv6 default route (followed through bridges, bonds and VLANs) and bridges are never touched, even when `--bdfs` names them; each protected function is printed as `protect: <bdf> carries <reason>`. Every wireless radio (PCI class 0x0280) except the safe list (ath11k QCNFA765, 17cb:1103) is skipped unless named with `--bdfs`, whether or not a driver is bound (ath12k 17cb:1107, 17cb:110e, QCN9274 17cb:1109 and later ids): after remove and rescan the WCN785x failed to restart on glymur-crd and hamoa-iot-evk and the kernel crashed or hung. The ath11k radio is exercised like any endpoint (run on iq-8275-evk, iq-9075-evk, qcs8300-ride-sx and qcs9100-ride-sx); the hold-back reason is printed on the console. Storage endpoints are skipped when the root device cannot be traced to a block device, unless `--allow-storage 1`. On a board whose only endpoint is an ath12k radio every suite ends SKIP "no PCIe endpoint that is safe to unbind" unless `--bdfs` names it (deliberate: see the crash above). Only AER lines naming a touched function or its upstream port count as faults; SMMU/IOMMU faults are checked system-wide and oops blocks count when they name a PCI module or a touched driver or function. The kernel log scan prints its parameters, each collected line with the rule that counted it or treated it as benign, and a collected/benign/counted summary; a FAIL names the first counted line. A failed cleanup restore makes the result FAIL. Cleanup always rescans the bus and rebinds drivers left unbound.

## Parameters

| YAML param | Option | Default | Meaning |
|---|---|---|---|
| WORKERS | --workers | auto | rescan writers; auto is one per online CPU (nproc), an explicit value is limited to nproc, at least 2 |
| ROUNDS | --rounds | 10 | operations per worker |
| LOAD | --load | 1 | 0 or 1; 1 starts a CPU busy loop per core |
| TIMEOUT | --timeout | 20 | seconds per step |
| BDFS | --bdfs | unset | endpoints to test, default every safe one |
| EXCLUDE | --exclude | unset | endpoints never touched |
| ALLOW_STORAGE | --allow-storage | 0 | 1 also tests storage endpoints when the root device cannot be traced |

## Result and SKIP conditions

- PASS: every cycle restored the endpoint and the kernel log is clean.
- FAIL: endpoint not re-enumerated, identity, driver or link changed for the worse, a write was handled wrongly, new AER, SMMU fault or oops lines, or a bad option.
- SKIP: no PCI bus, not root, no endpoint that is safe to unbind, or a method the driver does not offer (no bound driver or no unbind attribute). A kernel log that cannot be read skips only the kernel log check.

Evidence is written to `results/PCIe_Endpoint_Rebind_Concurrency/` (PCI tree, baselines, per-cycle tables, kernel log lines) and every step prints to the console.

## Standalone usage

Run as root on the target, without LAVA or network:

```
cd Runner/suites/Kernel/Baseport/PCIe_Endpoint_Rebind_Concurrency
./run.sh --bdfs "0000:01:00.0"
cat PCIe_Endpoint_Rebind_Concurrency.res
```

The YAML params map to the options above with the same defaults.
