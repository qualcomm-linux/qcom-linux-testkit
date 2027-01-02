# OpenCV FastCV HAL KPI

Config 2/overlay image only. Times the `opencv_perf_core` and
`opencv_perf_imgproc` cases of the FastCV HAL functions meanStdDev,
GaussianBlur, Sobel, medianBlur, blur, pyrDown and warpPerspective (see the
table in `OpenCV_FastCV_HAL_Validation`; the perf filters are
`ocvhal_perf_function_spec`). Per function:

1. `--gtest_list_tests` lists the perf cases with their parameters, and
   `ocvhal_perf_case_eligible` keeps those that pass the FastCV hook's checks
   (for example warpPerspective 8UC1 with INTER_NEAREST, Sobel 16S output
   with dx+dy=1 and a constant or replicate border, medianBlur 8UC1 3x3);
   the other cases run on the OpenCV path and are not timed.
2. A one-sample probe of the eligible cases at `OPENCV_LOG_LEVEL=INFO` must
   print `FastCV Operation Mode Switched` (see "FastCV evidence" in the
   validation README).
3. The eligible cases are timed with `--perf_impl=plain` and `SAMPLES`
   samples at `OPENCV_LOG_LEVEL=WARNING`, the release default, so no INFO
   logging lands in the timed loop. OpenCV perf performs its own warm-up.

The PERFSTAT median (ms) of every timed case is printed as one row and
written to `results/OpenCV_FastCV_HAL_KPI/kpi.csv` (function, binary, case,
parameters, median); the per-function line gives the eligible and listed case
counts and the median, min and max across the eligible cases.

PASS when every selected function was measured. FAIL for a failed or
data-less perf run, a filter that lists no case, a function with no eligible
case, a probe that never starts the FastCV runtime or reports it failing, a
missing median, a function left unmeasured by the run budget, or a case above
the optional `MAX_MEDIAN_MS` goal (no default goal). SKIP: binaries, build
information, the FastCV HAL or the FastCV runtime not installed (base image).

## Parameters

| YAML param | Option | Default |
|---|---|---|
| BUILD_DIR | `--build-dir` | `.` then PATH |
| TESTDATA_PATH | `--testdata` | auto-detect |
| TIMEOUT_SECS | `--timeout` | 600 (per perf run) |
| SAMPLES | `--samples` | 10 |
| FUNCTIONS | `--functions` | meanStdDev GaussianBlur Sobel medianBlur blur pyrDown warpPerspective |
| MAX_MEDIAN_MS | `--max-median-ms` | none |
| DEADLINE_SECS | `--deadline` | 600 (whole run) |
| - | `--hal-info-file` | none (standalone override) |

| Image | Expected |
|---|---|
| Yocto overlay | PASS (`libfastcvopt1` from `qcom-fastcv-binaries`) |
| Yocto base | SKIP, FastCV runtime not installed (`BAD_RECOMMENDATIONS += "libfastcvopt1"` in `qcom-multimedia-image.bbappend`), not dispatched |

## Standalone usage

```sh
cd Runner/suites/Multimedia/FastCV/OpenCV_FastCV_HAL_KPI
./run.sh --samples 10 --max-median-ms 50
cat OpenCV_FastCV_HAL_KPI.res
```
