# Strace_Functional_Validation

Functional validation of strace: -f tracing of sh -c echo TOKEN > FILE must log execve of sh, openat of FILE with O_WRONLY|O_CREAT and a write carrying TOKEN; -c prints a per-syscall summary that agrees with the log; the strace exit status equals the traced program status (0, 7 and a fatal signal).

Level: functional. Build: base image (also present on overlay/debug images that include the console image package groups).

## Cases

1. `strace -f -e trace=execve,openat,write -- sh -c "echo TOKEN > FILE"`: execve of sh, openat of FILE with O_WRONLY|O_CREAT, write carrying TOKEN, file content equals TOKEN.
2. `strace -c`: non-empty summary with execve/openat/write rows and a total row; execve count equals the `-f` log.
3. Exit status passthrough for 7, 0, 1, 255.
4. Death by SIGTERM: `+++ killed by SIGTERM +++` in the log, same status as untraced.

## Image matrix

| Image | strace | Expectation |
| --- | --- | --- |
| base (qcom-console-image and images requiring it) | `strace` in `packagegroup-qcom-utilities-debug-utils` (meta-qcom-distro `recipes-products/packagegroups/packagegroup-qcom-utilities.bb`, pulled by `qcom-console-image.bb`) | present: FAIL when missing |
| overlay / multimedia | inherits qcom-console-image | same as base |
| minimal image | not packaged | SKIP when `--require-strace false` |

## Parameters

- `--require-strace` (YAML `REQUIRE_STRACE`, default `true`): the base image packages strace, so a missing binary FAILs; pass `false` to SKIP on images that omit it.
- `--timeout` (YAML `CASE_TIMEOUT`, default `30`): bound in seconds for each traced command

## SKIP reasons

- strace absent and `--require-strace false`.
- ptrace blocked in the environment (probe `strace -- true` fails with a permission error).

## Standalone usage

Copy the repository (or `Runner/utils` and this folder) to the target and run as root:

```sh
cd Runner/suites/System/Strace_Functional_Validation
./run.sh --help
./run.sh
```

The verdict is written to `Strace_Functional_Validation.res`; evidence is kept under `results/Strace_Functional_Validation/run-*`. No LAVA, network or controller is needed and the console output carries every decisive value.
