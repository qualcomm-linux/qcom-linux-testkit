# OSTree_Booted_Deployment_KPI

Latency of ostree admin status (median, min, max in ms) on the booted deployment.

Level: kpi. Applies to images that boot from OSTree (`/run/ostree-booted`).
Builds that do not boot from OSTree SKIP with the missing path; an absent
`ostree` binary also SKIPs. A present but failing deployment FAILs.

## Standalone usage

```sh
cd Runner/suites/System/OSTree_Booted_Deployment_KPI
./run.sh [--samples N] [--warmup N] [--max-median-ms N]
cat OSTree_Booted_Deployment_KPI.res
```

The LAVA YAML passes the same parameters as the same options with the same
defaults. Output (admin status text, parsed values, per-step evidence) is
printed to stdout; copies are kept under `results/`.

## Parameters

- `--samples N`: measured samples (default `10`)
- `--warmup N`: discarded warm-up runs (default `2`)
- `--max-median-ms N`: optional goal for the median latency in ms (default `none`)

## SKIP conditions

- `/run/ostree-booted` is absent (not an OSTree-booted system).
- `ostree` is not in PATH.

Build requirement: an OSTree-booted image (qcom-distro-catchall, qcom-distro-sota or qcom-distro-sota-cfs: the SOTA include); every other image SKIPs.
