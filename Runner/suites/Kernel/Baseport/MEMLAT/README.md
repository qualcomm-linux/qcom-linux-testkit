# MEMLAT

Validates that the memory votes that follow the CPUs rise under a
memory-latency-bound load. Two paths are supported:

- SCMI memlat (`drivers/devfreq/scmi-qcom-memlat-devfreq.c`): devfreq devices
  with the `remote` governor (for example `ddr`, `llcc`, `ddr-qos`) whose
  `cur_freq` is read back from the CPUCP firmware.
- CPU OPP bandwidth votes (`qcom-cpufreq-hw`): the `cpuN` request rows in
  `<debugfs>/interconnect/interconnect_summary`.

## What is checked

- The idle baseline is sampled 15 times, once a second, with every CPUFreq
  policy capped at `cpuinfo_min_freq`. The cap is then restored, and the
  votes and each policy's `scaling_cur_freq` are sampled once a second under
  lmbench `lat_mem_rd` on every online CPU (`bw_mem` or `dd` as a bandwidth
  fallback, which is logged). lmbench workers run with `TIMING_O=0`,
  `LOOP_O=0` and `ENOUGH` (the timed interval, 100000 us unless `ENOUGH` or
  `MEMORY_LOAD_LMBENCH_ENOUGH` is set in the environment), so each run skips
  the CPU-only timer calibration that would leave memory idle between runs;
  the logged tool shows the interval.
- Every memlat devfreq device gets its own result from `keyed_samples_rise`:
  - PASS when its load median is above its idle range (the nearest-rank 90th
    percentile of the idle samples, which ignores the single highest idle
    sample), or when its load median is at its top available frequency
    while its idle median is below it.
  - FAIL when its idle median is at its top frequency although the baseline
    ran with every CPUFreq policy capped at `cpuinfo_min_freq`: the memlat
    maps tie each memory level to the CPU frequency, so the vote is stuck.
    SKIP when its idle median is at its top and the cap could not be
    applied, or the bus lists a single frequency.
  - SKIP when a two-level boost bus (such as `ddr-qos`, levels 1 and 100)
    stayed at its base level, no CPUFreq policy had its load median at its
    `cpuinfo_max_freq`, and the `ddr` bus load median did not reach its top
    frequency. The firmware raises the boost bus only above a per-monitor CPU
    frequency threshold, which the kernel does not expose. Each monitor
    raises its top `ddr` level at that same threshold, so a `ddr` bus held at
    its top (load median at the top, from an idle median below it) shows that
    the threshold was crossed, and the flat boost bus is then a FAIL. The
    result lists each policy's load median and maximum `scaling_cur_freq`.
  - FAIL otherwise, including when only another bus rose, and under a
    `bw_mem` or `dd` fallback load, which the result names: a streaming load
    stalls on memory too.
- On the CPU OPP path, each `cpuN` consumer must raise the load median of at
  least one of its paths above its idle range. A flat OPP table, or a
  baseline that could not be capped, is a SKIP.
- A CPUFreq limit that cannot be restored, a failed load worker and memlat or
  CPUFreq errors logged during the test are a FAIL.

Evidence is stored under `./results/MEMLAT/run-*`.

## Usage

Run as root, from any directory:

```sh
./run.sh
./run.sh --load-seconds 20
```

Yocto, Debian, Ubuntu and CentOS use image-provided tools and no packages are
installed.
