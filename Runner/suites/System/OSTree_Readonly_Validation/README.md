# OSTree_Readonly_Validation

/usr is read-only (and /sysroot when sysroot.readonly=true), creating a file in /usr/bin fails with EROFS, /etc and /var stay writable and the ostree binary is not writable.

Level: functional. Applies to images that boot from OSTree (`/run/ostree-booted`).
Builds that do not boot from OSTree SKIP with the missing path; an absent
`ostree` binary also SKIPs. A present but failing deployment FAILs.

## Standalone usage

```sh
cd Runner/suites/System/OSTree_Readonly_Validation
./run.sh
cat OSTree_Readonly_Validation.res
```

The LAVA YAML passes the same parameters as the same options with the same
defaults. Output (admin status text, parsed values, per-step evidence) is
printed to stdout; copies are kept under `results/`.

## Parameters

None.
## SKIP conditions

- `/run/ostree-booted` is absent (not an OSTree-booted system).
- `ostree` is not in PATH.

Build requirement: an OSTree-booted image (qcom-distro-catchall, qcom-distro-sota or qcom-distro-sota-cfs: the SOTA include); every other image SKIPs.

/sysroot is checked read-only only when `ostree config get sysroot.readonly` is true; otherwise its state is logged as information.
