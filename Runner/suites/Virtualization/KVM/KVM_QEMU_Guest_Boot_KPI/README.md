# KVM_QEMU_Guest_Boot_KPI

Base and overlay images (both ship qemu through packagegroup-qcom-virtualization;
applicability as in KVM_QEMU_Guest_Boot_Validation): guest boot time KPI
(PRD PR63162). The wrapper runs KVM_QEMU_Guest_Boot_Validation `--warmup`
times unmeasured, then `--samples` times, each with one `--vcpus` count, and
reports over the samples:

| Metric | Source | Clock |
|---|---|---|
| `kvm_guest_ready_ms` median / min / max | QEMU start to the `TK_READY` line on the guest virtio console | host monotonic (`/proc/uptime`, 10 ms), console polled every 0.1 s (1 s when `sleep` takes no fraction; the poll is printed per boot) |
| `kvm_guest_uptime_at_ready_s` median / min / max | the `uptime=` field of the ready line | guest kernel clock |

Every boot must pass all functional checks of the validation suite (vCPUs
online, command over the virtio console, power off with QEMU exit 0), or its
time is no measurement and the KPI FAILs naming that boot. `--max-ready-ms`
is an optional goal for the median (0 = none, the default: no goal is
published for this platform). The default run is a measurement only: it
PASSes when every boot passes its functional checks and reports the values,
and only a nonzero `--max-ready-ms` turns the median into a verdict.
SKIP: the first boot SKIPs (no QEMU, guest kernel or busybox, or no `/dev/kvm`
because the boot has no EL2 or KVM is disabled, or because the kernel log no
longer reaches the boot start and no journal boot log is readable, so KVM
availability could not be established; the reason is repeated). A
KVM-enabled kernel without `/dev/kvm` FAILs the first boot and so the KPI.
A later SKIP after a passing boot is a FAIL. Each boot is
streamed to the console tagged `[bootN]`; on FAIL the host kernel log since
the start is printed. Values are kept in `results/KVM_QEMU_Guest_Boot_KPI`
(`ready_ms.txt`, `guest_uptime_s.txt`, `kpi_summary.tsv`).

## Standalone usage

```
./run.sh [--samples 5] [--warmup 1] [--vcpus 2|max] [--max-ready-ms 0]
         [--mem 512] [--guest-timeout 120] [--kernel FILE] [--busybox FILE]
         [--allow-tcg]
```

The LAVA YAML params carry the same names and defaults (`SAMPLES`, `WARMUP`,
`VCPUS`, `MAX_READY_MS`, `MEM`, `GUEST_TIMEOUT`).

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
