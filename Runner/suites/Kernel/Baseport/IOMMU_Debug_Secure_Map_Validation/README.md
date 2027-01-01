# IOMMU_Debug_Secure_Map_Validation

Secure context-bank map and unmap of 2M, 512K and 1.5M regions through the iommu-debug secure_attach node, coexistence and out-of-order unmap, repeat cycles to expose leaked mappings, and no new SMMU errors. Base build.

The secure client is attached through `secure_attach`; the suite SKIPs naming the node when no client has it.

## Standalone usage

Copy the tree to the target and run as root, no LAVA or network needed:

    cd Runner/suites/<area>/IOMMU_Debug_Secure_Map_Validation
    ./run.sh [--client NAME] [--iova-base HEX] [--cycles N]

The verdict is printed and written to `IOMMU_Debug_Secure_Map_Validation.res`; evidence is under `results/IOMMU_Debug_Secure_Map_Validation/`.

## Parameters

- `--client` (YAML `CLIENT`, default auto): client with a secure_attach node (default first such client)
- `--iova-base` (YAML `IOVA_BASE`, default auto): first IOVA to try, else probed on the client
- `--cycles` (YAML `CYCLES`, default 20): repeat cycles of the three sizes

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
