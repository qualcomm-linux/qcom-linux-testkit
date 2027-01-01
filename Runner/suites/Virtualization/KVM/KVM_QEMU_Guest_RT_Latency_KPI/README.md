# KVM_QEMU_Guest_RT_Latency_KPI

Real-time latency of a `PREEMPT_RT` guest under QEMU/KVM.

1. Launches the guest kernel (`--guest-kernel`, default the host kernel). The
   guest is the boot-mode guest of the Validation suite, with the host
   `cyclictest` and its loader and libraries added to the initramfs at the
   paths the host loader resolves.
2. Reads `uname -v` from the guest shell. A guest that is not `PREEMPT_RT`
   SKIPs with that string; a real-time KPI is never measured on a non-RT guest.
3. In the same guest, runs `cyclictest -q -m -p 80 -i 1000 -t <vCPUs> -a -D <GUEST_SECONDS>`
   `WARMUP` times unmeasured (default 1), then `SAMPLES` times (default 5, at
   least 3).
4. Prints every thread summary line and the worst thread `Max` of each run.
5. Reports `[KPI] kvm_rt_guest_cyclictest_max_us` with the min, median and max
   over the samples, also in `results/.../kpi_summary.tsv`.

`MAX_LATENCY_US` is an optional goal for the worst sample (0 = none): no
latency target is published for these platforms.

SKIP, checked in this order (the first that applies is the reason):
- no `qemu-system-aarch64`, or no virtio console device in it;
- no guest kernel found, or no busybox;
- `/dev/kvm` missing (the board boots without EL2: `kvm [1]: HYP mode not available`);
- a host-kernel guest whose config lacks a needed symbol;
- no cyclictest (rt-tests not installed, see Image applicability);
- the guest `uname -v` is not `PREEMPT_RT`.

FAIL:
- an explicit `--guest-kernel`, `--busybox` or `--cyclictest` path that is not usable;
- `/dev/kvm` missing on a boot whose kernel should provide KVM, or present but
  not a usable character device;
- the guest does not reach userspace;
- cyclictest exits non-zero, or prints other than one summary line per thread;
- a goal is exceeded;
- a host KVM fault;
- an unclean power off.

## Image applicability

| Image | cyclictest (rt-tests) | Guest | Expected |
|---|---|---|---|
| Yocto RT (`qcom-distro_linux-qcom-rt-6.18`) | shipped | host `PREEMPT_RT` kernel | PASS (SKIP only without `/dev/kvm`) |
| Yocto base, overlay, debug, catchall | not shipped | - | SKIP: rt-tests is installed only with the linux-qcom-rt kernel (a board without `/dev/kvm` gives that reason first) |
| Debian, Ubuntu, CentOS | - | - | SKIP: no qemu |

`recipes-products/images/qcom-minimal-image.bb` (meta-qcom-distro 330e65ed,
lines 28-30) adds `rt-tests` to `CORE_IMAGE_EXTRA_INSTALL` only when
`PREFERRED_PROVIDER_virtual/kernel` is `linux-qcom-rt` or
`linux-qcom-next-rt`.

A default image can run the KPI with both of these:
- `--cyclictest` (an aarch64 cyclictest);
- `--guest-kernel` (a linux-qcom-rt Image or UKI).

The lab does not stage either today.

```
./run.sh [--guest-kernel FILE] [--cyclictest FILE] [--samples N] [--warmup N]
         [--guest-seconds S] [--vcpus N|max] [--mem MiB] [--max-latency-us N]
         [--busybox FILE] [--guest-timeout S] [--outdir DIR] [--allow-tcg]
```

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
