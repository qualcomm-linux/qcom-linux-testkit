# OpenCV_Module_Stability

Requirement: PR78020 (OpenCV module accuracy). Base image with the OpenCV
`opencv_test_<module>` gtest binaries installed. Shared logic is in
`Runner/utils/lib_opencv.sh`.

Level: stability. `--max-secs` (default 840) stops before an iteration that would pass the CI budget; the verdict reports the iterations completed.

Level: stability. Runs the selected modules (default flann, img_hash, rapid, saliency, videostab, phase_unwrapping: no
external data, core and imgproc stay selectable) for `--iterations` passes (default 3), each with
`--gtest_repeat=2 --gtest_shuffle --gtest_random_seed=12345`. Every iteration
must PASS, with the same executed and passed test counts as iteration 1, and no
`opencv_test_*` process may remain afterwards. MemAvailable before and after is
printed for diagnosis and is not a gate (system-wide counter). Missing binaries
or data are reported as SKIP with the reason; the suite SKIPs when nothing ran.

## Standalone usage
```
./run.sh [--iterations N] [--max-secs N] [--bin-list "core imgproc"] [--build-dir DIR]
         [--testdata DIR] [--repeat N] [--shuffle 0|1] [--seed N] [--timeout SEC]
```

A module that PASSed in an earlier iteration and SKIPs later FAILs the suite, and so does a time budget that allows fewer than 2 iterations when `--iterations` is 2 or more.
