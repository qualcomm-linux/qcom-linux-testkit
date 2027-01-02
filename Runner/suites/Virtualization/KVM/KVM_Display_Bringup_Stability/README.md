# KVM_Display_Bringup_Stability

Base build. Repeats the display-with-KVM-guest check for ITERATIONS rounds and asserts no round FAILs, at least one round PASSes (executed with an observable display), no kvm_vcpu_exit.py client is left behind and the suite's open fds do not grow. Process count and MemAvailable are reported only (system-wide, not gated).

SKIPs without a connected display or KVM, or when every round SKIPs (for example the display interrupt counters do not move, so presenting cannot be judged).

## Standalone usage

    ./run.sh [--iterations 5] [--guest-seconds 20] [--stall-seconds 10] [--connector NAME]

YAML params map one to one to these options. Result: `KVM_Display_Bringup_Stability.res`.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
