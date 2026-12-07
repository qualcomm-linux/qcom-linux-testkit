```
Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
```

# USB Audio Class Validation

## Overview

This shell script executes on the DUT (Device-Under-Test) and validates USB Audio Class (UAC) devices.
The test validation scope includes:
- Successful enumeration of UAC devices and display following details for each device:
  - DEVICE (USB device address), VID:PID, DRIVER, and PRODUCT string.
- Validation of ALSA integration:
  - Confirm /proc/asound/cards exists.
  - Identify ALSA cards corresponding to the UAC device.
  - Control node (`/dev/snd/controlC<N>`) exists for each such card.
  - At least one PCM playback or capture node exists for each such card, and every PCM direction advertised in `/proc/asound/pcm` has a matching `/dev/snd` node.
- Print a table of enumerated devices:

```
DEVICE    VID:PID   DRIVER            PRODUCT
--------------------------------------------------------
<dev>     <vid:pid> <snd-usb-audio>   <product>
```

---

## Prerequisites

- DUT image with the USB host stack, the `snd-usb-audio` driver, and ALSA (`/proc/asound/cards`, `/dev/snd`) available. The test does not install any packages.
- Userland tools: `grep`, `sed`, `sort`, `wc`, `tr`, `readlink`, `awk`, `dirname`. The test reports SKIP if any is missing. BusyBox versions are sufficient.
- Root permissions are not required beyond read access to `/sys`, `/proc`, and `/dev/snd`.

## Setup

- Connect USB Audio peripheral(s) to USB port(s) on DUT.
- Only applicable for USB ports that support Host Mode functionality.
- USB Audio peripherals examples: USB headset, microphone, sound card, etc.

---

## Usage

The suite sources `Runner/init_env` and `Runner/utils/functestlib.sh`, so it must be run from a complete Runner installation. Do not copy the suite directory on its own.

1. **Deploy the complete `Runner` tree (or package)** to the target device using `scp` or any preferred method.
2. **Invoke the suite from that installation**, either through the test runner or by running the suite's `run.sh` directly from within the deployed tree.

The test takes no command-line options and has no configurable defaults.

### Quick Example

Using the test runner:
```
cd Runner
./run-test.sh usb_uac
```

Running the script directly from the deployed tree:
```
cd Runner/suites/Kernel/Baseport/USB/usb_uac
./run.sh
```

### LAVA

`usb_uac.yaml` changes into the suite directory, runs `./run.sh`, and publishes `usb_uac.res` with `Runner/utils/send-to-lava.sh`.

---

## Results and Logs

- Result file: `usb_uac.res` in the directory from which `run.sh` is invoked. It contains a single line, `usb_uac <PASS|FAIL|SKIP>`.
- Reasons for the verdict are written to the console log, not to the result file.
- The script exits with status 0 regardless of verdict; consumers must read the result file.

## Cleanup

The test only reads sysfs, procfs, and `/dev/snd`. It does not change DUT state, so no cleanup is required.

---

## PASS / FAIL / SKIP Criteria

- **PASS**: At least one UAC device was detected and every detected device has an associated ALSA card with its control node and PCM node(s) present.
- **FAIL**:
  - `/proc/asound/cards` is missing (ALSA not available).
  - A detected UAC device has no mapped ALSA card.
  - A mapped card is missing its control node, or a PCM playback/capture node advertised in `/proc/asound/pcm`.
  - A mapped card has no PCM playback or capture streams.
- **SKIP**:
  - No USB Audio device is connected (optional fixture absent).
  - A required userland tool is missing.
