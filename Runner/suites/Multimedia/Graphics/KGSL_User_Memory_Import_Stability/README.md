# KGSL_User_Memory_Import_Stability

Stability: repeated KGSL GPUOBJ_IMPORT/INFO/FREE of a host range, asserting each iteration plus per-process counters, fd and thread count MemAvailable and SUnreclaim at baseline. Each iteration imports a fresh 1 MiB anonymous range and unmaps it, so a leaked page pin shows as a MemAvailable drop (bound half of the full leak, because a leaked pin keeps every page of the range while system-wide background noise measured 14.5-23.8 MB per 200 iterations on three boards) and SUnreclaim growth (bound 2 MiB), both printed on PASS and FAIL. Config 2/overlay build required (KGSL owns the GPU, `/dev/kgsl-3d0`).
Uses the bundled `Runner/utils/kgsl_uapi_client.py` (case `stability`), PRD PR26260.

## Standalone usage

```
cd Runner/suites/Multimedia/Graphics/KGSL_User_Memory_Import_Stability
./run.sh [--iterations 200] [--timeout N]
```

| Option | Default | Purpose |
| --- | --- | --- |
| `--iterations` | `200` | Import/free iterations |
| `--timeout` | `120` | base seconds for the client run, extended by 1 s per 5 iterations (a timeout is reported with the last progress line) |

The YAML params `ITERATIONS` and `TIMEOUT` map to the options. The result is
`KGSL_User_Memory_Import_Stability.res`; logs are under `results/KGSL_User_Memory_Import_Stability/run-*`. A final check scans the kernel log
window with `gpu_kernel_fault_scan`, which prints each counted kernel line
with its rule, and fails on KGSL/GPU fault lines, naming the first one.

SKIP: `/dev/kgsl-3d0` absent (base image, msm DRM owns the GPU), `python3`
missing, or the import ioctl unsupported (ENOTTY). A present but misbehaving
driver FAILs.
