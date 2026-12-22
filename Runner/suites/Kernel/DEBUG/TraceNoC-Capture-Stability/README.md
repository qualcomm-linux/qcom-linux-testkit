# TraceNoC-Capture-Stability

Debug build validation. Repeats `TraceNoC-TPDM-Trace-Capture` ITERATIONS times
(default 5) and requires PASS each time, a steady file descriptor count, no
new CoreSight kernel faults, and reports MemAvailable/SUnreclaim drift.

Usage: `./run.sh [--iterations N] [--tpdm NAME] [--max-mem-drop-kb KB]`

SKIP: the capture test skips on iteration 1 (no TraceNoC node, no route, routes
busy). A later SKIP or FAIL fails the run. The memory limit is optional.
Evidence: `results/TraceNoC-Capture-Stability/iterations.txt` and per-iteration logs.
