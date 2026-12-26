# OpenCV FastCV HAL KPI

Image overlay build required. Runs `opencv_perf_core` and `opencv_perf_imgproc`
for the HAL-dispatched functions (arithm, convertTo, resize, warpAffine,
GaussianBlur, Sobel, threshold, remap) with `--perf_impl=plain` and `SAMPLES`
(default 10) samples. OpenCV perf performs its own warm-up per case. The
PERFSTAT median (ms) of every matching case is printed as one row per case
(function, binary, case name, median) and written to
`results/OpenCV_FastCV_HAL_KPI/kpi.csv`. The per-function PASS line adds the
median, min and max across cases for information only.

PASS when a measurement with PERFSTAT data completed; FAIL for a failed or
data-less perf run, or when the optional `--max-median-ms` goal (`MAX_MEDIAN_MS`, applied to each case) is exceeded
(no default goal). SKIP: binaries missing, no FastCV HAL in build information or no `opencv_version`,
filters matched no perf case.

## Standalone usage

```sh
cd Runner/suites/Multimedia/OpenCV_FastCV_HAL_KPI
./run.sh --samples 10 --max-median-ms 50
cat OpenCV_FastCV_HAL_KPI.res
```

## Time budget and test data

`--deadline` / `DEADLINE_SECS` (default 600) bounds the whole run so the LAVA definition stays under the CI budget; each gtest run is capped to the time left, and functions not started when it is used up are reported as SKIP with that reason (Stability stops after the last complete iteration).

Gtests whose body throws "Can't find required data file" (opencv_extra test data not installed, see `--testdata`) cannot run their check; they are excluded and counted in the log. Any other failing test still FAILs, and a function whose selected tests all need data is SKIP.
