# VM_Compaction_Proactiveness_Concurrency

Several writers retune `vm.compaction_proactiveness` at once. Each readback
must be one of the values some worker wrote (the sysctl is a single int with
last-writer-wins semantics), every write must be accepted, kcompactd must
survive and the compaction-filtered kernel log must stay clean. Base image.

## Standalone usage

```
./run.sh [--workers N] [--rounds N]
```

`--workers` maps to `WORKERS` (default 4), `--rounds` to `ROUNDS` (default 200).
Run as root. The original value is restored on exit.

SKIP: sysctl absent or not writable. FAIL: the first bad operations are printed.
