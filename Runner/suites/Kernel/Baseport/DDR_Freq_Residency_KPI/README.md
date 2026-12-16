# DDR_Freq_Residency_KPI

Measures DDR frequency residency from `<debugfs>/qcom_stats/ddr_stats` in an
idle window and in a bounded memory bandwidth load window. It reports the
residency share of each DDR frequency and the residency-weighted average
frequency for both windows in `kpi.tsv`.

The load window runs `--workers` processes that copy 16 MiB blocks from
`/dev/zero` to `/dev/null` until the window ends.

With `qcom,qmp` on the stats node every read syncs the durations, so the
windows are bounded by the samples. Without it the always-on processor
publishes residency when DDR changes frequency. When the idle window saw no
publication, the first publication under load closes the idle window and
opens the load window, and the publication after the load stops (up to 10 s)
closes the load window. The `boundaries` column of `kpi.tsv` records
`freqsync`, `sample` or `publication` for each window.

Interface discovery is shared with [DDR_Stats_Validation](../DDR_Stats_Validation/README.md).
That suite validates the interface itself; this suite only measures.

## Results

- PASS: both windows accumulated frequency residency, and every explicitly
  requested threshold holds.
- FAIL: residency did not advance with `qcom,qmp`, counters went backwards, a load worker
  failed, or a requested threshold was not met. Also FAIL when the stats node
  lacks `qcom,qmp` although the device tree has an AOSS QMP node, and no
  residency was published in a window: the residency is stale until the node
  gets `qcom,qmp = <&aoss_qmp>`, which the message names.
- SKIP: no DDR statistics interface, see DDR_Stats_Validation, firmware that
  publishes no DDR frequency entries, or no residency publication in a window
  on a SoC without an AOSS QMP node, so reads cannot request a freqsync. Use
  `--required 1` to report a missing interface as FAIL.

No threshold applies by default, because DDR frequency under load depends on
the target, its bandwidth governor and the image. Set
`--min-load-avg-mhz` or `--min-avg-mhz-rise` from a reference run on the same
target and image.

`--min-load-rise-any 1` needs no reference: it fails when the load window has
no residency at any DDR frequency above the idle window average, that is DDR
did not scale up for memory bandwidth at all. Use it only where DDR scales
with CPU bandwidth: targets that pin DDR at one frequency, or that have no
CPU bandwidth monitor in the device tree, fail it by design.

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
