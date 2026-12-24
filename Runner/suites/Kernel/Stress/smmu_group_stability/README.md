# smmu_group_stability

Stability validation of the IOMMU group sysfs ABI. The single-pass ABI
checks are in [smmu_group_abi](../../Baseport/smmu_group_abi).

## What is checked

- The reference is taken once two snapshots 3 s apart are identical and no
  remoteproc is crashed (or deleted, on kernels that report it), waiting at
  most 60 s. This avoids taking the reference while groups are still being
  created or removed. Devices that a remote processor creates later, such as
  FastRPC context banks probed when the DSP opens its channel, are adopted
  as described below. A wait that times out is a warning, or a FAIL when
  reference members were still being removed or changed in the last poll.
- `--iterations` iterations (default 200, capped by `--duration` seconds,
  default 600, when it is not 0). Each compares a full snapshot of every
  group member (group, type, `iommu_group` backlink, iommu unit and
  `reserved_regions`) with the reference, and reads every group's `type`
  and `reserved_regions` `--reads` times (default 50) in one reader
  process per attribute, each read with its own open, checking the value
  of every read. A member that binds after the reference, in a new or an
  existing group, is logged once with its device and the remote processor
  it belongs to, and adopted into the reference so that later changes to
  it are judged. A reference member whose group attributes or links
  change, or that disappears, is a divergence. A disappearing member below
  a remote processor is reported with that processor's state, so a crash
  or restart is visible.
- Kernel memory must not grow beyond the limits over the run: unreclaimable
  slab (SUnreclaim) 4096 kB and kernel-held memory 65536 kB. Allocated file
  handles, tasks, total slab and MemAvailable are system-wide counters that
  other activity moves, so they are logged as information and not judged.
- The IOMMU units and their drivers are unchanged after the run.
- No new SMMU/IOMMU kernel error and no new arm-smmu context or global fault
  is logged during the run.
- The read rate of each attribute is logged as a KPI line, not judged. The
  clock overhead of each timed batch is measured first and subtracted.

## Results

- PASS: every iteration saw the reference state and kernel memory did not
  grow. The snapshot PASS line counts the groups that appeared and the
  members adopted during the run.
- FAIL: a divergent snapshot or read (the first changed or removed member
  is named, every difference of that iteration is printed), a reference
  that did not settle with members still being removed or changed,
  kernel memory growth, changed IOMMU units, invalid options or new kernel errors.
- SKIP: no enabled DT IOMMU provider and no group member, or missing image
  tools.

Evidence, including resource snapshots every 50 iterations, is written to
`./results/smmu_group_stability/run-*`.

## Usage

```sh
./run.sh
./run.sh --iterations 1000 --duration 600 --reads 100
```

Read-only, any build. Run as root so the kernel log is readable.
