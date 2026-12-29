# ION_Legacy_Interface_Absence_Stability

## Purpose

Repeated absence checks with fd, process and memory health. PRD PR77290: the legacy ION allocator was replaced by the dma-buf
heaps (`/dev/dma_heap/*`); functional dma-buf heap behaviour is covered by
`Kernel/Baseport/DMA_BUF_Heap_Validation`.

## Image matrix

Base image (`meta-qcom-distro` base): the image ships no libion package and
the kernel has no `CONFIG_ION` (staging ION was removed upstream in v5.11), so
any hit is a FAIL. The overlay image adds no ION component either, so the same
check applies there.

## Parameters

- `ITERATIONS` (default 20): Passes
- `DURATION` (default 0): Seconds, overrides ITERATIONS when above 0
- `FULL_FIND` (default 0): 1 adds root find per pass

## Standalone usage

```sh
cd Runner/suites/System/ION_Legacy_Interface_Absence_Stability
./run.sh --help
./run.sh
```

The verdict is the same under LAVA: the YAML only maps its params to these
options. The result is written to `ION_Legacy_Interface_Absence_Stability.res`.

## Verdicts

- PASS: nothing ION related is found.
- FAIL: every libion file, `/dev/ion` node, `CONFIG_ION=y|m` line or mapping is
  listed on the console; an invalid option also FAILs.
- SKIP: only when neither the loader cache nor any standard library directory is
  readable (library suite).
