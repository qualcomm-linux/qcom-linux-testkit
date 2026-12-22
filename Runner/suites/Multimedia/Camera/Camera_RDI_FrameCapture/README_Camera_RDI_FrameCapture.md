# Camera RDI Frame Capture Test

This test validates functional camera RDI (Raw Dump Interface) pipelines by:

- Dynamically detecting all camera pipelines using `media-ctl`
- Parsing valid RDI pipelines with a Python helper script
- Streaming frames using `yavta` from detected working pipelines
- Supporting manual override of video format and frame count

## 📁 Test Directory Structure

```
Camera_RDI_FrameCapture/
├── run.sh
├── README_Camera_RDI_FrameCapture.md

```

## 🧠 How It Works

1. Selects media character devices bound to `qcom-camss` through sysfs
2. Dumps the topology to a temporary file
3. Parses pipeline details using `parse_media_topology.py`
4. For each detected pipeline:
   - Applies correct media-ctl `-V` and `-l` configuration
   - Sets V4L2 controls pre-/post-streaming via `yavta`
   - Attempts frame capture using `yavta`
5. Logs PASS/FAIL/SKIP per pipeline
6. Generates a `.res` file with final test result

## ⚙️ Dependencies

Make sure the following tools are available in the target filesystem:

- `media-ctl`
- `yavta`
- `v4l2-ctl`
- `python3`

On APT-based Debian and Ubuntu targets, missing camera utilities are recovered
through the shared package provider. The `yavta` command is supplied by the
`yavta` package, while `media-ctl` and `v4l2-ctl` are supplied by `v4l-utils`.
The provider refreshes package metadata before installing missing packages.
Other images continue to use their configured provider or image-provided
commands and skip cleanly when recovery is unavailable.

- Python camera pipeline parser (see `utils/camera/parse_media_topology.py`)
- Kernel module: `qcom_camss`
- Required DT nodes for `camss`, `isp`, or `camera` compatible strings

## 🧪 Usage

```sh
./run.sh [--format <fmt1,fmt2,...>] [--frames <count>] [--help]
```

### Examples:

- Auto-detect and capture 10 frames per working RDI pipeline:
  ```sh
  ./run.sh
  ```

- Force UYVY format and capture 5 frames:
  ```sh
  ./run.sh --format UYVY --frames 5
  ```

- Comma-seperated list of V4L2 formats to attempt per pipeline
  ```sh
  ./run.sh --format SRGGB10P,YUYV,UYVY --frames 5
  ```

## 📦 Output

- Captured frame files: `frame-#.bin` in current directory
- Result summary: `Camera_RDI_FrameCapture.res`
- Detailed logs through `functestlib.sh`-based `log_info`, `log_pass`, etc.

## ✅ Pass Criteria

- At least one pipeline successfully captures frames
- Logs include `"Captured <n> frames"` for at least one working video node

## ❌ Fail/Skip Criteria

- If pipeline configuration fails or no frames captured, it is marked FAIL
- Expected sensors come from the device tree media graph: every enabled node
  whose `remote-endpoint` links to a CAMSS endpoint. No SoC, bus, sensor or
  module names are hardcoded, so new targets and sensors need no script change
- An expected sensor is marked FAIL when no device was created for its node
  (the parent controller is reported), when its device has no bound driver,
  or when it is bound but missing from the CAMSS media graph. This applies
  even when another sensor pipeline passes
- An unbound sensor is explained from sysfs: `waiting_for_supplier`, each
  supplier link and whether that supplier has a driver, and whether a module
  alias matches the device modalias and that module is loaded. It is reported
  as a blocked probe, a missing driver, an unloaded module, or a probe failure
- If no working pipelines are found or prerequisites are unmet, test is SKIPPED.
  A loaded sensor module alone does not count as an attached sensor. Each
  linked node is logged with `[SENSOR]` and matching kernel errors with
  `[dmesg]`. On a sensor fault, recent kernel lines from the sensor, its
  module and its bus controller driver are logged with `[SENSOR-KLOG]`,
  including bus timeouts and missing supplies, and readable debugfs state with
  `[ASYNC]` (pending V4L2 async subdevices) and `[DEFERRED]` (deferred probes).
  debugfs is never mounted by the test. TPG routes are covered by
  `Camera_TPG_RDI_FrameCapture`.

## 🧼 Cleanup

Temporary files created:
- `/tmp/v4l2_camera_RDI_dump_topo.*`
- `/tmp/v4l2_camera_RDI_dump_pipelines.*`

They are auto-removed at the end of the test.

## 📝 Notes

- The test is dynamic and supports multiple pipelines per board
- Python script only outputs **valid** working pipelines (validated via `v4l2-ctl`)
- `run.sh` is robust, CI-ready, and skips flaky or unsupported configurations gracefully

---

© Qualcomm Technologies, Inc. – All rights reserved
