# DDR_Stats_Concurrent_Read_Validation

Validates concurrent readers of the Qualcomm DDR statistics exported by the
`qcom_stats` driver (`drivers/soc/qcom/qcom_stats.c`) while a memory bandwidth
load changes the DDR vote. Each read of `<debugfs>/qcom_stats/ddr_stats`
copies the always-on processor's message RAM records, and on SoCs whose stats
node has `qcom,qmp` it first sends a `freqsync` request through the AOSS QMP
mailbox, which serializes concurrent readers on the QMP transmit lock.

## What is checked

- The `qcom,rpmh-stats` node is bound to `qcom_stats` and `ddr_stats` exists
  (the same discovery as `DDR_Stats_Validation`).
- `--readers` workers start together and read `ddr_stats` plus the SoC sleep
  stats (`ddr`, `aosd`, `cxsd`, when present) every `--read-interval` seconds
  for `--duration` seconds, while `--load-workers` memory bandwidth workers run.
- Every read of every reader is well-formed, and no LPM or frequency count or
  duration, and no sleep count or accumulated duration, is lower than the same
  reader's previous read. Each reader must complete at least two reads.
- A read taken after all readers finished is not behind the last read of any
  reader.
- With freqsync, frequency residency advances over the run by no more than
  the elapsed time. Without it, the published residency is only logged.
- The `qcom_stats` driver binding is unchanged and the kernel logs no
  `qcom_stats` or AOSS QMP errors (for example `ucore did not ack channel`).

## Usage

```sh
./run.sh [--readers N|auto] [--duration S] [--read-interval S] [--load-workers N|auto] [--required 0|1]
```

The LAVA definition exposes `DDR_READERS`, `DURATION`,
`DDR_READ_INTERVAL`, `DDR_LOAD_WORKERS` and `REQUIRED`. Evidence, including
each reader's last sample and any regressed pair, is written to
`results/DDR_Stats_Concurrent_Read_Validation/` under the working directory.

## Prerequisites

Root, debugfs, a `qcom,rpmh-stats` node and always-on processor firmware that
publishes DDR statistics. A target without them reports SKIP, or FAIL with
`--required 1`.

Yocto, Debian, Ubuntu and CentOS use image-provided tools and no packages are
installed. The test mounts debugfs on `/sys/kernel/debug` when needed and
unmounts it afterwards.
