# OpenCL_Compute_Validation

Config 2/overlay image only (Adreno OpenCL ICD on the overlay, `libOpenCL_adreno.so.1`) validation of OpenCL
compute on the Adreno GPU. The bundled `Runner/utils/opencl_compute_client.py`
(python3 ctypes, no extra modules) opens `libOpenCL.so.1` with
`OCL_ICD_FILENAMES` pinned to the Adreno ICD and runs one case per process, so a
crash or hang only fails its own case.

| Case | What is proven |
| --- | --- |
| `enumerate` | exactly one `CL_DEVICE_TYPE_GPU` device, named Adreno; version, OpenCL C version and extensions are logged |
| `matmul_fp32` / `matmul_fp16` | runtime-built buffer matmul equals the python reference (exact for integer inputs; fp16 needs `cl_khr_fp16`) |
| `image_matmul_float` / `image_matmul_half` | matmul reading `CL_RGBA` float and half images |
| `fft_1d_radix32` | N=1024 FFT as two radix-32 stages versus a python DFT, error relative to peak within `--fft-tol` |
| `svm_coarse` / `svm_fine` | cumulative matmul on SVM buffers (OpenCL >= 2.0 and the capability bit) |
| `buffer_copy` | `clEnqueueCopyBuffer` plus map/unmap with pattern checks, 4 KiB to `--copy-max` |

The GPU/KGSL kernel log window of the run must stay free of `gpu_kernel_log_faults` findings.

## Standalone usage

```
cd Runner/suites/Multimedia/Graphics/OpenCL_Compute_Validation
./run.sh [--cases "matmul_fp32 fft_1d_radix32"] [--size 256] [--timeout 300]
```

Result: `OpenCL_Compute_Validation.res`; logs under `results/OpenCL_Compute_Validation/run-*`.
YAML params map one to one to the options (`CASES`, `SIZE`, `TIMEOUT`, `COPY_MAX`, `FP16_TOL`, `FFT_TOL`, `ICD`).

| Option | Default | Purpose |
| --- | --- | --- |
| `--cases` | all | cases to run |
| `--size` | 128 | matmul dimension (multiple of 4) |
| `--timeout` | 300 | per-case timeout, seconds |
| `--copy-max` | 67108864 | largest copy size |
| `--fp16-tol` | 0.001 | fp16 relative tolerance |
| `--fft-tol` | 0.001 | FFT error relative to peak |
| `--icd` | Adreno library | ICD library |
| `--loader` | libOpenCL.so.1 | loader |

## SKIP conditions

python3 missing, `/dev/kgsl-3d0` absent, loader or Adreno ICD not installed
(base image with Mesa only), no GPU device. A sample SKIPs when the extension or
OpenCL version it needs is absent (`cl_khr_fp16`, OpenCL 2.0, SVM capability bit).
Build or enqueue errors, mismatches and GPU faults FAIL. Runs on the Config 2/overlay image only; the Adreno OpenCL ICD and `/dev/kgsl-3d0` ship only on the overlay image, so on the base image it SKIPs naming the missing KGSL device and the installed ICDs. On an image that ships the kgsl module (`msm_kgsl.ko`, kgsl-dlkm) a missing `/dev/kgsl-3d0`, loader or Adreno ICD is a FAIL.

## Image applicability

| Image | Packaging | Expected verdict |
|---|---|---|
| base, `qcom-multimedia-image` | no `kgsl-dlkm` and no `qcom-adreno` (meta-qcom-distro `qcom-multimedia-image.bb` lists neither; `qcom-adreno` is `LicenseRef-LICENSE.qcom-2`, which `qcom-multimedia-image.bbappend` lists in `INCOMPATIBLE_LICENSE`). Mesa rusticl (`libopencl-mesa`, `rusticl.icd`) comes as an RRECOMMENDS of `packagegroup-qcom-utilities-gpu-utils` (`packagegroup-qcom-utilities.bb`, from `mesa.bb` `opencl` with the `opencl` DISTRO_FEATURE in `qcom-base.inc`); this suite targets the Adreno ICD over KGSL, not rusticl | SKIP, naming the missing KGSL device, the absent module and the installed ICDs |
| overlay, `qcom-multimedia-proprietary-image` | `kgsl-dlkm` (line 21) and `qcom-adreno` (line 26; meta-qcom `recipes-graphics/adreno/qcom-adreno_1.907.2.bb` installs `libOpenCL_adreno.so.1` and `/etc/OpenCL/vendors/adrenocl.icd`) | runs; a missing KGSL node, loader or Adreno ICD is a FAIL |
| debug, RT | the same image recipes; meta-qcom `ci/debug.yml` and `ci/linux-qcom-rt-6.18.yml` change only `local.conf` and the kernel | as base/overlay |
