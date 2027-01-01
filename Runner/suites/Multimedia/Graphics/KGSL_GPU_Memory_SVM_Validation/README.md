# KGSL_GPU_Memory_SVM_Validation

Functional validation of KGSL SVM allocations (`KGSL_MEMFLAGS_USE_CPU_MAP`): after mmap the GPU address reported by GPUOBJ_INFO must equal the CPU mapping address, alignment flags must be honoured, free hints are honoured or relocated without overlap, interleaved alloc/free leaves disjoint intact mappings, out-of-range hints are refused or relocated into range, and an SVM object maps once: a second mmap, a remap after munmap and a MAP_FIXED remap at its address are refused with EBUSY while the GPU address stays bound until free. The driver's own `_get_svm_area ... error -16` line for each refusal the client requested is shown and not counted as a fault.

Build requirement: overlay image, where KGSL owns the GPU (`/dev/kgsl-3d0`).
The base image binds the msm DRM driver instead.

## Standalone usage

Copy the repository (or `run.sh`, `Runner/utils/`) to the target and run, as root:

    ./run.sh [options]

The verdict is written to `KGSL_GPU_Memory_SVM_Validation.res` in the working directory and evidence to
`results/KGSL_GPU_Memory_SVM_Validation/run-*` (client log, kernel window, KPI table). No LAVA, network or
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
