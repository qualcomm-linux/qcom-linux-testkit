# FastCV Simple Deinterleave Runtime KPI

Measures how long `fastcv_simple_test64` takes from process start to exit, so
a slowdown in the FastCV library, its loader or the CPU path shows up as a
number that can be tracked across builds.

## What is measured

- `--warmup` runs are made first and not measured.
- Each of the `--samples` measured runs is timed with the monotonic clock
  (10 ms resolution). Every run, warm-up included, must exit 0 within
  `--timeout` and print `Results match, Deinterleave Test passed`; a failed
  run is a FAIL because its time would not describe a working run.
- The console shows every sample and a summary line with min, median, max and
  p90 in milliseconds.
- With `--max-median-ms N` a median above N ms is a FAIL. Without it the
  values are reported and the result is PASS.

The figure is the whole process run time (load, library start-up, the
deinterleave and its self-check), not the duration of one FastCV call.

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
./run.sh --warmup 2 --samples 20
./run.sh --max-median-ms 500
```

| Option | Default | Meaning |
|---|---|---|
| `--binary PATH` | `fastcv_simple_test64` in `PATH` | Utility to run |
| `--warmup N` | 1 | Unmeasured runs before sampling |
| `--samples N` | 10 | Measured runs |
| `--timeout S` | 60 | Bound for each run, in seconds |
| `--max-median-ms N` | not set | Optional median goal |

The LAVA definition exposes the same values as `FASTCV_BINARY`, `WARMUP`,
`SAMPLES`, `TIMEOUT` and `MAX_MEDIAN_MS` (null keeps the runner default).

## Results

- PASS: every measured run passed, and the median met the goal when one is
  set.
- FAIL: a run failed, timed out or printed the mismatch marker, the median
  exceeded the goal, package preparation failed, or an option is invalid.
- SKIP: the utility is not installed (see the table above).

Run logs and the sample list are kept in
`results/FastCV_Simple_Deinterleave_Runtime_KPI/run-<timestamp>-<pid>/`.
