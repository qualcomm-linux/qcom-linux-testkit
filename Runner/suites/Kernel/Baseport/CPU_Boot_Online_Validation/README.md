# CPU_Boot_Online_Validation

Validate first online transitions for CPUs excluded by maxcpus at boot.

The test uses image-provided tools (awk, grep, sed, taskset, cmp, sort) and
never installs packages. Boot history comes from `journalctl -k -b`, falling
back to `dmesg`.
Missing optional evidence produces SKIP, an observed
mismatch or malformed evidence produces FAIL. Logs are retained under
`results/CPU_Boot_Online_Validation/run-*` and the result is `CPU_Boot_Online_Validation.res` in the working directory.

Run `./run.sh --help` for options. Present and online CPUs are discovered at
runtime, every present CPU excluded at boot is tested without a fixed CPU limit.

| Option | Default | Purpose |
| --- | --- | --- |
| `--exercise` | `0` | Set 1 only on an isolated fresh boot with maxcpus=N |

Run this test first on a separate isolated Arm64 boot with `maxcpus=N`, where N
is below the present CPU count. For example, `maxcpus=1` leaves the other present
CPUs for the test to start. Set that argument through the image or lab boot
configuration before booting, not in the test's shell command. The runner does
not modify boot configuration or reboot the target. Ordinary offline/online
hotplug after a normal boot cannot prove first startup.

Selecting the LAVA definition now passes `--exercise 1`. An explicit YAML
`EXERCISE: "0"` skips, while direct execution still requires `./run.sh --exercise 1`.
Boot restrictions remain mandatory even with exercise enabled. The LAVA PR
and meta-qcom jobs boot the UKI with its built-in command line, which has no
`maxcpus`, so there the test skips with the detected masks before touching any
CPU. A job that needs this coverage must boot with `maxcpus=N` on the kernel
command line, for example through an image or UKI built with that argument. The console shows
the boot arguments, present/online masks, selected CPUs and affinity execution
proof. Keep this definition out of the unrestricted consolidated job, which must
boot all CPUs for its other tests.

The test restores initially offline CPUs, so a rerun can no longer prove first
startup and skips. Kernel capability conflicts remain failures with evidence,
they are not retried into PASS. `nr_cpus` is a different hard limit and does not
replace `maxcpus`.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
