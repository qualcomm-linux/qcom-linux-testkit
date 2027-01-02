# smmu_group_abi

Functional validation of the IOMMU group sysfs ABI (`/sys/kernel/iommu_groups`,
`drivers/iommu/iommu.c`) against the enabled DT IOMMU providers. DT DMA
context attachment is covered by [smmu](../smmu) and driver binding by
[iommu](../iommu). The parallel and repeated forms of these reads are
[smmu_group_concurrency](../../Concurrency/smmu_group_concurrency) and
[smmu_group_stability](../../Stress/smmu_group_stability).

## What is checked

- The groups are walked once two snapshots 3 s apart are identical and no
  remoteproc is crashed (or deleted, on kernels that report it), waiting at
  most 60 s, so the walk does not start while groups are still being added
  or removed. A wait that times out is a warning and the current state is
  validated.
- Enabled DT nodes with `#iommu-cells` (every IOMMU provider binding) are
  listed. With such providers, missing groups are a FAIL, not a SKIP.
- Every group has members, each member resolves and its `iommu_group` link
  points back at the group. Every bus device with an `iommu_group` link is
  listed by that group, and no device is in two groups.
- Each group's `type` is readable and one of `DMA`, `DMA-FQ`, `identity`,
  `blocked` or `unmanaged`. `unknown` (no default domain) fails for groups
  whose members have an IOMMU driver.
- Each member has the `iommu` link to its `/sys/class/iommu` unit, the unit
  links back through `devices/<name>`, and the unit's IOMMU device has a
  bound driver.
- `reserved_regions` is readable and every line has the kernel format
  `0x%016llx 0x%016llx <type>`, with start not above end, ascending starts,
  a known type and no overlap within a type. Groups behind `arm-smmu` or
  `arm-smmu-v3` must reserve the software MSI window `0x8000000-0x80fffff`.
- The kernel log since boot has no SMMU/IOMMU error and no arm-smmu context
  or global fault (`Blocked unknown Stream ID`, `Unexpected global fault`),
  TLB sync timeout or arm-smmu-v3 event.

## Results

- PASS: every check above holds.
- FAIL: any inconsistency, or enabled DT IOMMU providers without groups or
  bound IOMMU units.
- SKIP: no enabled DT IOMMU provider and no IOMMU group, or missing image
  tools. The kernel log check alone is SKIP when the log is unreadable.

Evidence, including every group's raw `reserved_regions`, is written to
`./results/smmu_group_abi/run-*`.

## Usage

```sh
./run.sh
```

Read-only, any build. Yocto, Debian, Ubuntu and CentOS use image-provided
tools. Run as root so the kernel log is readable.
