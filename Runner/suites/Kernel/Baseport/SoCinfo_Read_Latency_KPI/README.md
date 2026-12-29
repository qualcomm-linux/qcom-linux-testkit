# SoCinfo_Read_Latency_KPI

KPI for Qualcomm socinfo attribute reads (`drivers/soc/qcom/socinfo.c`,
`drivers/base/soc.c`).

## What is measured

- Every soc device attribute and top-level debugfs `qcom_socinfo` entry, plus
  a regular file in the evidence directory as a control.
- Each read opens the file, reads the whole value with one buffered `read()`
  and closes it, so every read runs the sysfs or debugfs show path once, and
  the control takes the page-cache path the same way. A batch of `--batch`
  reads runs in one `awk` process. One warm-up batch, then `--samples`
  batches are timed with `date +%s%N`. The clock and `awk` start-up overhead
  of an empty batch (median over `--samples`) is subtracted.
- Every timed batch must return the attribute's reference value.
- The log and `kpi.tsv` hold the per-read median, minimum and maximum in
  microseconds, and the median less the control median (`over_control_us`),
  the cost of the socinfo show path over a page-cache read. A median within
  the control's minimum to maximum range is marked `within-control-spread`.
  The kernel release, machine, soc_id and the cpu0 governor and frequency are
  logged. Without nanosecond `date` the clock has 10 ms resolution and batches
  of at least 10000 reads are used.
- `--max-median-us` is an optional goal for every attribute's median.

## Results

- PASS: every attribute returned its reference value in every timed read,
  and its median was within the goal when one is set. Without a goal the
  latency figures are reported, not judged.
- FAIL: a read returned another value during timing, the control did not
  measure above zero with the nanosecond clock (the batch is too short), or a
  median exceeded the goal.
- SKIP for the latency figures: on the 10 ms fallback clock the control did
  not measure above zero, so no per-read figure can be resolved. The value
  checks still decide the result.
- SKIP: no enabled `qcom,smem` node or missing image tools.

## Usage

```sh
./run.sh
./run.sh --samples 30 --batch 5000 --max-median-us 100
```
