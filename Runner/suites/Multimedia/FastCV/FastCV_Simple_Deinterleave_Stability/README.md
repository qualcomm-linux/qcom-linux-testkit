# FastCV Simple Deinterleave Stability

Runs `fastcv_simple_test64` back to back to catch failures that only show up
under repetition: an intermittent wrong result, a hang, a leaked process, a
memory leak in the FastCV library or new FastRPC kernel errors.

## What is checked

- Every one of the `--iterations` runs exits 0 within `--timeout`, prints
  `Results match, Deinterleave Test passed` and does not print
  `Results mismatch, Deinterleave Test failed`. The first failing iteration
  and its reason are reported.
- No `fastcv_simple_test64` process is left running after the loop.
- `MemAvailable` before and after the loop is reported. With
  `--max-mem-drop-kb N` a drop above N kB is a FAIL. Without it the value is
  only reported, because other processes also change `MemAvailable`.
- No new FastRPC-related kernel error is logged during the loop.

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
./run.sh --iterations 200 --timeout 60
./run.sh --binary /usr/bin/fastcv_simple_test64 --max-mem-drop-kb 8192
```

| Option | Default | Meaning |
|---|---|---|
| `--binary PATH` | `fastcv_simple_test64` in `PATH` | Utility to run |
| `--iterations N` | 50 | Number of back-to-back runs |
| `--timeout S` | 60 | Bound for each run, in seconds |
| `--max-mem-drop-kb N` | not set | Optional `MemAvailable` drop bound |

The LAVA definition exposes the same values as `FASTCV_BINARY`, `ITERATIONS`,
`TIMEOUT` and `MAX_MEM_DROP_KB` (null keeps the runner default).

## Results

- PASS: every check above passed.
- FAIL: a run failed, timed out or printed the mismatch marker, a process was
  left behind, the memory bound was exceeded, a new kernel error was logged,
  package preparation failed, or an option is invalid.
- SKIP: the utility is not installed (see the table above).

Per-iteration output is kept in
`results/FastCV_Simple_Deinterleave_Stability/run-<timestamp>-<pid>/`.
