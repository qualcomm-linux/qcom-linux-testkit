# KGSL_GPU_Memory_Validation

Functional validation of the KGSL memory allocation UAPI through the bundled ctypes client (`Runner/utils/kgsl_uapi_client.py`): GPUOBJ and legacy GPUMEM alloc/free/get-info for 4K..64M with 64K/1M/2M alignment, invalid and overflowing sizes, double and stale frees, bad event/priv/priv_len, mmap at the info mmapsize (full, partial refused with ERANGE, zero length, longer, zero/max/overflow pgoff, remap), CPU-write visibility through a second mapping, CPU access bounds of guard-page and plain objects (bytes past the object fault, probed through a pipe because KGSL mappings are not inherited by fork), metadata and type set_info, too-big allocations and flag-bit consistency (SECURE refused with EOPNOTSUPP when `KGSL_PROP_SECURE_CTXT_SUPPORT` reports no secure MMU; the driver's one-time `check_and_warn_secured` WARN for the client pid is discounted, bounded to its own fault block, and printed as `KGSL-expected`; any other or later fault still FAILs). The too-big allocation probe always requests 1 TiB; the `2*MemTotal` request runs only when `2*MemTotal` is at least 64 GiB, since a smaller request may be attempted and thrash the OOM killer (LAVA jobs 756771 and 756777). Each sub-case is one testcase result. After every sub-case the per-process `/sys/class/kgsl/kgsl/proc/<pid>/` counters and the fd count must return to their baseline.

Build requirement: overlay image, where KGSL owns the GPU (`/dev/kgsl-3d0`).
The base image binds the msm DRM driver instead.

## Standalone usage

Copy the repository (or `run.sh`, `Runner/utils/`) to the target and run, as root:

    ./run.sh [options]

The verdict is written to `KGSL_GPU_Memory_Validation.res` in the working directory and evidence to
`results/KGSL_GPU_Memory_Validation/run-*` (client log, kernel window, KPI table). No LAVA, network or
controller is needed; the YAML parameters map to the options below with the same
defaults.

| Option | Default | Meaning |
| --- | --- | --- |
| `--device` | `/dev/kgsl-3d0` | device |
| `--timeout` | `300` | timeout |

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
