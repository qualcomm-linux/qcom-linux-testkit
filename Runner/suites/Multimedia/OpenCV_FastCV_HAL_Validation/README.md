# OpenCV FastCV HAL Validation

Functional suite for the FastCV hardware abstraction layer of OpenCV. It needs
the image overlay build that ships OpenCV built with the FastCV HAL and the
`opencv_test_core` and `opencv_test_imgproc` binaries.

## What it checks

1. OpenCV build information (`opencv_version -v`) must list FastCV as a HAL.
   Without `opencv_version` the build information cannot be read and the suite
   SKIPs with that reason (it does not claim the HAL is absent).
2. For each HAL-dispatched function (arithm, convertTo, resize, warpAffine,
   GaussianBlur, Sobel, threshold, remap) the matching gtest filter runs in
   `opencv_test_core` or `opencv_test_imgproc`. PASS needs exit status 0, no
   `FAILED` line and a positive `PASSED` summary. With `--repeat N` all N
   iterations must report the same PASS count.

The gtest filters are wildcard patterns in `Runner/utils/lib_opencv_hal.sh`
(`ocvhal_function_spec`). A function whose filter matches no test in the
installed binary is a SKIP for that function.

## Open gaps

- Dispatch is not proven: the gtests pass equally when FastCV is listed in the
  build information but the runtime uses the plain CPU path. A dispatch
  cross-check (HAL-disable switch or plain versus HAL timing) needs on-target
  confirmation of what the FastCV HAL offers and is not implemented.
- Concurrency (parallel gtest processes sharing the FastCV/DSP resource) is not
  implemented; the HAL has no documented contention outcome to assert yet.
- HAL functions beyond the eight listed, and negative or boundary inputs, are
  not covered; the gtest wildcard filters need on-hardware confirmation.

## Parameters

| YAML param | Option | Default |
|---|---|---|
| BUILD_DIR | `--build-dir` | `.` then PATH |
| TESTDATA_PATH | `--testdata` | auto-detect |
| TIMEOUT_SECS | `--timeout` | 300 |
| REPEAT | `--repeat` | 1 |
| FUNCTIONS | `--functions` | all eight |
| - | `--hal-info-file` | none (standalone override) |

## SKIP conditions

- test binaries not installed;
- build information does not list the FastCV HAL (base image);
- no selected gtest executed.

## Standalone usage

```sh
cd Runner/suites/Multimedia/OpenCV_FastCV_HAL_Validation
./run.sh --repeat 3 --functions "resize Sobel"
cat OpenCV_FastCV_HAL_Validation.res
```

Logs and build information are kept under `$PWD/results/OpenCV_FastCV_HAL_Validation`.

## Time budget and test data

`--deadline` / `DEADLINE_SECS` (default 720) bounds the whole run so the LAVA definition stays under the CI budget; each gtest run is capped to the time left, and functions not started when it is used up are reported as SKIP with that reason (Stability stops after the last complete iteration).

Gtests whose body throws "Can't find required data file" (opencv_extra test data not installed, see `--testdata`) cannot run their check; they are excluded and counted in the log. Any other failing test still FAILs, and a function whose selected tests all need data is SKIP.
