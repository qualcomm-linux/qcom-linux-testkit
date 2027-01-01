# KGSL_GPU_Memory_Stability

Stability: `--iterations` (default 2000, bounded by --duration 60 and the client budget) alloc/free cycles over 4K..4M with a mapped data check every tenth cycle and a refused double free on every cycle. The first failing iteration is reported. At the end the per-process KGSL counters and fd count must equal the baseline, the driver must still allocate, SUnreclaim growth must stay within 64 MB, and MemAvailable with the KGSL page pool growth (`/sys/kernel/debug/kgsl/mempools/pool_size`, where freed pages are kept) and thread count are logged.

Build requirement: overlay image, where KGSL owns the GPU (`/dev/kgsl-3d0`).
The base image binds the msm DRM driver instead.

## Standalone usage

Copy the repository (or `run.sh`, `Runner/utils/`) to the target and run, as root:

    ./run.sh [options]

The verdict is written to `KGSL_GPU_Memory_Stability.res` in the working directory and evidence to
`results/KGSL_GPU_Memory_Stability/run-*` (client log, kernel window, KPI table). No LAVA, network or
controller is needed; the YAML parameters map to the options below with the same
defaults.

| Option | Default | Meaning |
| --- | --- | --- |
| `--device` | `/dev/kgsl-3d0` | device |
| `--timeout` | `240` | timeout |
| `--iterations` | `2000` | iterations |
| `--duration` | `60` | duration |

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
