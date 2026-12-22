# TraceNoC-Capture-KPI

Debug build validation. Measures the wall time (seconds) of one
`TraceNoC-TPDM-Trace-Capture` route capture: WARMUP discarded runs, then
SAMPLES measured runs; median/min/max go to the log and
`results/TraceNoC-Capture-KPI/kpi-table.txt`.

Usage: `./run.sh [--samples N] [--warmup N] [--tpdm NAME] [--max-median-s S]`

PASS: all runs passed and the optional goal is met. FAIL: a run failed
(measurement invalid), kernel faults, or the goal is missed. SKIP: the capture
test skips on run 1.
