# smmu_group_concurrency

Concurrency validation of the IOMMU group sysfs ABI. The single-pass ABI
checks are in [smmu_group_abi](../../Baseport/smmu_group_abi).

## What is checked

- The reference is taken once two snapshots of every group member (group,
  type, `iommu_group` backlink, iommu unit and `reserved_regions`) 3 s apart
  are identical and no remoteproc is crashed (or deleted, on kernels that
  report it), waiting at most 60 s. This avoids taking the reference while
  groups are still being created or removed. Devices that a remote processor
  creates later, such as FastRPC context banks probed when the DSP opens its
  channel, are adopted as described below. A wait that times out is a
  warning, or a FAIL when reference members were still being removed or
  changed in the last poll. Missing group members with enabled DT IOMMU
  providers are a FAIL.
- `--workers` readers (default two per online CPU, at least 4) wait on one
  start barrier and are released together. Each takes `--rounds` snapshots
  while one busy loop runs on every online CPU (`--cpu-load 1`) and, with
  `--io-load 1`, a reader streams a block device whose controller is in an
  IOMMU group (UFS, SDHCI or NVMe), so the IOMMU maps and unmaps DMA buffers
  during the snapshots. `iflag=direct` is used when `dd` supports it. The
  candidates are tried in order and the first one whose probe read (one
  read in the loop's own form) succeeds is used. When `dd` rejects a direct
  read during the run, as rust-coreutils `dd` before 0.11.0 does on block
  devices with a strict DMA alignment (Launchpad bug 2125968), the reader
  repeats it buffered and continues buffered, and the PASS line names the
  switch; the load FAILs only when a buffered read fails too. `dd`'s error
  output is kept in `results/smmu_group_concurrency/dma-load.err` and its
  last lines are printed in that FAIL.
- Every snapshot must equal the reference, the readers must overlap in time
  and finish within `--timeout`, and the state must be unchanged afterwards.
  A member that binds after the reference, in a new or an existing group,
  is logged once with its device and the remote processor it belongs to,
  and adopted into each reader's reference so that later changes to it are
  judged. A reference member whose group attributes or links change, or
  that disappears, is a divergence, reported with the state of the remote
  processor it belongs to.
- The DMA reader must still be running when the readers finish and must have
  read at least 8 MiB from the device during the reader window, not counting
  its probe read. The floor is 4 MiB when the window is shorter than 1 s.
  It is fixed, not scaled by `--rounds`, so a very low `--rounds` on a slow
  device can fail it. The amount and rate are logged.
- No new SMMU/IOMMU kernel error and no new arm-smmu context or global fault
  is logged during the run. Errors logged before the run are not judged.

## Results

- PASS: all readers saw the reference state while running together. The
  reader PASS line counts the groups that appeared and the members adopted
  during the run.
- FAIL: a divergent or incomplete snapshot (the first changed or removed
  member is named, every difference is printed), a reference that did not
  settle with members still being removed or changed,
  readers that did not overlap or timed out, a DMA reader that stopped or
  read less than the floor, probe reads failing on every candidate, invalid
  options or new kernel errors.
- SKIP: no enabled DT IOMMU provider and no group member, or missing image
  tools. Without an IOMMU-attached block device, or without `dd`, the readers
  run without the DMA load, which is logged.

Evidence is written to `./results/smmu_group_concurrency/run-*`.

## Usage

```sh
./run.sh
./run.sh --workers 16 --rounds 50 --cpu-load 1 --io-load 0
```

Read-only, any build. Run as root so the block device and kernel log are
readable.
