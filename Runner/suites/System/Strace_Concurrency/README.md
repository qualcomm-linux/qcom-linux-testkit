# Strace_Concurrency

Concurrency validation of strace: several strace instances trace different programs at once (isolated logs, own tokens, distinct exit statuses), again under CPU background load, and a second tracer attaching to an already traced pid is refused without disturbing the first.

Level: concurrency. Build: base image (also present on overlay/debug images that include the console image package groups).

## Cases

1. N parallel strace instances with different programs: own token in own log only.
2. N parallel instances with distinct exit statuses (11..).
3. The same under one busy loop per CPU.
4. Second `strace -p` on an already traced pid is refused, first tracer unaffected, sleeper untraced afterwards.
5. No stray strace process left.

## Image matrix

| Image | strace | Expectation |
| --- | --- | --- |
| base (qcom-console-image and images requiring it) | `strace` in `packagegroup-qcom-utilities-debug-utils` (meta-qcom-distro `recipes-products/packagegroups/packagegroup-qcom-utilities.bb`, pulled by `qcom-console-image.bb`) | present: FAIL when missing |
| overlay / multimedia | inherits qcom-console-image | same as base |
| minimal image | not packaged | SKIP when `--require-strace false` |

## Parameters

- `--require-strace` (YAML `REQUIRE_STRACE`, default `true`): the base image packages strace, so a missing binary FAILs; pass `false` to SKIP on images that omit it.
- `--workers` (YAML `WORKERS`, default `4`): concurrent strace instances (2..8, bounded by nproc*2)
- `--timeout` (YAML `CASE_TIMEOUT`, default `60`): bound in seconds for each phase
- `--attach-wait` (YAML `ATTACH_WAIT_S`, default `5`): seconds to see a nanosleep record after attach

## SKIP reasons

- strace absent and `--require-strace false`.
- ptrace blocked in the environment (probe `strace -- true` fails with a permission error).
- Second-tracer case only (record SKIP): `kernel.yama.ptrace_scope=3`, or scope 1/2 without root (no CAP_SYS_PTRACE).

## Standalone usage

Copy the repository (or `Runner/utils` and this folder) to the target and run as root:

```sh
cd Runner/suites/System/Strace_Concurrency
./run.sh --help
./run.sh
```

The verdict is written to `Strace_Concurrency.res`; evidence is kept under `results/Strace_Concurrency/run-*`. No LAVA, network or controller is needed and the console output carries every decisive value.
