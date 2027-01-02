# OpenCV FastCV HAL Stability

Config 2/overlay image only. Repeats the per-function accuracy gtests of
`OpenCV_FastCV_HAL_Validation` (meanStdDev, GaussianBlur, Sobel, pyrDown) for
`ITERATIONS` passes (default 5).

Gates: every requested iteration completes within the run budget (fewer
FAILs, with the completed and requested counts and the seconds per
iteration), every run exits 0 with a positive PASSED summary, every iteration
has the same per-function PASS counts as iteration 1, every passing process
starts the FastCV runtime (`FastCV Operation Mode Switched` at
`OPENCV_LOG_LEVEL=INFO`, in every iteration), no `opencv_test_*` process is left behind, and
after the processes exited the kernel-held memory (`kernel_kb` of
`system_resource_snapshot`: MemTotal less free, cache, anonymous, reclaimable
and per-CPU free pages) and SUnreclaim have not grown by more than
`MEM_DROP_KB`. MemAvailable is only logged: it also moves with page cache and
unrelated services. Before and after snapshots are printed.

The functions, the FastCV evidence and the image applicability are those of
`OpenCV_FastCV_HAL_Validation` (see its README).

## Parameters

| YAML param | Option | Default |
|---|---|---|
| BUILD_DIR | `--build-dir` | `.` then PATH |
| TESTDATA_PATH | `--testdata` | auto-detect |
| TIMEOUT_SECS | `--timeout` | 600 (per gtest run) |
| ITERATIONS | `--iterations` | 5 |
| MEM_DROP_KB | `--mem-drop-kb` | 65536 |
| FUNCTIONS | `--functions` | meanStdDev GaussianBlur Sobel pyrDown |
| DEADLINE_SECS | `--deadline` | 1000 (whole run) |
| - | `--hal-info-file` | none (standalone override) |

| Image | Expected |
|---|---|
| Yocto overlay | PASS (`libfastcvopt1` from `qcom-fastcv-binaries`) |
| Yocto base | SKIP, FastCV runtime not installed (`BAD_RECOMMENDATIONS += "libfastcvopt1"` in `qcom-multimedia-image.bbappend`), not dispatched |

## Standalone usage

```sh
cd Runner/suites/Multimedia/FastCV/OpenCV_FastCV_HAL_Stability
./run.sh --iterations 5 --functions "GaussianBlur Sobel"
cat OpenCV_FastCV_HAL_Stability.res
```
