Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Memory_Dump_Crash_Capture

Validates that a kernel panic is captured as a crash dump with the Memory Dump
V2 table registered (`drivers/firmware/qcom/memory_dump_v2.c`, enabled by the
debug distribution through `qcom_debug.config`).

`--phase arm` (default):

- needs root and a writable `/proc/sysrq-trigger`, otherwise it reports SKIP;
- reports SKIP when the kernel does not enable `CONFIG_QCOM_MEMORY_DUMP_V2`
  and `CONFIG_QCOM_MEMORY_DUMP_DEV` (FAIL with `--required 1`);
- requires the `msm_mem_dump` device to exist and be bound to its driver, and
  no Memory Dump V2 set-up failure in the kernel log;
- records the CPUSS register dump configuration when the SoC has one;
- requires crash dumps to be enabled, switching `download_mode` to `full`
  when it is `off`;
- selects a warm reset for the panic restart through `/sys/kernel/reboot/mode`
  when the kernel requests a cold one (the default). `qcom_scm` keeps crash
  dump mode only across a warm reset, so a cold reset boots Linux again
  without a dump;
- sets `kernel.panic` to `--panic-timeout`, writes a marker to the kernel
  log, records the pending panic and reports PASS.

`--phase trigger` runs after the arm result was published and panics in the
foreground. It does nothing when the arm phase did not pass or the target
already reset, and keeps its own `Memory_Dump_Crash_Capture-trigger.res`, so
the published arm result stays intact. The YAML runs it as its last step, so
the crash happens inside the test action whatever job runs the definition.

The panic leaves the target in crash dump mode. The dump is collected and
checked by the host: in LAVA the `ramdump` result decides the suite result,
and the arm PASS only means the dump was set up and the panic triggered. The
target needs a power cycle afterwards. No fallback reboot is done by default,
because a reboot would not produce a dump.

## Job requirements

Any LAVA job that runs this definition, from this repository's CI, meta-qcom
lava-test-plans or a qcom-next pipeline, needs:

- the target's QDL boot with `ramdump: true`, so LAVA collects the dump at
  teardown and records the `ramdump` result;
- this definition as the last test action, with a short timeout and
  `skip: true`, because the test shell does not end after the panic and the
  action only ends when its timeout expires;
- the `ramdump` result, not the arm result alone, to decide the verdict.

`--phase verify` only applies when the target was booted into Linux again
after the dump. It requires a new boot ID and `download_mode` back at the
kernel command line default.

`Memory_Dump_CPUSS_Table_Validation` and
`Memory_Dump_CPUSS_Register_Config_Validation` check the same set-up without
crashing the target.

## Usage

```sh
./run.sh --phase arm
./run.sh --phase trigger
```

| Option | Default | Meaning |
|---|---|---|
| `--phase` | `arm` | `arm`, `trigger` or `verify` |
| `--state-dir` | `./results/Memory_Dump_Crash_Capture/state` | State shared by the phases |
| `--panic-timeout` | `5` | `kernel.panic` seconds before the reset into crash dump mode |
| `--required` | `0` | `1` fails when Memory Dump V2 is not enabled |
| `--fallback-reboot` | `0` | `1` reboots when arm does not panic |

The YAML declares `testkit: reboot: mode: crashdump`, which makes the LAVA CI
run the arm phase last in a job whose boot collects the ramdump.

Evidence is written to `./results/Memory_Dump_Crash_Capture/run-*` and the
result to `./Memory_Dump_Crash_Capture.res`.
