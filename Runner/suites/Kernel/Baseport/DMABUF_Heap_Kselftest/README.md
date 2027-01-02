<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# DMABUF_Heap_Kselftest

Runs the upstream Linux `dmabuf-heap` kselftest
(`tools/testing/selftests/dmabuf-heaps/dmabuf-heap`) on the target and judges its
TAP output. This is the functional counterpart of the `DMABUF_Validation`
presence check: the selftest opens the heaps under `/dev/dma_heap`, allocates
buffers, and exercises the DMA-BUF interfaces.

## Prerequisites

- The prebuilt `dmabuf-heap` selftest binary on the target. The default path is
  `/kselftest/dmabuf-heaps/dmabuf-heap`. If the binary is missing, the test is
  skipped. If it exists but is not executable, the test fails.
- A kernel with the following configuration:

  | Kind | Symbols |
  |---|---|
  | Mandatory | `CONFIG_DMA_SHARED_BUFFER`, `CONFIG_DMABUF_HEAPS`, `CONFIG_DMABUF_HEAPS_SYSTEM` |
  | Optional, recommended | `CONFIG_DMA_HEAP`, `CONFIG_DMA_CMA`, `CONFIG_DRM_VGEM`, `CONFIG_TEE_DMABUF_HEAPS`, `CONFIG_HAS_DMA` |

  This suite does not check these symbols itself. The `DMABUF_Validation` suite
  does, and a kernel without the mandatory ones makes the selftest fail. The only
  configuration this suite reads is `CONFIG_DRM_VGEM`, to explain in the log why
  the selftest skips its VGEM subtest when it is not enabled.
- Base utilities: `grep`, `awk`, `tail`. The test never installs packages and
  skips when a utility is missing.
- Root, so the heap device nodes can be opened.

The test does not load modules, mount filesystems or change any setting.

## Usage

```sh
cd Runner
./run-test.sh DMABUF_Heap_Kselftest
```

Direct invocation from the suite directory:

```sh
./run.sh
./run.sh /custom/path/to/dmabuf-heap
./run.sh --binary-path /custom/path/to/dmabuf-heap
./run.sh --timeout 120
./run.sh --help
```

| Option | Default | Purpose |
|---|---|---|
| `-b`, `--binary-path <path>` | `/kselftest/dmabuf-heaps/dmabuf-heap` | Binary to run. One positional argument is accepted as the same value. An empty value keeps the default. |
| `-t`, `--timeout <seconds>` | `300` | Bound for the selftest run. A timeout is a FAIL. |
| `-h`, `--help` | | Print the usage and exit without writing a result. |

A bad option is reported as a FAIL in the result file and `run.sh` still exits zero.

In LAVA the binary path comes from the `KSELFTEST_DMA_BIN` parameter, which
defaults to `/kselftest/dmabuf-heaps/dmabuf-heap`. `--binary-path` is only passed
when the parameter is non-empty, so an empty value falls back to the default.

## Result parsing

The selftest output is saved to `DMABUF_Heap_Kselftest.log` and replayed in the
console. Numbers are read with `awk`:

1. The last `# Totals:` line in the log is used. `pass`, `fail`, `skip`, `error`,
   `xfail` and `xpass` are read from it, `xfail` and `xpass` count as passes.
2. When no totals line exists, `ok` lines without `# SKIP` count as passed,
   `ok ... # SKIP` lines count as skipped and `not ok` lines count as failed.

TAP totals decide the verdict when they exist. A non-zero exit code with clean
totals is only logged as a warning. The exit code decides only when totals are
absent.

## PASS, FAIL and SKIP

| Verdict | Condition |
|---|---|
| PASS | At least one test passed, none failed, and no error was reported. In the no-totals case the binary also exited with zero. |
| SKIP | Every executed test was skipped (`pass` is 0 and `skip` is above 0). |
| SKIP | The binary does not exist at the given path. |
| SKIP | A required base utility is missing. |
| FAIL | `fail` or `error` is above 0. |
| FAIL | No TAP result could be parsed from the output. |
| FAIL | No totals line was found and the binary exited with a non-zero code. |
| FAIL | The binary exists but is not executable, or it did not finish within the timeout. |
| FAIL | The command line is invalid. |

## Results and logs

All files are written to the directory the test is started from.

| File | Content |
|---|---|
| `DMABUF_Heap_Kselftest.res` | Final verdict: `PASS`, `FAIL` or `SKIP` |
| `DMABUF_Heap_Kselftest.log` | Raw output of the selftest binary, kept for triage |

`run.sh` always exits zero. Read the verdict from the `.res` file. If `init_env`
cannot be found, `run.sh` still writes `DMABUF_Heap_Kselftest FAIL` to the `.res`
file. These files are runtime output and must not be committed.

The `.res` file contains one line: `DMABUF_Heap_Kselftest <PASS|FAIL|SKIP>`.

## LAVA publication

The LAVA definition publishes the result with
`send-to-lava.sh DMABUF_Heap_Kselftest.res --strict --expected-testcase-id DMABUF_Heap_Kselftest`.
