# FastCV Simple Deinterleave Concurrency

Runs several `fastcv_simple_test64` processes at the same time, as happens
when more than one application uses FastCV. It looks for wrong results,
hangs or kernel errors that only appear when processes load and use the
library concurrently.

## What is checked

- `--clients` background clients each run the utility back to back for
  `--duration` seconds. Every run must exit 0 within `--timeout` and print
  `Results match, Deinterleave Test passed`. The first failing run, its
  client and its reason are reported.
- Every client completes at least one run.
- The clients really overlap: the time from the latest first start to the
  earliest last end must be above zero. Its value is printed.
- No `fastcv_simple_test64` process is left running after the clients end.
- No new FastRPC-related kernel error is logged during the run.

## Prerequisites and packaging

The suite runs the packaged `fastcv_simple_test64` utility, the FastCV
deinterleave sample linked against `libfastcvopt`. The utility runs FastCV in
CPU mode, so the suite does not prove CDSP offload.

| Image | Package that ships the utility | Handling |
|---|---|---|
| Yocto (meta-qcom `qcom-fastcv-binaries`) | `fastcv-apps` (`FILES:fastcv-apps = "${bindir}/fastcv_simple_test64"`) | Image-provided only. The meta-qcom and meta-qcom-distro images do not install `fastcv-apps`, so the suite reports SKIP naming the package unless the image adds it or `--binary` names a pushed copy. |
| Debian, Ubuntu | `qcom-fastcv-utils` (with `libfastcvopt1`) | Installed by the suite when missing, together with `qcom-fastcv-binaries libfastcvopt-dev`. |
| CentOS Stream 10, RHEL 10 | `qcom-fastcv-binaries-utils` | Installed by the suite when missing, together with `qcom-fastcv-binaries libfastcvopt-devel`, through the Qualcomm repositories described in `../FastCV_Simple_Deinterleave_Validation/README.md`. |

`--binary PATH` selects a specific copy of the utility. A named binary that is
absent, not a regular file or not executable is a FAIL. A binary that prints
the `fastcv_test` module-runner usage (it needs a test-data directory) is
rejected as the wrong utility.

Run as root on Debian, Ubuntu and CentOS when packages may need installing.

## Usage

```sh
./run.sh
./run.sh --clients 8 --duration 30
```

| Option | Default | Meaning |
|---|---|---|
| `--binary PATH` | `fastcv_simple_test64` in `PATH` | Utility to run |
| `--clients N` | auto | Concurrent clients, 2 to 32; `auto` starts one per online CPU, at least 2 and at most 32 |
| `--duration S` | 10 | How long each client keeps starting runs |
| `--timeout S` | 60 | Bound for each run, in seconds |

The LAVA definition exposes the same values as `FASTCV_BINARY`, `CLIENTS`,
`DURATION` and `TIMEOUT` (null keeps the runner default).

## Results

- PASS: every check above passed.
- FAIL: a run failed, timed out or printed the mismatch marker, a client made
  no run, the clients did not overlap, a process was left behind, a new
  kernel error was logged, package preparation failed, or an option is
  invalid.
- SKIP: the utility is not installed (see the table above).

Per-client run lists and logs are kept in
`results/FastCV_Simple_Deinterleave_Concurrency/run-<timestamp>-<pid>/`.
