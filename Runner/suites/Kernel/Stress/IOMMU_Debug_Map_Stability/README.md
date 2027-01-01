# IOMMU_Debug_Map_Stability

Repeated attach, map of 4K/64K/2M/20M with ATOS verify, unmap and detach on one iommu-debug client, asserting every iteration, descriptor count and kernel log, with MemAvailable and Slab printed as evidence. Base build.

MemAvailable is system-wide and only printed. Slab growth after a 3-iteration warm-up is judged against `--slab-growth-kb` (a system-wide counter, so the limit is generous and a FAIL prints both values).

## Standalone usage

Copy the tree to the target and run as root, no LAVA or network needed:

    cd Runner/suites/<area>/IOMMU_Debug_Map_Stability
    ./run.sh [--client NAME] [--iterations N] [--duration S] [--slab-growth-kb KB] [--iova-base HEX]

The verdict is printed and written to `IOMMU_Debug_Map_Stability.res`; evidence is under `results/IOMMU_Debug_Map_Stability/`.

## Parameters

- `--client` (YAML `CLIENT`, default auto): client under iommu/tests (default first non-KGSL client)
- `--iterations` (YAML `ITERATIONS`, default 100): attach/map/unmap/detach iterations
- `--slab-growth-kb` (YAML `SLAB_GROWTH_KB`, default 8192): Slab growth allowed after 3 warm-up iterations (judged from 10 iterations after warm-up); the debug build's kmemleak is not read
- `--duration` (YAML `DURATION`, default 0): stop early after this many seconds, 0 = iterations only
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
