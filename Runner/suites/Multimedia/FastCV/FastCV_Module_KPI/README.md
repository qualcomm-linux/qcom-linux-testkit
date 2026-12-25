# FastCV Module KPI

Measures per-module wall time: for each expected module one untimed warm-up, then timed `fastcv_test -m MODULE` runs. Time is taken from `/proc/uptime` (10 ms resolution). Min, median and max seconds per module are printed and written to `results/.../fastcv_module_kpi.csv`. The workload is the sideloaded module test on the selected target; build and board are those of the job.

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
| `--samples` | 3 | timed runs per module |
| `--warmup` | 1 | untimed runs per module |
| `--timeout` | 600 | seconds per run |
| `--max-median-s` | empty | optional per-module median goal; no goal means measure only |

## Result and SKIP conditions

SKIP: no fixture supplied; DSP target without running CDSP or FastRPC node. FAIL: a module run that exits non-zero, reports FAIL or lacks its PASS marker (invalid measurement), or a supplied goal that is missed. No threshold is built in.

Every FAIL and SKIP line on the console carries the deciding evidence, and the
raw `fastcv_test` output of every invocation is replayed (bounded) and kept
under `results/`.

## Standalone usage

```sh
./run.sh --binary /var/fastcv/fastcv_test --data-dir /var/fastcv/test_data_new --samples 5 --expected-modules COLORYUV,SCALE
```

The runner needs no LAVA, controller or network; it prints the same verdict
and writes `FastCV_Module_KPI.res` next to `run.sh`.
