# Diag_Mdlog_Remoteproc_SSR_Stability

Repeats the crash and recovery cycle of
`Diag_Mdlog_Remoteproc_SSR_Validation` (PR45507) `--iterations` times
(default 10) with the same per-cycle checks, and samples the open
descriptors, threads and RSS of `diag_mdlog` and of `diag-router` (when one
is live) after every recovery, once their descriptor and thread counts read
the same twice one second apart (bounded by `--growth-timeout`; the wait is
logged and kept in the `settle_s` column). The leak gate is per processor.
Each processor is compared only with itself, from its sample in iteration 2
to its last sample. Iteration 1 is the warm-up and is left out, because an
early processor's iteration-1 sample is taken before the later processors'
first recovery and its one-time allocations. A count that differs by
processor at sample time (diag-router reopens each peripheral's channels
after the recovery) cancels. Over a processor's span, a gain of
max(2, intervals/3) or more descriptors or threads in either process (about
one per three of its cycles) FAILs as a leak. The leak is not diluted over
the other processors. The counts are per process, so a steady leak shows in
every span, and the DSSR-HEALTH table shows where it starts. RSS is
reported, not gated. The leak gate needs `--iterations 3` or more (two
samples per processor after the warm-up), otherwise a SKIP line says it was
not applied.
`DSSR-HEALTH-SUMMARY` prints the per-processor gains and the limit.

Destructive: dispatch it on lemans-evk (iq-9075) with `fresh_boot` selected.
Config 2/overlay image only: diag_mdlog is shipped by libdiag-bin, which only
the overlay image adds (meta-qcom-distro qcom-multimedia-proprietary-image.bb),
so the base image SKIPs with "diag_mdlog is not installed".

## Standalone usage

```sh
cd Runner/suites/System/Logging/Diag_Mdlog_Remoteproc_SSR_Stability
./run.sh --iterations 10
```

Options, the mask contract for logging continuity (`--mask-file`,
`--mask-list`) and SKIP reasons match `Diag_Mdlog_Remoteproc_SSR_Validation`. Root
is required. A bad option publishes FAIL.
