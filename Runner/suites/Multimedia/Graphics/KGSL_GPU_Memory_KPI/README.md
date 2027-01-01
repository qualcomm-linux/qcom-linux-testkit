# KGSL_GPU_Memory_KPI

KPI: for 4K, 64K, 1M, 16M and 64M objects the client measures GPUOBJ_ALLOC, mmap, alloc+map and munmap+free latency (microseconds) after `--warmup` cycles over `--samples` samples, with a data readback on every sample. Median/min/max are printed and saved to `results/<suite>.kpi.tsv`. `--max-median-us` is an optional goal for the alloc+map median of every size (0 = report only, no invented default). Sizes that return ENOMEM are listed and not measured.

Build requirement: overlay image, where KGSL owns the GPU (`/dev/kgsl-3d0`).
The base image binds the msm DRM driver instead.

## Standalone usage

Copy the repository (or `run.sh`, `Runner/utils/`) to the target and run, as root:

    ./run.sh [options]

The verdict is written to `KGSL_GPU_Memory_KPI.res` in the working directory and evidence to
`results/KGSL_GPU_Memory_KPI/run-*` (client log, kernel window, KPI table). No LAVA, network or
controller is needed; the YAML parameters map to the options below with the same
defaults.

| Option | Default | Meaning |
| --- | --- | --- |
| `--device` | `/dev/kgsl-3d0` | device |
| `--timeout` | `180` | timeout |
| `--samples` | `20` | samples |
| `--warmup` | `3` | warmup |
| `--max-median-us` | `0` | max-median-us |

## Results and SKIP conditions

PASS: at least one sub-case passed and none failed, and the kernel log window
holds no KGSL/GPU fault. FAIL: any sub-case FAIL (wrong errno, misalignment,
data mismatch, leak of per-process KGSL counters or fds), a GPU fault in the
kernel log, a client crash or timeout, or a readiness probe (open,
`KGSL_PROP_VERSION`, one 4K alloc/free) that does not return within 60 s; the
probe's kernel wait state (wchan, stack) is printed, with every task in D
state or in a TrustZone SCM wait and the weston/rmtfs restart counts. SKIP: `/dev/kgsl-3d0` absent (base
image), `python3` missing, 32-bit userspace, `KGSL_PROP_VERSION` unreadable or
older than the client layouts (drv major below 3), or the kernel log unreadable.
Each sub-case is one line `<case>: <detail>` on the console; the raw client
output is printed in full.

The ioctl numbers and struct layouts of `Runner/utils/kgsl_uapi_client.py`
follow `include/uapi/linux/msm_kgsl.h` of qualcomm-linux/kgsl v2.0.4.
