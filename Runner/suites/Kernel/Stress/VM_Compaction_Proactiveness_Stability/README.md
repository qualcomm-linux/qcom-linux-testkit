# VM_Compaction_Proactiveness_Stability

Repeated `vm.compaction_proactiveness` transitions (0, 100, 20) with readback
each step, kcompactd thread identity each round, fd count and a
compaction-filtered kernel log scan. Base image.

## Standalone usage

```
./run.sh [--iterations N]
```

`--iterations` maps to the `ITERATIONS` YAML param (default 30). Run as root.
The original value is restored on exit.

SKIP: sysctl absent or not writable. FAIL: first failing iteration is reported.
