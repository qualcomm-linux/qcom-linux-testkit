# FastCV Module Concurrency

Starts N `fastcv_test` clients together, each on its own module (or all on the first module with `--same-module 1`), waits for every PID, and requires each to exit 0 with its PASS marker and no FAIL marker. The start/end times of the workers must overlap; the FastRPC kernel log is scanned on DSP targets.

The binary and data folder are external fixture assets supplied by the job
(`FASTCV_TEST_BINARY`, `FASTCV_TEST_DATA_DIR`), exactly as for
`FastCV_Module_Functional_Validation`. The expected module list defaults to
the first column of `FastCVTestTable.csv` (header, comment and non-module
rows skipped); pass `--expected-modules A,B,C` when the control table uses a
different layout.

## Parameters

| Option | Default | Meaning |
| --- | --- | --- |
| `--workers` | 2 | 2 through 8 concurrent clients |
| `--rounds` | 2 | overlapped rounds |
| `--same-module` | 0 | 1 runs the same module in every worker |
| `--target` | 6 | 0,2,4,6,8; 0 and 8 need CDSP |
| `--timeout` | 600 | seconds per worker |

## Result and SKIP conditions

SKIP: no fixture supplied; DSP target without running CDSP or FastRPC node; no round ever overlapped (workers too short, raise `--loops`). FAIL: any worker non-zero, FAIL marker or missing PASS marker, leftover processes, FastRPC kernel errors.

Every FAIL and SKIP line on the console carries the deciding evidence, and the
raw `fastcv_test` output of every invocation is replayed (bounded) and kept
under `results/`.

## Standalone usage

```sh
./run.sh --binary /var/fastcv/fastcv_test --data-dir /var/fastcv/test_data_new --workers 4 --target 8
```

The runner needs no LAVA, controller or network; it prints the same verdict
and writes `FastCV_Module_Concurrency.res` next to `run.sh`.
