# BWMON

Validates that every Qualcomm bandwidth monitor (`qcom-bwmon`,
`drivers/soc/qcom/icc-bwmon.c`) raises the interconnect vote of its own path
under a memory bandwidth load.

## What is checked

- Every enabled `qcom,*-cpu-bwmon`, `*-llcc-bwmon`, `msm8998-bwmon` or
  `sdm845-bwmon` device-tree node has a platform device bound to
  `qcom-bwmon`. Its top OPP peak is read from its OPP table.
- The vote of each monitor (its request rows in
  `<debugfs>/interconnect/interconnect_summary`) is sampled once a second
  over a 15 s idle window and over a memory load on every online CPU (lmbench
  `bw_mem`, else `dd`). lmbench workers run with `TIMING_O=0`, `LOOP_O=0`
  and `ENOUGH` (the timed interval, 100000 us unless `ENOUGH` or
  `MEMORY_LOAD_LMBENCH_ENOUGH` is set in the environment), so each run skips
  the CPU-only timer calibration that would leave memory idle between runs;
  the logged tool shows the interval. The console log prints each monitor's idle
  and load vote series in sampling order, a run of N equal votes as `<vote>xN`.
- Each monitor gets its own result from `keyed_samples_rise`:
  - PASS when the load median is above the idle range (the nearest-rank 90th
    percentile of the idle samples, which ignores the single highest idle
    sample), or
    when the load median sits at the top OPP while the idle median is below
    it. A load that saturates at the top OPP cannot exceed an idle sample
    that briefly touched it.
  - SKIP when the idle median is already at the top OPP.
  - FAIL otherwise. A vote that keeps its idle noise under load is not a
    rise, so the load median is never compared with the idle minimum.
- A failed load worker is a FAIL, and `qcom-bwmon` errors logged during the
  test are a FAIL.

Evidence (samples, interconnect_summary snapshots, load logs) is stored under
`./results/BWMON/run-*`.

## Usage

Run as root, from any directory:

```sh
./run.sh
./run.sh --load-seconds 20
```

Yocto, Debian, Ubuntu and CentOS use image-provided tools and no packages are
installed. The test needs debugfs mounted on `/sys/kernel/debug`.
