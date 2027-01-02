# KGSL_GPU_Memory_Concurrency

Concurrency validation: one allocator thread per CPU (bounded to 16, `--workers` overrides), each with its own KGSL fd, starts together at a barrier and runs random-size alloc/mmap/pattern-verify/munmap/free cycles. Each worker prints its start and end times; the suite asserts a common overlap window, per-worker data integrity, exactly one winner when all threads free the same id at once, and that one fd cannot free an object of another fd.

Build requirement: overlay image, where KGSL owns the GPU (`/dev/kgsl-3d0`).
The base image binds the msm DRM driver instead.

## Standalone usage

Copy the repository (or `run.sh`, `Runner/utils/`) to the target and run, as root:

    ./run.sh [options]

The verdict is written to `KGSL_GPU_Memory_Concurrency.res` in the working directory and evidence to
`results/KGSL_GPU_Memory_Concurrency/run-*` (client log, kernel window, KPI table). No LAVA, network or
controller is needed; the YAML parameters map to the options below with the same
defaults.

| Option | Default | Meaning |
| --- | --- | --- |
| `--device` | `/dev/kgsl-3d0` | device |
| `--timeout` | `300` | timeout |
| `--iterations` | `500` | iterations |
| `--duration` | `20` | duration |
| `--workers` | `0` (one per CPU from `os.cpu_count()`, 2 to 16; the YAML `WORKERS` is `null`) | workers |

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
