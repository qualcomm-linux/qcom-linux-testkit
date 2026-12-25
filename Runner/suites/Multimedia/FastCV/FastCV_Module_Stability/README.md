# FastCV Module Stability

Repeats the complete `fastcv_test` module table (`-L` all-module mode) and requires, on every iteration, exit code 0, no FAIL marker, every expected module PASS and per-module results identical to iteration 1. After the run it checks that no `fastcv_test` process remains, reports the MemAvailable change and, for DSP targets (0, 8), scans the kernel log for FastRPC errors.

The binary and data folder are external fixture assets supplied by the job
(`FASTCV_TEST_BINARY`, `FASTCV_TEST_DATA_DIR`), exactly as for
`FastCV_Module_Functional_Validation`. The expected module list defaults to
the first column of `FastCVTestTable.csv` (header, comment and non-module
rows skipped); pass `--expected-modules A,B,C` when the control table uses a
different layout.

## Parameters

| Option | Default | Meaning |
| --- | --- | --- |
| `--target` | 6 | 0,2,4,6,8; 0 and 8 need CDSP |
| `--iterations` | 3 | repetitions of the full table |
| `--timeout` | 1800 | seconds per iteration |
| `--loops`, `--level` | 1, 10 | passed as `-l`, `-L` |
| `--max-mem-drop-kb` | empty | optional MemAvailable drop goal; no goal means report only |

## Result and SKIP conditions

SKIP: no fixture supplied; DSP target while the CDSP remoteproc is not running or no FastRPC node exists. FAIL: incomplete or unusable fixture, invalid option, first failing iteration (reported with its number), leftover processes, memory goal missed, FastRPC kernel errors.

Every FAIL and SKIP line on the console carries the deciding evidence, and the
raw `fastcv_test` output of every invocation is replayed (bounded) and kept
under `results/`.

## Standalone usage

```sh
./run.sh --binary /var/fastcv/fastcv_test --data-dir /var/fastcv/test_data_new --iterations 5 --target 6
```

The runner needs no LAVA, controller or network; it prints the same verdict
and writes `FastCV_Module_Stability.res` next to `run.sh`.
