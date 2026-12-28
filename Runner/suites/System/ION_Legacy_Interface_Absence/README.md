# ION_Legacy_Interface_Absence

## Purpose

No libion.so* in ldconfig, standard lib dirs or the root file system. PRD PR77290: the legacy ION allocator was replaced by the dma-buf
heaps (`/dev/dma_heap/*`); functional dma-buf heap behaviour is covered by
`Kernel/Baseport/DMA_BUF_Heap_Validation`.

## Image matrix

Base image (`meta-qcom-distro` base): the image ships no libion package and
the kernel has no `CONFIG_ION` (staging ION was removed upstream in v5.11), so
any hit is a FAIL. The overlay image adds no ION component either, so the same
check applies there.

## Parameters

- `FULL_FIND` (default 1): 1 also finds over the whole root file system
- `FIND_TIMEOUT` (default 120): Seconds bound for the root find

## Standalone usage

```sh
cd Runner/suites/System/ION_Legacy_Interface_Absence
./run.sh --help
./run.sh
```

The verdict is the same under LAVA: the YAML only maps its params to these
options. The result is written to `ION_Legacy_Interface_Absence.res`.

## Verdicts

- PASS: nothing ION related is found.
- FAIL: every libion file, `/dev/ion` node, `CONFIG_ION=y|m` line or mapping is
  listed on the console; an invalid option also FAILs.
- SKIP: only when neither the loader cache nor any standard library directory is
  readable (library suite).
