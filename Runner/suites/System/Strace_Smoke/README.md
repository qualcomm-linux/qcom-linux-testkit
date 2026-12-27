# Strace_Smoke

Smoke check that strace is installed, reports its version and usage, and traces a trivial program to a log with an execve record.

Level: smoke. Build: base image (also present on overlay/debug images that include the console image package groups).

## Cases

- Installed location, `-V`, `-h` and a trivial traced `true` with an execve record.

## Image matrix

| Image | strace | Expectation |
| --- | --- | --- |
| base (qcom-console-image and images requiring it) | `strace` in `packagegroup-qcom-utilities-debug-utils` (meta-qcom-distro `recipes-products/packagegroups/packagegroup-qcom-utilities.bb`, pulled by `qcom-console-image.bb`) | present: FAIL when missing |
| overlay / multimedia | inherits qcom-console-image | same as base |
| minimal image | not packaged | SKIP when `--require-strace false` |

## Parameters

- `--require-strace` (YAML `REQUIRE_STRACE`, default `true`): the base image packages strace, so a missing binary FAILs; pass `false` to SKIP on images that omit it.


## SKIP reasons

- strace absent and `--require-strace false`.
- ptrace blocked in the environment (probe `strace -- true` fails with a permission error).

## Standalone usage

Copy the repository (or `Runner/utils` and this folder) to the target and run as root:

```sh
cd Runner/suites/System/Strace_Smoke
./run.sh --help
./run.sh
```

The verdict is written to `Strace_Smoke.res`; evidence is kept under `results/Strace_Smoke/run-*`. No LAVA, network or controller is needed and the console output carries every decisive value.
