# PMU_Counter_Validation

Functional validation of the Arm PMU (armv8_pmuv3) through `perf_event_open`
using the bundled `pmu_client.py` (python3 ctypes, no perf tool needed).

Cases: counting cycles/instructions, enabled == running time, IPC sanity,
disabled event holds its value, RESET clears, re-enable counts, exclude_kernel
count not above all-mode count, invalid type/pid-cpu/cpu errors, and
cpu-wide cycle counting with a workload pinned to each online CPU. Kernel log is
scanned for PMU/perf errors.

Usage: `./run.sh [--loops N] [--min-count N]`

SKIP: not arm64, python3 missing, no `armv8_*` PMU in
`/sys/bus/event_source/devices`.
perf_event_open denied (EACCES/EPERM) on a present PMU is a FAIL that prints uid and perf_event_paranoid; run as root.
