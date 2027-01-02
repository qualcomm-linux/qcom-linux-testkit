# OSTree_Booted_Deployment_Concurrency

Several clients (monitoring agent, OTA client, operator) read ostree admin status at the same time; every client must succeed and report the same booted deployment.

Level: concurrency. Applies to images that boot from OSTree (`/run/ostree-booted`).
Builds that do not boot from OSTree SKIP with the missing path; an absent
`ostree` binary also SKIPs. A present but failing deployment FAILs.

## Standalone usage

```sh
cd Runner/suites/System/OSTree_Booted_Deployment_Concurrency
./run.sh [--workers N] [--rounds N] [--timeout N]
cat OSTree_Booted_Deployment_Concurrency.res
```

The LAVA YAML passes the same parameters as the same options with the same
defaults. Output (admin status text, parsed values, per-step evidence) is
printed to stdout; copies are kept under `results/`.

## Parameters

- `--workers N|auto`: overlapping clients (default `auto`, also `0`): one per online CPU (nproc), 2 to 8, the upper end a generic bound; a number overrides it
- `--rounds N`: rounds of overlapping clients (default `3`)
- `--timeout N`: per-round deadline in seconds (default `60`)

## SKIP conditions

- `/run/ostree-booted` is absent (not an OSTree-booted system).
- `ostree` is not in PATH.

Build requirement: an OSTree-booted image (qcom-distro-catchall, qcom-distro-sota or qcom-distro-sota-cfs: the SOTA include); every other image SKIPs.
