# Strace_Attach_Validation

Functional validation of strace -p: attach to a test-owned sleep loop, require a (clock_)nanosleep record within the attach window with TracerPid pointing at strace, then detach cleanly (TracerPid 0, process alive and not stopped), repeated for several cycles.

Level: functional. Build: base image (also present on overlay/debug images that include the console image package groups).

## Cases

1. `strace -f -p SLEEPER` shows nanosleep within the window and `TracerPid` equals the strace pid.
2. SIGTERM makes strace detach: it exits within the bound, `TracerPid` returns to 0, the sleeper is alive and not stopped.
3. Repeated N cycles on the same process (re-attach after detach).

## Image matrix

| Image | strace | Expectation |
| --- | --- | --- |
| base (qcom-console-image and images requiring it) | `strace` in `packagegroup-qcom-utilities-debug-utils` (meta-qcom-distro `recipes-products/packagegroups/packagegroup-qcom-utilities.bb`, pulled by `qcom-console-image.bb`) | present: FAIL when missing |
| overlay / multimedia | inherits qcom-console-image | same as base |
| minimal image | not packaged | SKIP when `--require-strace false` |

## Parameters

- `--require-strace` (YAML `REQUIRE_STRACE`, default `true`): the base image packages strace, so a missing binary FAILs; pass `false` to SKIP on images that omit it.
- `--attach-wait` (YAML `ATTACH_WAIT_S`, default `5`): seconds to see a nanosleep record after attach
- `--detach-wait` (YAML `DETACH_WAIT_S`, default `5`): seconds for strace to exit after SIGTERM
- `--cycles` (YAML `ATTACH_CYCLES`, default `3`): attach/detach cycles on the same process

## SKIP reasons

- strace absent and `--require-strace false`.
- ptrace blocked in the environment (probe `strace -- true` fails with a permission error).
- Attach steps: `kernel.yama.ptrace_scope=3`, or scope 1/2 without root (no CAP_SYS_PTRACE).

## Standalone usage

Copy the repository (or `Runner/utils` and this folder) to the target and run as root:

```sh
cd Runner/suites/System/Strace_Attach_Validation
./run.sh --help
./run.sh
```

The verdict is written to `Strace_Attach_Validation.res`; evidence is kept under `results/Strace_Attach_Validation/run-*`. No LAVA, network or controller is needed and the console output carries every decisive value.
