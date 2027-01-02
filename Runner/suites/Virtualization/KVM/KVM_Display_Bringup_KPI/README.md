# KVM_Display_Bringup_KPI

Base build. Measures the display interrupt rate (irq/s, median/min/max over SAMPLES windows) idle and with a KVM guest looping; optional goal MIN_RATIO_PCT of the idle rate.

SKIPs without a connected display, KVM or any display interrupt line.

The suite runs the same frame source as the validation suite (modetest page
flip or weston-simple-shm) during both phases; zero rate with a running frame
source is FAIL, SKIP only when no frame source can be started.

## Standalone usage

    ./run.sh [--samples 5] [--window-seconds 4] [--min-ratio-pct N]

YAML params map one to one to these options. Result: `KVM_Display_Bringup_KPI.res`.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
