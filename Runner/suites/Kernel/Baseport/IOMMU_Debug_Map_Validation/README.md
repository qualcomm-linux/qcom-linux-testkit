# IOMMU_Debug_Map_Validation

Sequential map without unmap through the downstream iommu-debug test nodes until the IOVA space is exhausted or the limit is reached, ATOS iova to phys round trip of every region, rejection of the map past the end, unmap of everything in reverse, remap of the same set to prove no IOVA leaked, and no new SMMU errors. Base build.

Sanity and exhaustion case: the mapped set is checked region by region (first and last page through ATOS when the node exists), then the whole set is unmapped and mapped again. An overlapping double map is not driven: the page-table code warns on it, which would mask real faults.

## Standalone usage

Copy the tree to the target and run as root, no LAVA or network needed:

    cd Runner/suites/<area>/IOMMU_Debug_Map_Validation
    ./run.sh [--client NAME] [--iova-base HEX] [--map-limit N] [--small-count N] [--max-runtime S]

The verdict is printed and written to `IOMMU_Debug_Map_Validation.res`; evidence is under `results/IOMMU_Debug_Map_Validation/`.

## Parameters

- `--client` (YAML `CLIENT`, default auto): context-bank client under iommu/tests (default first non-KGSL client)
- `--iova-base` (YAML `IOVA_BASE`, default auto): first IOVA to try, else probed on the client
- `--map-limit` (YAML `MAP_LIMIT`, default 512): maximum sequential maps
- `--small-count` (YAML `SMALL_COUNT`, default 32): leading mixed-size (4K 64K 2M 20M) maps before 20M blocks
- `--max-runtime` (YAML `MAX_RUNTIME`, default 120): bound for the mapping loop in seconds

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
