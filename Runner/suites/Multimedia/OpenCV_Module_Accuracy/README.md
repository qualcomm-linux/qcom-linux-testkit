# OpenCV_Module_Accuracy

Requirement: PR78020 (OpenCV module accuracy). Base image with the OpenCV
`opencv_test_<module>` gtest binaries installed. Shared logic is in
`Runner/utils/lib_opencv.sh`.

Level: functional. Runs the accuracy gtest binary of each of the 35 OpenCV
modules (imgcodecs, highgui, videoio, video, videostab, calib3d, features2d,
flann, ml, photo, stitching, gapi, bgsegm, bioinspired, fuzzy, img_hash,
intensity_transform, line_descriptor, optflow, phase_unwrapping, quality, rapid,
reg, rgbd, saliency, sfm, shape, stereo, structured_light, tracking,
xfeatures2d, ximgproc, xphoto, imgproc, core) and emits one `OpenCV_<module>`
testcase per binary in `OpenCV_Module_Accuracy_modules.res`.

core and imgproc are by far the longest binaries and do not fit one 20-minute
LAVA test definition with the other modules. opencv_test_core needs 1204 s on
4x Cortex-A53 (qrb2210-rb1), 1476 s on a board whose CPUs run at their lowest
OPP (sm8750-mtp) and 89-318 s elsewhere; opencv_test_imgproc needs up to 411 s.
The other 33 modules need about 30 s together. The LAVA definitions are therefore
split, all running this `run.sh`:

| Definition | `BIN_LIST` | `SHARD` | `TIMEOUT_SECS` / `MAX_SECS` | Testcases |
| --- | --- | --- | --- | --- |
| `OpenCV_Module_Accuracy.yaml` | the 33 other modules | - | 600 / 840 | `OpenCV_<module>`, suite `OpenCV_Module_Accuracy` |
| `OpenCV_Module_Accuracy_imgproc.yaml` | imgproc | - | 900 / 900 | `OpenCV_imgproc`, suite `OpenCV_Module_Accuracy_imgproc` |
| `OpenCV_Module_Accuracy_core_<K>of3.yaml` (K = 1, 2, 3) | core | K/3 | 900 / 900 | `OpenCV_core_shard<K>of3`, suite `OpenCV_Module_Accuracy_core_<K>of3` |

`--shard K/N` uses gtest's own sharding (`GTEST_TOTAL_SHARDS=N`,
`GTEST_SHARD_INDEX=K-1`): test number i runs in shard i mod N, so a long block
of consecutive tests (core `Core_AddMixed/ArithmMixedTest.accuracy/*`) is spread
over all shards. The three core definitions together run every core test once.
The tests are split evenly, their time is not: on sm8750-mtp the three shards took
81, 524 and about 575 s, all within the 900 s timeout.

Per module: PASS when the binary exits 0 with a positive `PASSED` summary and no
`FAILED` line, or, for core and imgproc without testdata, when every failed test is
data-attributed (see Data modules below); FAIL on a FAILED test, crash, timeout (rc 124), SIGKILL before the
timeout (rc 137, with the kernel OOM lines) or missing summary; SKIP
with an exact reason when the binary is not installed, when the module needs
opencv_extra data (`--data-modules`) and `OPENCV_TEST_DATA_PATH` is unset, when
no test matched the filter or when every selected test was skipped by gtest.
The suite PASSes with at least one passing module and no FAIL, and SKIPs when no
module executed (for example an image without OpenCV test binaries). The default
filter `-tracking_GOTURN.GOTURN/*` excludes the network-dependent GOTURN case.
The console prints "executed X of N requested modules" and a WARN when modules
SKIP. `--max-secs N` (YAML `MAX_SECS`, default 840) stops starting modules once the budget is used; a module the budget left unrun or cut short is a FAIL with the reason on the console, never a SKIP. `--min-pass N` (YAML `MIN_PASS`, default unset) FAILs the suite when fewer
than N modules pass, to catch a packaging regression that drops binaries.

