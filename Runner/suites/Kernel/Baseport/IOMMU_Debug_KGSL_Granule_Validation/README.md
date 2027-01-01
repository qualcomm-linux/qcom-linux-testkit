# IOMMU_Debug_KGSL_Granule_Validation

Mixed-granule maps (2M block, 2M-4K plus 4K, 4K plus 2M-4K, 64K plus 2M-64K, 512 pages to one block and back) on the KGSL context bank through the iommu-debug test nodes, each verified by ATOS, unmapped and checked for new SMMU errors. Config 2/overlay image (KGSL is shipped by kgsl-dlkm in the overlay image only).

Each case uses its own 2 MiB window, so one failed case cannot corrupt the next. SKIP names the clients that were found when none is the KGSL context bank.

## Standalone usage

Copy the tree to the target and run as root, no LAVA or network needed:

    cd Runner/suites/<area>/IOMMU_Debug_KGSL_Granule_Validation
    ./run.sh [--client NAME] [--iova-base HEX]

The verdict is printed and written to `IOMMU_Debug_KGSL_Granule_Validation.res`; evidence is under `results/IOMMU_Debug_KGSL_Granule_Validation/`.

## Parameters

- `--client` (YAML `CLIENT`, default auto): KGSL client under iommu/tests (default first client named kgsl, adreno or gfx)
- `--iova-base` (YAML `IOVA_BASE`, default auto): first IOVA to try, else probed on the client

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
