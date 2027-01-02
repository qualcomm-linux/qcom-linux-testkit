# PMU_Counter_Stability_Validation

Uses ../../Baseport/PMU_Counter_Validation/pmu_client.py. See run.sh --help for parameters.
SKIP: not arm64, no python3, no armv8_* PMU, perf_event_open denied.
Results: evidence under results/ and the console log.

Leak gates: fd count must be unchanged and SUnreclaim growth must stay below SLAB_LIMIT_KB (env, default 4096 kB): the last-third median minus the pre-loop baseline, and with at least 6 iterations also minus the first-third median. MemAvailable is logged only: it is system-wide and swung by 23-30 MB on boards with no fd or slab growth (LAVA jobs 743550 and an earlier monaco-ride run).

Time budget: no cycle that could end past --time-budget seconds (default 840, YAML TIME_BUDGET) is started. Stopping early is a FAIL that names the seconds used and the longest cycle, so the verdict is published before the LAVA definition timeout.
