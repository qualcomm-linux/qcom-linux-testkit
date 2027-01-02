# OSTree_Booted_Deployment_Stability

Repeated ostree admin status keeps reporting one stable booted deployment with no leftover ostree process (checked with pgrep; logged as omitted when pgrep is absent).

Level: stability. Applies to images that boot from OSTree (`/run/ostree-booted`).
Builds that do not boot from OSTree SKIP with the missing path; an absent
`ostree` binary also SKIPs. A present but failing deployment FAILs.

## Standalone usage

```sh
cd Runner/suites/System/OSTree_Booted_Deployment_Stability
./run.sh [--iterations N] [--duration N]
cat OSTree_Booted_Deployment_Stability.res
```

The LAVA YAML passes the same parameters as the same options with the same
defaults. Output (admin status text, parsed values, per-step evidence) is
printed to stdout; copies are kept under `results/`.

## Parameters

- `--iterations N`: status queries (default `20`)
- `--duration N`: run for S seconds instead of a fixed count when above 0 (default `0`)

## SKIP conditions

- `/run/ostree-booted` is absent (not an OSTree-booted system).
- `ostree` is not in PATH.

Build requirement: an OSTree-booted image (qcom-distro-catchall, qcom-distro-sota or qcom-distro-sota-cfs: the SOTA include); every other image SKIPs.
