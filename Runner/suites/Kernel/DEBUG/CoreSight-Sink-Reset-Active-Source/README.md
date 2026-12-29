Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# CoreSight Sink Reset Active Source

Resets CoreSight sysfs tracing while a source is still producing trace, and
checks that the reset really stops capture and leaves the path usable.

The active source is the STM when it accepts writes (an STP policy is
created in configfs when needed), streamed through one open `/dev/stm0`
file, or else a CPU trace source (ETE or ETMv4) whose CPU runs a pinned busy
loop. `--source` selects one. Every readable TMC sink the source reaches is
exercised, or the one `--sink` names.

Each cycle, per sink:

1. select the sink (`enable_sink`) and enable the source (`enable_source`),
   both must read back 1;
2. start the activity and wait until the STM writer has written its first
   message, then let it run for a second;
3. check that the sink's TMC is capturing (`mgmt/ctl` TraceCaptEn set) in
   circular buffer or software FIFO mode, not hardware FIFO, the mode of an
   ETF acting as a link;
4. reset while the source is still active: disable every enabled source,
   then deselect every selected sink;
5. check that every control reads back 0 and that no TMC on the system still
   has TraceCaptEn set;
6. stop the activity. STM writes after the reset are rejected by the driver,
   which is expected.

The run stops at the first failing cycle of a sink and reports it. After
the cycles a fresh capture through the sink must carry the source's trace:
for the STM its trace ID carries at least the bytes written, for a CPU source
its trace ID has an alignment synchronization packet.

Across the run, file handles, slab, kernel-held memory and tasks must not
grow beyond the limits, and the kernel log must have no CoreSight fault
blocks or device errors. The TMC ready timeout some SoCs log when an ETF link
is disabled is tracked in qualcomm-linux/kernel#1726.

With a CPU trace source, every online CPU is held out of its cpuidle states
deeper than WFI for the run (`[cpuidle-held]`, `[cpuidle-restored]`), because
`coresight_pm_save()` disables the trace path from the idle task of any CPU.
Each reset cycle and capture is then a timed window, and TMC ready timeouts
alone are reported as the known high-throughput behaviour of kernel#1726, a
WARN when the captures they hit kept their trace data and a FAIL when one
lost it. With the STM every CoreSight kernel error is a FAIL, except the
ETF TMC ready timeout, which is logged as a warning for kernel#1726.

Tracing that is already active is left untouched and the test reports SKIP.

## Prerequisites

- A debug build with CoreSight (meta-qcom `DEBUG_BUILD=1`), validated on
  `distro=debug` images, and root.
- A writable STM (configfs and `CONFIG_STM_PROTO_BASIC`) or a CPU trace
  source on a schedulable CPU, with a path to a readable TMC sink.

## Usage

```sh
./run.sh
./run.sh --iterations 100 --sink tmc_etr0
./run.sh --source etm0
```

| Option | Default | Meaning |
|---|---|---|
| `--iterations N` | 20 | Reset cycles per sink |
| `--sink NAME` | every reachable TMC sink | Sink to exercise |
| `--source NAME` | STM, else the first CPU source | Active source |
| `--stm-messages N` | 200 | STM messages in the capture after the cycles |
| `--max-file-growth N` | 256 | Allowed file handle growth |
| `--max-slab-growth-kb N` | 16384 | Allowed unreclaimable slab growth |
| `--max-kernel-growth-kb N` | 65536 | Allowed kernel memory growth |
| `--max-task-growth N` | 32 | Allowed task count growth |

The YAML parameters `ITERATIONS`, `SINK`, `SOURCE` and `STM_MESSAGES` map to
these options. Evidence, including `cycles.tsv` and the failing cycle's TMC
register readings, is kept under `results/CoreSight-Sink-Reset-Active-Source/`.
