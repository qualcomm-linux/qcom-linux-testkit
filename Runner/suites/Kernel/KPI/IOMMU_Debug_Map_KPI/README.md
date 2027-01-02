# IOMMU_Debug_Map_KPI

Map and unmap latency per 4K, 64K and 2M region through the iommu-debug test nodes (debugfs write round trip), warm-up, several samples, min/median/max table under results, optional goals. Base build.

No goal is built in: a goal is only enforced when supplied. The figure includes the debugfs write and the IOMMU map, it is a regression KPI and not the raw page-table cost.

## Standalone usage

Copy the tree to the target and run as root, no LAVA or network needed:

    cd Runner/suites/<area>/IOMMU_Debug_Map_KPI
    ./run.sh [--client NAME] [--count N] [--samples N] [--warmup N] [--max-map-us US] [--max-unmap-us US] [--iova-base HEX]

The verdict is printed and written to `IOMMU_Debug_Map_KPI.res`; evidence is under `results/IOMMU_Debug_Map_KPI/`.

## Parameters

- `--client` (YAML `CLIENT`, default auto): client under iommu/tests (default first non-KGSL client)
- `--count` (YAML `COUNT`, default 128): regions mapped then unmapped per sample
- `--samples` (YAML `SAMPLES`, default 7): timed samples per size
- `--warmup` (YAML `WARMUP`, default 2): discarded warm-up samples per size
- `--max-map-us` (YAML `MAX_MAP_US`, default auto): optional goal for the median map latency per region
- `--max-unmap-us` (YAML `MAX_UNMAP_US`, default auto): optional goal for the median unmap latency per region
- `--iova-base` (YAML `IOVA_BASE`, default auto): first IOVA to try, else probed

## Interface and SKIP conditions

The suite drives `<debugfs>/iommu/tests/<client>/` nodes of the downstream
iommu-debug driver: `attach` or `secure_attach`, `map` (`iova,phys,size,prot`),
`unmap` (`iova,size`) and, when present, `atos` for the iova to phys round trip.
These nodes are a downstream iommu-debug interface carried by downstream qcom kernels and not verified in the plain qcom-next or qcom-6.18.y recipe builds. Build requirement: a kernel image that carries the nodes, otherwise every suite here SKIPs (open gap until the driver lands in a CI image). The suite SKIPs, naming the
missing node, when `iommu/tests` or the client it needs is absent, and the
suite turns on by itself when a kernel carries them. The IOVA base is probed on
the attached client and the physical source is a System RAM range from
`/proc/iomem`, nothing is hardcoded per board. Mappings are never accessed by a
device. A refused map, unmap, attach or detach, an ATOS mismatch or a new
IOMMU/SMMU kernel error FAILs.

## Image matrix

| Image | Ships the nodes | Expected |
| --- | --- | --- |
| Yocto base, overlay, debug | only with the downstream iommu-debug driver | PASS where present, else SKIP naming the node |
| Debian, Ubuntu, CentOS | no, not validated: native runs paused | SKIP |
