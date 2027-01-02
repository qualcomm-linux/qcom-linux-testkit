# OpenCL_Compute_Concurrency

Config 2/overlay image only (Adreno OpenCL ICD on the overlay) validation of overlapping OpenCL clients.
`--procs` client processes start together, each with `--queues` command queues
driven by one thread each (barrier start, `--reps` launches per queue, own
buffers, own input matrices), plus one process copying buffers up to 16 MiB. All
PIDs are waited for. Every queue result must equal the python reference and the
GPU kernel log window must be clean (`gpu_kernel_log_faults`).

## Standalone usage

```
cd Runner/suites/Multimedia/Graphics/OpenCL_Compute_Concurrency
./run.sh [--procs 2] [--queues 4] [--reps 16] [--size 128] [--timeout 300] [--icd PATH]
```

Result `OpenCL_Compute_Concurrency.res`, logs in `results/OpenCL_Compute_Concurrency/run-*`.
YAML params `PROCS QUEUES REPS SIZE TIMEOUT ICD` map to the options of the same name.

SKIP: python3, `/dev/kgsl-3d0`, loader or Adreno ICD absent, or no GPU device.
Runs on the Config 2/overlay image only; the Adreno OpenCL ICD and `/dev/kgsl-3d0` ship only on the overlay image, so on the base image it SKIPs naming the missing KGSL device and the installed ICDs. On an image that ships the kgsl module (`msm_kgsl.ko`, kgsl-dlkm) a missing `/dev/kgsl-3d0`, loader or Adreno ICD is a FAIL.

## Overlap proof

Each client builds its program and fills its buffers, announces readiness and
waits for a go file; run.sh releases all clients together. Every client prints
its timed launch window (CLOCK_MONOTONIC seconds). The suite prints the windows
and FAILs when the common intersection of the windows is not positive or a
client reports no window.

## Image applicability

| Image | Packaging | Expected verdict |
|---|---|---|
| base, `qcom-multimedia-image` | no `kgsl-dlkm` and no `qcom-adreno` (meta-qcom-distro `qcom-multimedia-image.bb` lists neither; `qcom-adreno` is `LicenseRef-LICENSE.qcom-2`, which `qcom-multimedia-image.bbappend` lists in `INCOMPATIBLE_LICENSE`). Mesa rusticl (`libopencl-mesa`, `rusticl.icd`) comes as an RRECOMMENDS of `packagegroup-qcom-utilities-gpu-utils` (`packagegroup-qcom-utilities.bb`, from `mesa.bb` `opencl` with the `opencl` DISTRO_FEATURE in `qcom-base.inc`); this suite targets the Adreno ICD over KGSL, not rusticl | SKIP, naming the missing KGSL device, the absent module and the installed ICDs |
| overlay, `qcom-multimedia-proprietary-image` | `kgsl-dlkm` (line 21) and `qcom-adreno` (line 26; meta-qcom `recipes-graphics/adreno/qcom-adreno_1.907.2.bb` installs `libOpenCL_adreno.so.1` and `/etc/OpenCL/vendors/adrenocl.icd`) | runs; a missing KGSL node, loader or Adreno ICD is a FAIL |
| debug, RT | the same image recipes; meta-qcom `ci/debug.yml` and `ci/linux-qcom-rt-6.18.yml` change only `local.conf` and the kernel | as base/overlay |
