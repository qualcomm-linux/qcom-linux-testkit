Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# CoreSight Multi Sink Reset

Checks CoreSight sysfs sink selection with two sinks selected at once, and
that a reset during active tracing clears both.

When a sysfs source is enabled, the driver builds its path to the first
selected sink found depth-first along the output ports. With an ETF and an
ETR both selected on one path, the ETF captures; an ETF between the source
and a picked ETR passes trace on in hardware FIFO mode. The test works out
which sink the driver should pick from the sysfs topology and checks the
TMC registers against it.

The active source is the STM when it accepts writes, streamed through one
open `/dev/stm0` file, or else a CPU trace source whose CPU runs a pinned
busy loop. `--source` selects one. At least two readable TMC sinks must be
reachable from it.

Each round goes over every pair of reachable sinks, in sequential order or
shuffled with `--order random` (the seed is logged, `--seed` repeats a run;
random order also swaps which sink of a pair is selected first). Per pair:

1. select both sinks and enable the source, all must read back 1;
2. start the activity and let it run for a second;
3. the picked sink's TMC must capture (`mgmt/ctl` TraceCaptEn set) in
   circular buffer or software FIFO mode; the other must be idle or in
   hardware FIFO mode, acting as a link;
4. reset while the source is active: disable every source, then deselect
   every sink;
5. every control must read back 0 and no TMC may still capture;
6. stop the activity.

The rounds stop at the first failing pair and report it. After the rounds,
each pair is captured once more with both sinks selected: the source's trace
ID must carry data in the picked sink and none in the other.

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
  source on a schedulable CPU, with paths to two readable TMC sinks.

## Usage

```sh
./run.sh
./run.sh --rounds 50 --order random
./run.sh --order random --seed 1734771234 --source etm0
```

| Option | Default | Meaning |
|---|---|---|
| `--rounds N` | 10 | Rounds over every sink pair |
| `--order sequential\|random` | sequential | Pair order per round |
| `--seed N` | from the clock | Seed for random order |
| `--source NAME` | STM, else the first CPU source | Active source |
| `--stm-messages N` | 200 | STM messages in each final capture |
| `--max-file-growth N` | 256 | Allowed file handle growth |
| `--max-slab-growth-kb N` | 16384 | Allowed unreclaimable slab growth |
| `--max-kernel-growth-kb N` | 65536 | Allowed kernel memory growth |
| `--max-task-growth N` | 32 | Allowed task count growth |

The YAML parameters `ROUNDS`, `ORDER`, `SEED`, `SOURCE` and `STM_MESSAGES`
map to these options. Evidence, including `cycles.tsv` and the failing pair's
TMC register readings, is kept under `results/CoreSight-Multi-Sink-Reset/`.
