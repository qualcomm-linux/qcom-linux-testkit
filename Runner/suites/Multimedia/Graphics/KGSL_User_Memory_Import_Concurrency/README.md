# KGSL_User_Memory_Import_Concurrency

Concurrency: threads released together by a start barrier import, query and free the same host range, each through its own KGSL fd; per-worker correctness, overlapping windows and unchanged host data are asserted. Config 2/overlay build required (KGSL owns the GPU, `/dev/kgsl-3d0`).
Uses the bundled `Runner/utils/kgsl_uapi_client.py` (case `concurrent`), PRD PR26260.

## Standalone usage

```
cd Runner/suites/Multimedia/Graphics/KGSL_User_Memory_Import_Concurrency
./run.sh [--workers auto|N] [--timeout N]
```

| Option | Default | Purpose |
| --- | --- | --- |
| `--workers` | `auto` | Overlapping importer threads; `auto` uses one per online CPU (at least 2), printed with its source |
| `--timeout` | `60` | seconds allowed for the client run |

The YAML params `WORKERS` and `TIMEOUT` map to the options. The result is
`KGSL_User_Memory_Import_Concurrency.res`; logs are under `results/KGSL_User_Memory_Import_Concurrency/run-*`. A final check scans the kernel log
window with `gpu_kernel_fault_scan`, which prints each counted kernel line
with its rule, and fails on KGSL/GPU fault lines, naming the first one.

SKIP: `/dev/kgsl-3d0` absent (base image, msm DRM owns the GPU), `python3`
missing, or the import ioctl unsupported (ENOTTY). A present but misbehaving
driver FAILs.
