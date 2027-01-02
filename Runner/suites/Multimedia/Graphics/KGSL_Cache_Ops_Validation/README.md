# KGSL_Cache_Ops_Validation

Functional validation of the KGSL GPU memory cache maintenance ioctls on
`/dev/kgsl-3d0` (PRD PR26260). **Config 2/overlay image only**: KGSL ships only on the overlay image; on the
base image the msm DRM driver owns the GPU and the suite SKIPs with that reason (see Image applicability).

A bundled python3 ctypes client (`Runner/utils/kgsl_uapi_client.py`, struct
layouts and ioctl numbers from the public `msm_kgsl.h` of qualcomm-linux/kgsl,
UAPI 3.14) is driven by `run.sh`. Each client case is one testcase record.

## Cases

* `sync_<gpumem|gpumem_id|gpuobj|svm>_<mode>` (16): allocate, mmap, write a
  pattern, clean/invalidate/flush by id, by GPU address, through
  `IOCTL_KGSL_GPUOBJ_SYNC` and as a ranged request; the CPU pattern must
  survive each one.
* `neg_<probe>_<mode>` (48): op none, RANGE only, invalid op bits, "all bits"
  ops, zero length, past-end, offset past end, offset wrap and length over
  4 GiB. Expected errno comes from `_kgsl_gpumem_sync_cache()` and
  `kgsl_cache_range_op()`: invalid op is EINVAL for every mode, range errors
  (EINVAL/ERANGE) apply only to cached non-IO-coherent memory, uncached,
  write-combined and IO-coherent buffers accept the request.
* `neg_no_id_no_addr`, `neg_unknown_id`, `neg_unmapped_gpuaddr`,
  `neg_freed_id`, `neg_freed_addr`: EINVAL.
* `svm_unmapped_cpu_range`, `svm_cpu_address`: SVM allocations without and with
  CPU mapping.
* `bulk_*` (10): `IOCTL_KGSL_GPUMEM_SYNC_CACHE_BULK` single, mixed-mode, 64
  buffer group, duplicate and unknown ids, count 0, NULL list, count above
  PAGE_SIZE/4, bad pointer (EFAULT), op none (ignored per buffer).
* `gpuobj_sync_*` (11): mixed objects, count 128, count 0 and 129 (EINVAL),
  NULL/bad pointer (EFAULT), unknown or zero id (skipped), op none, length past
  the object (ERANGE), non-zero trailing struct bytes (E2BIG).
* `iocoherent_writeback`, `iocoherent_writethrough`: with
  `KGSL_MEMFLAGS_IOCOHERENT` granted every op is an accepted no-op, otherwise
  SKIP (device not IO-coherent).

Every case also checks that the open fd count and the numeric files of
`/sys/class/kgsl/kgsl/proc/<pid>/` (names containing `max` excluded) return to
their baseline after its buffers are freed (settle wait up to 2 s); the global
`page_alloc` value is logged only, because other processes change it.
After the run `gpu_kernel_log_faults` scans the kernel log window. The console
shows the scan parameters, each benign and counted line with its rule
(`[KGSL-SCAN-BENIGN]`, `[KGSL-SCAN-FAULT]`) and a summary; a FAIL names the first
counted line.

Not covered here: a GPU-written buffer followed by a FROM_GPU invalidate (needs
the context/submit path of the KGSL context suite), readonly-buffer
invalidate (no driver rule in this UAPI version) and secure memory (cache ops
are silently ignored by the driver). Concurrency, stability and KPI levels are
separate suites.

## Parameters

| Option | YAML param | Default | Purpose |
| --- | --- | --- | --- |
| `--device` | `DEVICE` | `/dev/kgsl-3d0` | KGSL node |
| `--size-kib` | `SIZE_KIB` | `256` | buffer size, at least 16 |
| `--modes` | `MODES` | all four | cache modes to run |
| `--only` | `ONLY` | unset | run cases whose name contains the text |
| `--timeout` | `TIMEOUT` | `600` | client runtime limit (s) |
| `--client` | - | bundled | alternative client |

## Standalone usage

Copy the repository (or `run.sh` with `Runner/utils`) to the target and run
`./run.sh` as root. Result: `KGSL_Cache_Ops_Validation.res`, evidence under
`results/KGSL_Cache_Ops_Validation/run-*` (`client.out`, kernel log window).
No LAVA, network or controller is needed.

## SKIP reasons

* `/dev/kgsl-3d0` absent on an image that does not ship the kgsl module (base image). On an image
  that ships `msm_kgsl.ko` (overlay) a missing `/dev/kgsl-3d0` is a FAIL with the module path and
  the kgsl/adreno/gmu kernel lines.
* `/dev/kgsl-3d0` present but the open is refused for permission (EACCES/EPERM). Any other
  open error, or a failed KGSL_PROP_VERSION read, on a present node is a FAIL with the
  kgsl/adreno/gmu kernel lines: opening the node starts the GPU.
* python3 missing
* client reports KGSL UAPI older than 3.14 or a non-LP64 userspace
* `kernel_log_mark` fails (no readable dmesg)
* per case: SVM not granted, IO-coherence not supported

## Image applicability

| Image | Packaging | Expected verdict |
|---|---|---|
| base, `qcom-multimedia-image` | no `kgsl-dlkm`: meta-qcom-distro `qcom-multimedia-image.bb` does not list it (only the overlay image does); the msm DRM driver owns the GPU | SKIP, naming the DRM card drivers and the absent module |
| overlay, `qcom-multimedia-proprietary-image` | `kgsl-dlkm` (`qcom-multimedia-proprietary-image.bb` line 21; meta-qcom `recipes-graphics/kgsl-dlkm/kgsl-dlkm_2.0.4.bb`, `KERNEL_MODULE_PROBECONF += "msm_kgsl"`) installs `msm_kgsl.ko` and `/dev/kgsl-3d0`; `python3` comes with `gstreamer1.0-python` (`qcom-multimedia-image.bb` line 18) | runs; `/dev/kgsl-3d0` missing is a FAIL |
| debug, RT | the same image recipes; meta-qcom `ci/debug.yml` and `ci/linux-qcom-rt-6.18.yml` change only `local.conf` and the kernel | as base/overlay |
