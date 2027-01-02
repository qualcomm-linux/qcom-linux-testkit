# Diag_Mdlog_Remoteproc_SSR_KPI

Measures remote processor recovery time while `diag_mdlog` logs
(PR45507), with the per-cycle checks of
`Diag_Mdlog_Remoteproc_SSR_Validation`. The KPI is the time between the
kernel timestamps of `handling crash #N in <name>` and
`remote processor <name> is now up`, in milliseconds (`unit=ms_kernel`).
Without kernel timestamps the 1 s monotonic poll is used instead
(`unit=ms_poll_1s`). The first recovery of each processor is a warm-up and is
not sampled. Per processor the sample count, median, min and max are printed
and saved to `results/Diag_Mdlog_Remoteproc_SSR_KPI_results.tsv`.

`--goal-median-ms MS` (YAML `GOAL_MEDIAN_MS`) is an optional goal, FAIL when
the median of a processor exceeds it. No default is set because no per-board
data exists yet. Any failed cycle FAILs the run.

Destructive: dispatch it on lemans-evk (iq-9075) with `fresh_boot` selected.
Config 2/overlay image only: diag_mdlog is shipped by libdiag-bin, which only
the overlay image adds (meta-qcom-distro qcom-multimedia-proprietary-image.bb),
so the base image SKIPs with "diag_mdlog is not installed".

## Standalone usage

```sh
cd Runner/suites/System/Logging/Diag_Mdlog_Remoteproc_SSR_KPI
./run.sh --iterations 6 [--goal-median-ms 5000]
```

`--iterations` is 3 to 1000 (default 6). Other options, the mask contract for
logging continuity (`--mask-file`, `--mask-list`) and SKIP reasons match
`Diag_Mdlog_Remoteproc_SSR_Validation`. Root is required. A bad option
publishes FAIL.
