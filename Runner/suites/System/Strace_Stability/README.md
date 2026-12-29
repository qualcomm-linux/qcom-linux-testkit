# Strace_Stability

Stability of strace: repeated traced runs (token verification and exit status) and attach/detach cycles for a bounded number of iterations or duration, checking every iteration plus descriptor count, stray strace processes and sleeper health across the run.

Level: stability. Build: base image (also present on overlay/debug images that include the console image package groups).

## Cases

Bounded loop of verified traced runs (execve/openat/write plus exit status), fd count and stray-process health, then attach/detach cycles.

## Image matrix

| Image | strace | Expectation |
| --- | --- | --- |
| base (qcom-console-image and images requiring it) | `strace` in `packagegroup-qcom-utilities-debug-utils` (meta-qcom-distro `recipes-products/packagegroups/packagegroup-qcom-utilities.bb`, pulled by `qcom-console-image.bb`) | present: FAIL when missing |
| overlay / multimedia | inherits qcom-console-image | same as base |
| minimal image | not packaged | SKIP when `--require-strace false` |

## Parameters

- `--require-strace` (YAML `REQUIRE_STRACE`, default `true`): the base image packages strace, so a missing binary FAILs; pass `false` to SKIP on images that omit it.
- `--iterations` (YAML `ITERATIONS`, default `40`): traced run iterations
- `--duration` (YAML `DURATION`, default `0`): seconds to keep iterating (0 uses only --iterations); first limit reached ends the run
- `--attach-cycles` (YAML `ATTACH_CYCLES`, default `5`): attach/detach cycles after the run loop (needs attach permission)
- `--timeout` (YAML `CASE_TIMEOUT`, default `30`): bound in seconds for each traced command

## SKIP reasons

- strace absent and `--require-strace false`.
- ptrace blocked in the environment (probe `strace -- true` fails with a permission error).
- Attach cycles only (record SKIP): `kernel.yama.ptrace_scope=3`, or scope 1/2 without root (no CAP_SYS_PTRACE).

## Standalone usage

Copy the repository (or `Runner/utils` and this folder) to the target and run as root:

```sh
cd Runner/suites/System/Strace_Stability
./run.sh --help
./run.sh
```

The verdict is written to `Strace_Stability.res`; evidence is kept under `results/Strace_Stability/run-*`. No LAVA, network or controller is needed and the console output carries every decisive value.
