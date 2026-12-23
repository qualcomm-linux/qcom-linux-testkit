# DDR_Freq_Residency_KPI

Measures DDR frequency residency from `<debugfs>/qcom_stats/ddr_stats` in an
idle window and in a bounded memory bandwidth load window. It reports the
residency share of each DDR frequency and the residency-weighted average
frequency for both windows in `kpi.tsv`.

The idle window runs with every CPUFreq policy capped at its
`cpuinfo_min_freq`, because the CPU OPPs carry a DDR bandwidth vote that at
the highest CPU frequencies can already ask for the top DDR level. The
original limits are restored before the load window and on exit. Without
CPUFreq the idle window uses the current CPU frequencies, as logged.

The load window runs `--workers` memory bandwidth workers until the window
ends, lmbench `bw_mem` when the image has it, else `dd` copying from
`/dev/zero` to `/dev/null`. The selected tool is logged. lmbench workers
run with `TIMING_O=0`, `LOOP_O=0` and `ENOUGH` (the timed interval, 100000
us unless `ENOUGH` or `MEMORY_LOAD_LMBENCH_ENOUGH` is set in the
environment), so each run skips the CPU-only timer calibration that would
leave memory idle between runs; the logged tool shows the interval. The
interconnect DDR (ebi) vote is sampled once a second in both windows, and
the logs and result lines give the median of each window.

With `qcom,qmp` on the stats node every read syncs the durations, so the
windows are bounded by the samples. Without it the always-on processor
publishes residency when DDR changes frequency. When the idle window saw no
publication, the first publication under load closes the idle window and
opens the load window, and the publication after the load stops (up to 10 s)
closes the load window. The `boundaries` column of `kpi.tsv` records
`freqsync`, `sample` or `publication` for each window.

Interface discovery is shared with [DDR_Stats_Validation](../../Baseport/DDR_Stats_Validation/README.md).
That suite validates the interface itself; this suite only measures.

## Results

- PASS: both windows accumulated frequency residency, and every requested
  threshold holds.
- FAIL: residency did not advance with `qcom,qmp`, counters went backwards, a load worker
  failed, a requested threshold was not met, or the kernel logged
  `qcom_stats` or `qcom_aoss_qmp` errors during the test. Also FAIL when the stats node
  lacks `qcom,qmp` although the device tree has an AOSS QMP node, and no
  residency was published in a window: the residency is stale until the node
  gets `qcom,qmp = <&aoss_qmp>`, which the message names.
- SKIP: no DDR statistics interface, see DDR_Stats_Validation, firmware that
  publishes no DDR frequency entries, or no residency publication in a window
  on a SoC without an AOSS QMP node, so reads cannot request a freqsync. Use
  `--required 1` to report a missing interface as FAIL.

`--min-load-avg-mhz` and `--min-avg-mhz-rise` are not enforced by default,
because DDR frequency under load depends on the target, its bandwidth
governor and the image. Set them from a reference run on the same target and
image.

`--min-load-rise-any 1` needs no reference: it fails when DDR did not scale
up for memory bandwidth. The idle window gives the residency-weighted median
and 90th percentile frequency (the lowest frequency with half or 90% of the
idle residency at or below it). It passes when:

- the load window spends more than twice the idle share of its residency
  above the idle 90th percentile, and at least 10%, so a load window that
  only repeats the idle excursions, or touches a higher level for a moment,
  fails;
- or the load median is the highest frequency `ddr_stats` lists while the
  idle median is below it;
- or, when more than 10% of the idle residency was at the highest listed
  frequency (so nothing can lie above the idle range), the load window spends
  more than twice the idle share of its residency above the idle median, or
  at the highest listed frequency. Idle keeps at most half of its residency
  above its median, so a load that moves DDR up to a middle level passes as
  well as one that moves it to the top. The result line prints both shares.

It is a SKIP when the idle median is already at the highest listed frequency,
since DDR cannot scale higher. `ddr_stats` hides frequencies never used since
boot, so this is the highest frequency used so far: a DDR that reached a
level once and then stayed there also SKIPs. A `ddr_stats` that lists a
single frequency shows DDR has not changed frequency since boot, which is a
FAIL. Other targets whose DDR does not scale with CPU bandwidth, for example
without a CPU bandwidth monitor, fail the check. The SKIP and FAIL lines give
the idle and load DDR vote medians. The YAML enables this check; a direct
`./run.sh` run keeps it off unless `--min-load-rise-any 1` is given.

Evidence, including `kpi.tsv`, is stored under
`./results/DDR_Freq_Residency_KPI/run-*`.

## Usage

```sh
./run.sh
./run.sh --idle-seconds 20 --load-seconds 20 --workers 4
./run.sh --min-load-avg-mhz 1500 --min-avg-mhz-rise 300
./run.sh --min-load-rise-any 1
```

Run as root. Image-provided tools only.
