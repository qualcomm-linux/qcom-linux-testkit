# KGSL_User_Memory_Import_Validation

Functional validation of the KGSL user-memory import UAPI (PRD PR26260) on the
overlay image where KGSL owns the GPU (`/dev/kgsl-3d0`). Config 2/overlay build
required.

A bundled python3 ctypes client, `Runner/utils/kgsl_uapi_client.py`, runs each
sub-case in its own process (struct layouts from the public `msm_kgsl.h`,
64-bit, recorded as `CLIENT_LAYOUT`). Every sub-case is one testcase line.

| Sub-case | Checks |
| --- | --- |
| `version` | `KGSL_PROP_VERSION` readable, `GPUOBJ_IMPORT` ioctl present |
| `map_user_mem` | legacy `MAP_USER_MEM` of an RW range, free, host data intact |
| `map_user_mem_invalid` | NULL, zero size, offset past end, overflow, bad type refused |
| `import_rw` | `GPUOBJ_IMPORT` ADDR, `GPUOBJ_INFO`, free by id, data intact |
| `import_prot` | PROT_NONE refused, RW accepted, read-only forced GPUREADONLY |
| `import_invalid` | NULL/unmapped/wrapping/kernel address, size overflow, bad type and priv pointers refused |
| `import_split` | host `mprotect` split and `mremap` leave the GPU mapping unchanged |
| `dmabuf` | `/dev/dma_heap/system` buffer imported with default, 64K, 1M alignment and readonly |
| `dmabuf_invalid` | fd -1, closed fd, non-dma-buf fd and the KGSL fd refused |

Every sub-case also requires the per-process counters under
`/sys/class/kgsl/kgsl/proc/<pid>/` and the fd count to return to baseline, and
a final check scans the kernel log window with `gpu_kernel_fault_scan`, which
prints each counted kernel line with its rule; a FAIL names the first one.
`page_alloc` is system-wide and is only logged.

## Standalone usage

```
cd Runner/suites/Multimedia/Graphics/KGSL_User_Memory_Import_Validation
./run.sh [--cases "import_rw dmabuf"] [--timeout 60]
```

| Option | Default | Purpose |
| --- | --- | --- |
| `--cases` | all | space or comma separated sub-cases |
| `--timeout` | `60` | seconds per sub-case |

The result is `KGSL_User_Memory_Import_Validation.res`, logs are retained under
`results/KGSL_User_Memory_Import_Validation/run-*`. The YAML params `CASES` and
`TIMEOUT` map to the options.

## SKIP conditions

- `/dev/kgsl-3d0` absent (base image, msm DRM owns the GPU).
- `python3` missing.
- A sub-case: legacy `MAP_USER_MEM` or `GPUOBJ_IMPORT` returns ENOTTY or
  EOPNOTSUPP, `/dev/dma_heap/system` is absent.

A refused illegal import is PASS only with an errno in EINVAL, EFAULT, ENOMEM,
EBADF, EPERM, EACCES, EOPNOTSUPP, ENOENT or the kernel-internal ENOTSUPP (524,
what KGSL returns for an unsupported memory type); an accepted illegal import
FAILs.
The GPU-write-to-readonly-import fault case needs a command submission client
and is not part of this suite.
