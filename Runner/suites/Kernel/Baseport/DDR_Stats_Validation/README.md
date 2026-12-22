# DDR_Stats_Validation

Validates the Qualcomm DDR statistics interface exported by the `qcom_stats`
driver (`drivers/soc/qcom/qcom_stats.c`) at `<debugfs>/qcom_stats/ddr_stats`.

## What is checked

- The runtime device tree has an enabled `qcom,rpmh-stats` node, the stats
  layout that carries DDR statistics, and its platform device is bound to
  `qcom_stats`. A modular driver is loaded when needed and unloaded afterwards.
- `ddr_stats` exists. It is created only when the always-on processor
  firmware publishes the DDR stats magic key, so a missing file on a bound
  driver means the firmware does not support it and is reported as SKIP.
- Two reads `--interval-seconds` apart contain only well-formed
  `DDR LPM Stat` and `DDR Freq` entries.
- No LPM or frequency counter or duration decreases, and no entry disappears.
- Frequency residency advances during the interval, and when the Arm timer
  rate is in the device tree or the kernel log, the residency added is not
  larger than the elapsed time. Both checks need the `qcom,qmp` property on
  the stats node: each read then asks the always-on processor to sync the
  durations. Without it residency is published when DDR changes frequency,
  so when the interval saw no publication the test runs a 5 s memory load
  and waits up to 15 s for one. No publication is a FAIL naming the
  device-tree change that enables freqsync when an AOSS QMP node exists, and
  a SKIP when the SoC has none, and its message compares the median
  interconnect DDR vote of the interval with that of the load (sampled once a
  second). The load uses lmbench `bw_mem` when the image
  has it, without timer calibration (`ENOUGH`, default 100000 us or
  `MEMORY_LOAD_LMBENCH_ENOUGH`, `TIMING_O=0`, `LOOP_O=0`), else `dd`, and a
  load worker that fails is a FAIL. A publication
  under load only proves residency was published: the result names the
  number of DDR frequencies it covers, and the elapsed-time bound is reported
  as SKIP, because the sample before the load may be stale. Firmware that publishes only DDR LPM entries, with no
  frequency entries, also reports the residency checks as SKIP.
- The `qcom_stats/ddr` sleep counters, when present, do not go backwards.
- The kernel logs no `qcom_stats` or `qcom_aoss_qmp` errors (for example a
  freqsync the always-on processor did not ack) and no fault through these
  drivers during the test.

LPM entry counts are reported but not required to advance, since DDR low-power
modes depend on system activity.

## Results

- PASS: all checks above hold.
- SKIP: no DDR statistics interface (no `qcom,rpmh-stats` node, an RPM or
  SDM845 stats layout without DDR stats, firmware that does not publish
  `ddr_stats`, or debugfs unavailable). Use `--required 1` to report these as
  FAIL.
- FAIL: unbound driver, malformed content, counters going backwards, or, with
  `qcom,qmp`, residency not advancing or exceeding the elapsed time. Without
  `qcom,qmp` but with an AOSS QMP node, residency never published.

Evidence is stored under `./results/DDR_Stats_Validation/run-*`.

## Usage

Run as root, from any directory:

```sh
./run.sh
./run.sh --interval-seconds 30 --required 1
```

Yocto, Debian, Ubuntu and CentOS use image-provided tools and no packages are
installed. The test needs debugfs; it mounts debugfs on `/sys/kernel/debug`
when needed and unmounts it afterwards.
