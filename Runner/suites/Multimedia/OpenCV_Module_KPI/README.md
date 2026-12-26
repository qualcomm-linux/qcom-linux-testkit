# OpenCV_Module_KPI

Requirement: PR78020 (OpenCV module accuracy). Base image with the OpenCV
`opencv_test_<module>` gtest binaries installed. Shared logic is in
`Runner/utils/lib_opencv.sh`.

Level: kpi. `--max-secs` (default 840) bounds the definition under the CI budget: measuring stops with the samples taken so far, noted in the result.

Level: kpi. Workload: the accuracy gtests of each selected module (default flann, img_hash, rapid, saliency, videostab, phase_unwrapping:
no opencv_extra data; core and imgproc run for ~4 min per pass and stay selectable) on the installed build. After `--warmup` discarded runs (default
1), `--samples` runs (default 3) are timed; min, median, max wall seconds (10 ms resolution from /proc/uptime), test
count and tests per second go to the console and
`results/OpenCV_Module_KPI/OpenCV_Module_KPI.csv`. `--goal-secs N` optionally
FAILs a module whose median exceeds N seconds; no goal is applied by default.
A run that does not PASS, or whose test count changes between runs, invalidates
the measurement (FAIL); missing binary or data SKIPs the module with the reason.

## Standalone usage
```
./run.sh [--samples N] [--warmup N] [--goal-secs N] [--max-secs N] [--bin-list "core"] [--build-dir DIR]
```
