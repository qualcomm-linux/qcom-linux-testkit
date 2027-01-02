# OpenCV FastCV HAL Validation

Functional suite for the FastCV hardware abstraction layer of OpenCV,
Config 2/overlay image only.

1. OpenCV build information (`opencv_version -v`) must list FastCV as a HAL,
   and the Qualcomm FastCV runtime `libfastcvopt.so.1` must be installed
   (`LD_LIBRARY_PATH`, the ldconfig cache, then the library directories).
2. For each selected function the accuracy gtests run in `opencv_test_core`
   or `opencv_test_imgproc`, one process per function. PASS needs exit
   status 0, no `FAILED` line and a positive `PASSED` summary; with
   `--repeat N` all N iterations must report the same PASS count.

## Functions

Only functions whose OpenCV entry point still calls a FastCV HAL hook through
`CALL_HAL` in the OpenCV 5.1.0 that meta-oe builds (the hooks are declared in
`hal/fastcv/include/fastcv_hal_core.hpp` and `fastcv_hal_imgproc.hpp`) are
listed. Accuracy tests are selected only where a test's calls pass the hook's
checks, so FastCV actually computes them:

| Function | Hook | Accuracy gtests (this suite, Stability) | Calls FastCV computes | Perf cases (KPI) |
|---|---|---|---|---|
| meanStdDev | `cv_hal_meanStdDev` | `Core_MeanStdDev*` | 8UC1 without mask | `*_meanStdDev.meanStdDev/*` |
| GaussianBlur | `cv_hal_gaussianBlurBinomial` | `Imgproc_GaussianBlur.*`, `GaussianBlur_Bitexact.*` except `regression_9863` | `GaussianBlur_Bitexact.Linear8U` (8UC1, 3x3/5x5) | `gaussianBlur3x3`, `gaussianBlur5x5` |
| Sobel | `cv_hal_sobel` | `Imgproc_Sobel.*` | `accuracy`: 8U to 16S, dx+dy=1, constant/replicate border | `sobelFilter` |
| pyrDown | `cv_hal_pyrdown` | `Imgproc_Pyrdown.*` | `issue_12961` (8UC1) | `pyrDown` |
| medianBlur | `cv_hal_medianBlur` | none (KPI only) | 8UC1 3x3 | `medianBlur` |
| blur | `cv_hal_boxFilter` | none (KPI only) | 8UC1 3x3/5x5 (32FC1 5x5) without ROI or anchor | `blur3x3`, `blur5x5` |
| warpPerspective | `cv_hal_warpPerspective` | none (KPI only) | 8UC1 INTER_NEAREST, constant or replicate border | `WarpPerspective` |

`GaussianBlurVsBitexact.*` and `GaussianBlur_Bitexact.regression_9863` read
`shared/lena.png` from opencv_extra, which the images do not install, and
are not selected. No `opencv_test_imgproc` accuracy test drives the FastCV
path of blur (their box filters use an ROI, a 1x1 kernel or non-square 32F
kernels), medianBlur (kernel 9 or tagged `mem_6gb`) or warpPerspective
(`Imgproc_WarpPerspective_Test` draws a replicate or reflect border and one of
five interpolations per case, so at the default seed no case is 8UC1
INTER_NEAREST with a border the hook accepts), so these three are measured in
the KPI suite only. cv::multiply and cv::addWeighted run on the
element-wise engine in this OpenCV and no longer call
`cv_hal_mul*`/`cv_hal_addWeighted8u`; resize, warpAffine, remap, convertTo,
`cv::threshold` and add/subtract have no FastCV hook; none of them is
covered. The filters live in `Runner/utils/lib_opencv_hal.sh`
(`ocvhal_function_spec`, `ocvhal_perf_function_spec`); a filter that matches
no test FAILs.

## FastCV evidence

Every gtest process runs with `OPENCV_LOG_LEVEL=INFO` (an inherited other
value is logged and replaced, since WARNING and above hide the line). The
FastCV HAL creates its context (`fcvSetOperationMode`) in the first hook call
of the process that passes that hook's pre-initialization checks and logs
`FastCV Operation Mode Switched`, or `Failed to switch FastCV operation mode`.
The line proves the FastCV runtime started in the process, not that FastCV
computed a given call: several hooks check kernel size, depth, border or
interpolation after initialization. Because every selected filter holds a
test whose calls pass the hook's checks, a function FAILs when its process
passes without the line, and on the failure line.

## Image applicability

| Image | FastCV runtime `libfastcvopt.so.1` | Expected | Packaging |
|---|---|---|---|
| Yocto overlay (`qcom-multimedia-proprietary-image`) | installed: `qcom-fastcv-binaries` (package `libfastcvopt1`), RRECOMMENDed by `libopencv-core`, `-imgproc` and `-fastcv` when OpenCV has `PACKAGECONFIG fastcv` | PASS | meta-oe `opencv_5.1.0.bb` (`fastcv_pkgs` RRECOMMENDS), meta-qcom `opencv_%.bbappend`, meta-qcom-distro `qcom-multimedia-proprietary-image.bb` |
| Yocto base (`qcom-multimedia-image`) | not installed: `BAD_RECOMMENDATIONS += "libfastcvopt1"` | SKIP (runtime not installed), not dispatched | meta-qcom-distro `qcom-multimedia-image.bbappend` |

Both images install OpenCV with the FastCV HAL and the `opencv-apps` gtest and
perf binaries (`packagegroup-qcom-test-pkgs`). The HAL is linked statically
(`libfastcv.a`) and dlopens `libfastcvopt.so.1`, so the build information lists
it on both images; the runtime check decides.

## Parameters

| YAML param | Option | Default |
|---|---|---|
| BUILD_DIR | `--build-dir` | `.` then PATH |
| TESTDATA_PATH | `--testdata` | auto-detect |
| TIMEOUT_SECS | `--timeout` | 600 (per gtest run) |
| REPEAT | `--repeat` | 1 |
| FUNCTIONS | `--functions` | meanStdDev GaussianBlur Sobel pyrDown |
| DEADLINE_SECS | `--deadline` | 720 (whole run) |
| - | `--hal-info-file` | none (standalone override) |

## Results

- FAIL: a gtest failure, a filter that matches no test, the FastCV runtime
  failing to start, a function whose passing process never started the
  FastCV runtime, or the run budget used up before every function ran
  (incomplete run; the message names the functions and the elapsed time).
- SKIP: test binaries, build information, the FastCV HAL or the FastCV runtime
  not installed (the base image, see above).

Gtests whose body throws "Can't find required data file" (opencv_extra data,
see `--testdata`) are excluded and counted; a function whose selected tests
mostly need data FAILs, because nothing was checked.

## Open gaps

- Concurrency (parallel gtest processes sharing FastCV) is not implemented.
- Per-call fallbacks inside a process that did start FastCV are not counted:
  OpenCV logs them at DEBUG level, which release builds strip.
- blur, medianBlur and warpPerspective have no accuracy coverage of their
  FastCV path (no OpenCV accuracy test reliably meets the hook's checks); the
  KPI suite times them.
- Other FastCV hooks (flip, rotate, transpose, lut, normHamming,
  adaptiveThreshold, Canny, BGR to HSV/YUV, gemm, SVD) are not covered yet.

## Standalone usage

```sh
cd Runner/suites/Multimedia/FastCV/OpenCV_FastCV_HAL_Validation
./run.sh --repeat 3 --functions "GaussianBlur Sobel"
cat OpenCV_FastCV_HAL_Validation.res
```

Logs and build information are kept under `$PWD/results/OpenCV_FastCV_HAL_Validation`.
