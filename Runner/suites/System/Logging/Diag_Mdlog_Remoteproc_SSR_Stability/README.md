# Diag_Mdlog_Remoteproc_SSR_Stability

Repeats the crash and recovery cycle of
`Diag_Mdlog_Remoteproc_SSR_Validation` (PR45507) `--iterations` times
(default 10) with the same per-cycle checks, and samples the open
descriptors, threads and RSS of `diag_mdlog` after every cycle. After the
first (warm-up) iteration, a gain of one descriptor or one thread per further
crash cycle FAILs as a leak. RSS is reported, not gated. The leak gate needs
`--iterations 3` or more, otherwise a SKIP line says it was not applied.

Destructive: dispatch it on lemans-evk (iq-9075) with `fresh_boot` selected.
Config 2/overlay image only: diag_mdlog is shipped by libdiag-bin, which only
the overlay image adds (meta-qcom-distro qcom-multimedia-proprietary-image.bb),
so the base image SKIPs with "diag_mdlog is not installed".

## Standalone usage

```sh
cd Runner/suites/System/Logging/Diag_Mdlog_Remoteproc_SSR_Stability
./run.sh --iterations 10
```

Options and SKIP reasons match `Diag_Mdlog_Remoteproc_SSR_Validation`. Root
is required. A bad option publishes FAIL.
