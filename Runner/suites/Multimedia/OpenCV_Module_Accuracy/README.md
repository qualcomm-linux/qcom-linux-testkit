# OpenCV_Module_Accuracy

Requirement: PR78020 (OpenCV module accuracy). Base image with the OpenCV
`opencv_test_<module>` gtest binaries installed. Shared logic is in
`Runner/utils/lib_opencv.sh`.

Level: functional. Runs the accuracy gtest binary of each of the 35 OpenCV
modules (core, imgproc, imgcodecs, highgui, videoio, video, videostab, calib3d,
features2d, flann, ml, photo, stitching, gapi, bgsegm, bioinspired, fuzzy,
img_hash, intensity_transform, line_descriptor, optflow, phase_unwrapping,
quality, rapid, reg, rgbd, saliency, sfm, shape, stereo, structured_light,
tracking, xfeatures2d, ximgproc, xphoto) and emits one `OpenCV_<module>`
testcase per binary in `OpenCV_Module_Accuracy_modules.res`.

Per module: PASS when the binary exits 0 with a positive `PASSED` summary and no
`FAILED` line; FAIL on a FAILED test, crash, timeout or missing summary; SKIP
with an exact reason when the binary is not installed, when the module needs
opencv_extra data (`--data-modules`) and `OPENCV_TEST_DATA_PATH` is unset, when
no test matched the filter or when every selected test was skipped by gtest.
The suite PASSes with at least one passing module and no FAIL, and SKIPs when no
module executed (for example an image without OpenCV test binaries). The default
filter `-tracking_GOTURN.GOTURN/*` excludes the network-dependent GOTURN case.
The console prints "executed X of N requested modules" and a WARN when modules
SKIP. `--max-secs N` (YAML `MAX_SECS`, default 840) stops starting modules once the budget is used; remaining modules SKIP "time budget" with the reason on the console. `--min-pass N` (YAML `MIN_PASS`, default unset) FAILs the suite when fewer
than N modules pass, to catch a packaging regression that drops binaries.

## Standalone usage
```
./run.sh [--bin-list "core imgproc"] [--build-dir DIR] [--testdata DIR]
         [--data-modules "..."] [--filter PATTERN] [--timeout SEC]
         [--repeat N] [--shuffle [0|1]] [--seed N] [--min-pass N] [--max-secs N] [--args "..."] [--log-dir DIR]
```
Logs and the per-module table are under `./results/OpenCV_Module_Accuracy`.
The YAML parameters map one-to-one to these options with the same defaults.

Data modules: `core` and `imgproc` are not in the default data-module list, because most
of their gtests need no external data. Without testdata they still run. A FAIL is
turned into a SKIP only when every failed test is accounted for by a
"Can't find required data file" message in the log (counts are printed); any other
failure stays a FAIL. An empty `--data-modules` uses the single default list in
`Runner/utils/lib_opencv.sh`.
