# OSTree_Booted_Version_Validation

The version of the booted deployment (admin status and ostree show metadata) equals the running os-release VERSION_ID or VERSION.

Level: functional. Applies to images that boot from OSTree (`/run/ostree-booted`).
Builds that do not boot from OSTree SKIP with the missing path; an absent
`ostree` binary also SKIPs. A present but failing deployment FAILs.

## Standalone usage

```sh
cd Runner/suites/System/OSTree_Booted_Version_Validation
./run.sh
cat OSTree_Booted_Version_Validation.res
```

The LAVA YAML passes the same parameters as the same options with the same
defaults. Output (admin status text, parsed values, per-step evidence) is
printed to stdout; copies are kept under `results/`.

## Parameters

None.
## SKIP conditions

- `/run/ostree-booted` is absent (not an OSTree-booted system).
- `ostree` is not in PATH.

A booted commit with no version metadata FAILs: SOTA images stamp
`version=OSTREE_COMMIT_VERSION` (`DISTRO_VERSION` by default) on every commit.
An `ostree show` of the booted commit that fails or times out FAILs too, with
its output, because the metadata cross-check could not run.

Build requirement: an OSTree-booted image (qcom-distro-catchall, qcom-distro-sota or qcom-distro-sota-cfs: the SOTA include); every other image SKIPs.
