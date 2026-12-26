# OpenCV FastCV HAL Stability

Image overlay build required. Repeats the per-function FastCV HAL gtests of
`OpenCV_FastCV_HAL_Validation` for `ITERATIONS` passes (default 5).

Gates: every run exits 0 with a positive PASSED summary, every iteration has
the same per-function PASS counts as iteration 1, no `opencv_test_*` process is
left behind, and after the processes exited MemAvailable has not dropped, and
SUnreclaim not grown, by more than `MEM_DROP_KB` (default 65536 kB, a ceiling for
residual loss once all test processes are gone; every sample is printed).

SKIP: binaries missing, no FastCV HAL in build information, no gtest matched.

## Standalone usage

```sh
cd Runner/suites/Multimedia/OpenCV_FastCV_HAL_Stability
./run.sh --iterations 5 --functions "resize Sobel"
cat OpenCV_FastCV_HAL_Stability.res
```

## Time budget and test data

`--deadline` / `DEADLINE_SECS` (default 720) bounds the whole run so the LAVA definition stays under the CI budget; each gtest run is capped to the time left, and functions not started when it is used up are reported as SKIP with that reason (Stability stops after the last complete iteration).

Gtests whose body throws "Can't find required data file" (opencv_extra test data not installed, see `--testdata`) cannot run their check; they are excluded and counted in the log. Any other failing test still FAILs, and a function whose selected tests all need data is SKIP.
