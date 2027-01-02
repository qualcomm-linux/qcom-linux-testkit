# OSTree_Booted_Deployment_Validation

Sanity: on an OSTree-booted image ostree admin status exits 0 with exactly one booted deployment whose checksum.serial is the deployment the ostree= kernel argument resolves to.

Level: functional. Applies to images that boot from OSTree (`/run/ostree-booted`).
Builds that do not boot from OSTree SKIP with the missing path; an absent
`ostree` binary also SKIPs. A present but failing deployment FAILs.

## Standalone usage

```sh
cd Runner/suites/System/OSTree_Booted_Deployment_Validation
./run.sh
cat OSTree_Booted_Deployment_Validation.res
```

The LAVA YAML passes the same parameters as the same options with the same
defaults. Output (admin status text, parsed values, per-step evidence) is
printed to stdout; copies are kept under `results/`.

## Parameters

None.
A deploy or undeploy without a reboot rewrites the `/ostree/boot.N` bootlinks,
so ostree= may no longer resolve. The suite then checks only the os name and
requires a pending or staged deployment in admin status; without one it FAILs.

## SKIP conditions

- `/run/ostree-booted` is absent (not an OSTree-booted system).
- `ostree` is not in PATH.

Build requirement: OSTree/sota distro image (qcom-distro-sota, qcom-distro-sota-cfs); every other image SKIPs.
