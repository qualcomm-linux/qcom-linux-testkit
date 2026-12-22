# SoCinfo_Read_Latency_KPI

KPI for Qualcomm socinfo attribute reads (`drivers/soc/qcom/socinfo.c`,
`drivers/base/soc.c`).

## What is measured

- Every soc device attribute and top-level debugfs `qcom_socinfo` entry, plus
  a regular file in the evidence directory as a control.
- The shell `read` builtin opens, reads and closes the file in the test
  process, so no fork is timed. One warm-up batch, then `--samples` batches of
  `--batch` reads are timed with `date +%s%N`. The clock overhead of an empty
  batch (median over `--samples`) is subtracted.
- Every timed batch must return the attribute's reference value.
- The log and `kpi.tsv` hold the per-read median, minimum and maximum in
  microseconds, with the kernel release, machine, soc_id and the cpu0
  governor and frequency. Without nanosecond `date` the clock has 10 ms
  resolution and batches of at least 2000 reads are used.
- `--max-median-us` is an optional goal for every attribute.

## Results

- PASS: every attribute was measured, and within the goal when one is set.
- FAIL: a read returned another value during timing, or a median exceeded
  the goal.
- SKIP: no enabled `qcom,smem` node or missing image tools.

## Usage

```sh
./run.sh
./run.sh --samples 30 --batch 500 --max-median-us 100
```
