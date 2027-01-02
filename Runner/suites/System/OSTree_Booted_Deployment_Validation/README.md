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

## Bootlinks rewritten since boot

The last ostree= component is the tree boot serial, not the deployment serial.
When a deploy or undeploy without a reboot has written a new boot version, the
`boot.N` directory that ostree= names is removed and ostree= no longer
resolves; only the os name is compared then. A deploy that keeps the boot
version, or two writes that return to it, only reassign the bootlink serials,
so the ostree= serial can name another deployment or none. A booted deployment
with no bootlink under the ostree= directory at the current boot version
FAILs.

## SKIP conditions

- `/run/ostree-booted` is absent (not an OSTree-booted system).
- `ostree` is not in PATH.

Build requirement: an OSTree-booted image (qcom-distro-catchall, qcom-distro-sota or qcom-distro-sota-cfs: the SOTA include); every other image SKIPs.
