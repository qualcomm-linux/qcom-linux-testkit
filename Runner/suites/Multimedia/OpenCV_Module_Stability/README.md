# OpenCV_Module_Stability

Requirement: PR78020 (OpenCV module accuracy). Base image with the OpenCV
`opencv_test_<module>` gtest binaries installed. Shared logic is in
`Runner/utils/lib_opencv.sh`.

Level: stability. `--max-secs` (default 840) stops before an iteration that would pass the CI budget; fewer completed
iterations than `--iterations` FAIL with the count completed, never SKIP. Runs the selected modules (default flann, img_hash, rapid, saliency, videostab, phase_unwrapping: no
external data) for `--iterations` passes (default 3), each with
`--gtest_repeat=2 --gtest_shuffle --gtest_random_seed=12345`. core and imgproc stay
selectable, but one core run repeats a pass of 89 s to about 1500 s (1204 s on 4x Cortex-A53,
1476 s on sm8750-mtp) twice, above the default `--timeout` 900 on slow targets: raise `--timeout`
above two passes and `--max-secs` above `--iterations` times that, or use the Accuracy shards.
Without testdata each repeat block of a core/imgproc test is judged on its own: a test counts as
not evaluated only when none of its failed blocks is a real failure. Every iteration
must PASS, with the same executed and passed test counts as iteration 1, and no
`opencv_test_*` process may remain afterwards. MemAvailable before and after is
printed for diagnosis and is not a gate (system-wide counter). Missing binaries
or data are reported as SKIP with the reason; the suite SKIPs when nothing ran.

## Standalone usage
```
./run.sh [--iterations N] [--max-secs N] [--bin-list "core imgproc"] [--build-dir DIR]
         [--testdata DIR] [--repeat N] [--shuffle 0|1] [--seed N] [--timeout SEC]
         [--highgui-gui auto|1|0]
```

A module that PASSed in an earlier iteration and SKIPs later FAILs the suite, and so does a time budget that completes fewer than `--iterations` iterations.
