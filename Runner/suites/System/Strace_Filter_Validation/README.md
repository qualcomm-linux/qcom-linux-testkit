# Strace_Filter_Validation

Functional validation of strace filtering and output options: -e trace= lists, negation, the file class, status=failed, -s string limit, -T and -tt formats, -ff per-process files and fault injection, each checked against the exact set of syscalls in the log.

Level: functional. Build: base image (also present on overlay/debug images that include the console image package groups).

## Cases

| Case | Check |
| --- | --- |
| trace=openat / execve,write | exact syscall set of the log |
| trace=!write, trace=file, trace=none | negation, class, empty set |
| status=failed | only `= -1` records, includes ENOENT |
| -s 16 / -s 200 | truncation versus full payload |
| -T -tt | duration and wall-clock stamps |
| -ff | one file per traced process |
| inject=write:error=EIO | EIO visible in the log |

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
- ptrace blocked in the environment.
- Per-case SKIP records (not a suite SKIP) for `-e status=` or `-e inject=` when this strace build lacks them.

## Standalone usage

Copy the repository (or `Runner/utils` and this folder) to the target and run as root:

```sh
cd Runner/suites/System/Strace_Filter_Validation
./run.sh --help
./run.sh
```

The verdict is written to `Strace_Filter_Validation.res`; evidence is kept under `results/Strace_Filter_Validation/run-*`. No LAVA, network or controller is needed and the console output carries every decisive value.