## Standalone usage
```
./run.sh [--bin-list "core imgproc"] [--build-dir DIR] [--testdata DIR]
         [--data-modules "..."] [--filter PATTERN] [--timeout SEC]
         [--repeat N] [--shuffle [0|1]] [--seed N] [--min-pass N] [--max-secs N] [--args "..."] [--log-dir DIR]
         [--shard K/N] [--res-suffix NAME] [--highgui-gui auto|1|0]
```
Logs and the per-module table are under `./results/OpenCV_Module_Accuracy[_NAME]`.
`--res-suffix NAME` writes `OpenCV_Module_Accuracy_NAME.res` and
`OpenCV_Module_Accuracy_NAME_modules.res`, so each split definition publishes its own results.
The YAML parameters map one-to-one to these options. `OpenCV_Module_Accuracy.yaml`
sets `BIN_LIST` to the 33 modules other than imgproc and core, and the split
definitions set `BIN_LIST`, `SHARD`, `TIMEOUT_SECS` and `MAX_SECS` (table above); the
other defaults are those of `run.sh`. A standalone `./run.sh` with no `--bin-list`
runs all 35 modules, core and imgproc last, in one 840 s budget: on a slow target
(core alone takes about 1200 s on 4x Cortex-A53) pass `--max-secs` and `--timeout`
above that, or run core with `--shard K/3` as LAVA does.

Data modules: `core` and `imgproc` are not in the default data-module list, because most
of their gtests need no external data. Without testdata they still run. When gtest
finishes normally (rc 0 or 1, summary present) and every failed test is accounted for
by a "Can't find required data file" or imread "can't open/read file" message in its
own block before any assertion failure ("<file>:<line>: Failure"), or is one of the known
data tests below, those tests are not evaluated rather than failed: the module PASSes on
the tests that ran and names the data tests left out (`OPENCV-NOT-EVALUATED` lines,
bounded to 30, and the count in the reason); it SKIPs when no test passed. Any other
failure, a crash, a kill or a timeout stays a FAIL; the `OPENCV-DIGEST` lines then show
the failed tests counted by the same rule, and the reason names the first of them. An empty `--data-modules` uses the single default list in
`Runner/utils/lib_opencv.sh`.

## Known data tests and window tests

- Without `OPENCV_TEST_DATA_PATH`, a core or imgproc module whose every failed
  test either prints "Can't find required data file" or is one of the tests that
  read opencv_extra through `get_data_path()` (`Core_InputOutput.filestorage_base64_basic_*`,
  `Core_globbing.accuracy`, `Samples.findFile`, and imgproc `Drawing.fromJava_getTextSize`,
  which measures the opencv_extra Rubik Italic font that the 5.1.0 test only registers from
  testdata) PASSes on the tests that ran, with the data tests named as not evaluated.
  Any other failed test keeps the module FAIL, and with testdata all stay FAIL.
- `Highgui_GUI.*` opens windows. With `DISPLAY` or `WAYLAND_DISPLAY` set it runs and a crash
  (rc=139 was seen in LAVA job 759419) is a FAIL. Without a display it is excluded and the
  console prints "Highgui_GUI.* NOT RUN". `--highgui-gui 1` (YAML `HIGHGUI_GUI`, default `auto`) forces it, `0` excludes it; `OCV_HIGHGUI_GUI` in the environment sets the default.
- `--max-secs` is a whole-run budget: every module gets min(`--timeout`, remaining budget); a
  module with under 5 s of budget left is not run and FAILs with a "time budget ... used up"
  reason. A module cut short by the capped timeout (below `--timeout`) is a timeout FAIL whose
  reason adds "capped by the --max-secs budget, module incomplete"; a timeout at the full
  `--timeout` is a FAIL. A budget that is too small therefore shows as a FAIL, never as a
  SKIP. Modules not run or cut are named in the final warning and the table.
