# Strace_Error_Validation

Negative and boundary validation of strace: invalid syscall filter, unwritable output path, missing program, invalid option, missing command, non-numeric and nonexistent pid for -p, and an invalid -s value must each end with a non-zero status, a diagnostic and no side effect on the target program.

Level: functional. Build: base image (also present on overlay/debug images that include the console image package groups).

## Cases

Each case needs a non-zero exit, a diagnostic and (where a program was given) no program execution:
invalid syscall name, unwritable output directory, missing program, unknown option, no command, `-s abc`, `-p abc`, `-p` of a pid absent from /proc, plus a normal run afterwards.

## Image matrix

| Image | strace | Expectation |
| --- | --- | --- |
| base (qcom-console-image and images requiring it) | `strace` in `packagegroup-qcom-utilities-debug-utils` (meta-qcom-distro `recipes-products/packagegroups/packagegroup-qcom-utilities.bb`, pulled by `qcom-console-image.bb`) | present: FAIL when missing |
| overlay / multimedia | inherits qcom-console-image | same as base |
| minimal image | not packaged | SKIP when `--require-strace false` |

## Parameters

- `--require-strace` (YAML `REQUIRE_STRACE`, default `true`): the base image packages strace, so a missing binary FAILs; pass `false` to SKIP on images that omit it.
- `--timeout` (YAML `CASE_TIMEOUT`, default `30`): bound in seconds for each strace command

## SKIP reasons

- strace absent and `--require-strace false`.
- ptrace blocked in the environment (probe `strace -- true` fails with a permission error).

## Standalone usage

Copy the repository (or `Runner/utils` and this folder) to the target and run as root:

```sh
cd Runner/suites/System/Strace_Error_Validation
./run.sh --help
./run.sh
```

The verdict is written to `Strace_Error_Validation.res`; evidence is kept under `results/Strace_Error_Validation/run-*`. No LAVA, network or controller is needed and the console output carries every decisive value.
