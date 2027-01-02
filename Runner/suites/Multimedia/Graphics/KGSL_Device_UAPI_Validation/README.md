# KGSL_Device_UAPI_Validation

Level: functional. Build: Config 2 / overlay image (the out-of-tree `kgsl`
module from meta-qcom `kgsl-dlkm`, device `/dev/kgsl-3d0`). On the base image
the msm DRM driver owns the GPU and no `msm_kgsl` module is installed, so the
suite SKIPs with that reason; with the module installed but no device node it
FAILs.

Drives the KGSL UAPI with the bundled `Runner/utils/kgsl_uapi_client.py`
(python3 ctypes; ioctl numbers and layouts from the public
`include/uapi/linux/msm_kgsl.h` of qualcomm-linux/kgsl, UAPI major 3). Each
sub-case runs in its own client process and records one result line with its
own kernel log window.

| Sub-case | Asserts |
| --- | --- |
| version | `KGSL_PROP_VERSION` drv/dev major >= 3, stable across calls |
| version_size | any size other than 16 bytes gives EINVAL (`kgsl_prop_version`) |
| device_info | device_id >= 1, chip_id != 0, mmu_enabled boolean, sysfs device link present |
| mmu_interrupt | `MMU_ENABLE` equals DEVICE_INFO mmu_enabled, `INTERRUPT_WAITS` is 1 |
| gpu_model | `GPU_MODEL` equals `/sys/class/kgsl/kgsl-3d0/gpu_model`; a missing node FAILs (the driver creates it for every KGSL device) |
| speed_bin | `SPEED_BIN` answered and stable over 3 calls (DT cell presence logged; the driver reports the raw `speed_bin` nvmem cell, or the soft fuse, and the value is not compared with the cell from userspace) |
| truncated_buffer | sizebytes 0, 4, 16, struct-1, struct, 64: `copy_prop` copies `min()` bytes, returns 0, nothing written past it |
| null_buffer | NULL and bad value pointers give EFAULT |
| invalid_type | undefined property types give ENODEV (no handler in either property table) |
| shadow_map | DEVICE_SHADOW flags, read-only memstore mapping, two views coherent |
| shadow_refused | PROT_WRITE mmap EPERM, wrong sizes EINVAL, `mprotect(PROT_WRITE)` EACCES |
| read_write | `read()` returns the driver message once then EOF, `write()` EINVAL |
| malformed_ioctl | ioctl numbers 0x00-0x7f: NULL pointer and 4096-byte encoding with NULL must fail, size-0 encoding with a zero buffer must neither hang nor crash |
| fork_fd | child uses the inherited fd for GETPROPERTY, its memstore mmap is refused with EACCES (`vma->vm_mm != private->mm`) |
| multi_open | 64 simultaneous opens each answer GETPROPERTY |
| ptrace_peek | PEEKDATA of a GPU mapping in a traced child returns data, EIO or EFAULT, nothing else |

Every case also checks that the client's open fd count and the per-process
counters under `/sys/class/kgsl/kgsl/proc/<pid>/` are back at their baseline,
that a child's `proc/<pid>` node disappears after it exits, and that the case's
kernel log window has no GPU/KGSL fault (`gpu_kernel_log_faults`). The
system-wide `page_alloc` counter is not used as a gate, other GPU clients
move it.

Behaviour taken from the driver source (kgsl.c and adreno.c at the pinned
kgsl-dlkm SRCREV): a too-small GETPROPERTY buffer is truncated, not rejected (only
VERSION checks the size), an undefined type gives ENODEV, and `read()` on the
device returns a fixed message instead of failing.

## Standalone usage

```
cd Runner/suites/Multimedia/Graphics/KGSL_Device_UAPI_Validation
./run.sh [--device /dev/kgsl-3d0] [--cases version,shadow_map] [--case-timeout 45] [--total-budget 900]
```

The YAML parameters `DEVICE`, `CASES`, `CASE_TIMEOUT`, `TOTAL_BUDGET` map to these options with
the same defaults. The whole definition must finish inside the 20 min CI budget: 16 sub-cases at most 45 s each, and a 900 s total deadline after which unstarted cases FAIL as not run. Needs `python3`; no network or LAVA. The result is
`KGSL_Device_UAPI_Validation.res` and evidence is under
`results/KGSL_Device_UAPI_Validation/run-*`.

SKIP: `/dev/kgsl-3d0` absent and no `msm_kgsl` module for the running kernel
(base image), `python3` missing, UAPI major older than 3, ptrace_peek: PTRACE_TRACEME refused by policy (Yama scope or
LSM). A bad option or an unknown sub-case FAILs.

Open gaps: GPUOBJ alloc/free and context lifecycle ioctls, DT/nvmem speed-bin cross-check. Concurrency, stability and KPI are the sibling KGSL_Device_UAPI_* suites.

Kernel log scan: every case scans the kernel log written while it ran with
`gpu_kernel_log_faults` (msm GPU/GMU faults, hangs and device errors, KGSL page
faults, hangs, timeouts and `kgsl-3d0` errors, oops/WARN blocks in GPU code)
plus KGSL's own GMU/RGMU error report (the `[ GMU error ]` banner, "Timeout
waiting for lowest idle level ...", "snapshot created at pa ...") and any
GPU, GMU or RGMU device line naming a timeout or failure (an RGMU line also
when it names an error). No line is tolerated: the messages KGSL prints for a refused request
("Cannot partially map the memstore", "legacy context switch not supported")
match no fault rule, so every collected line is counted. The console shows the
scan parameters and window (after the marker, or the whole retained log when
the marker has rotated out), each counted line under `<case>-fault-counted` with its rule
class, and a `summary: collected= benign= counted= first_counted=` line; the
FAIL names the count and the earliest counted line.

When `/dev/kgsl-3d0` is absent the suites SKIP only if the running kernel has no
`msm_kgsl` module (the image does not ship kgsl-dlkm); when the module is
installed or loaded they FAIL with the module state and the GPU node's driver.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
