# Debug_Vidc_Burst_Reset

Temporary debug experiment, not a product test. It is not meant to be merged.
PASS means the arm's outcome matched the hypothesis under test, never that the
code under test passed.

Hypothesis: a burst of V4L2 encoder session setups that starts shortly (under
the 1.5 s software power-collapse delay) after a codec session closed resets
the SoC on qcs9100-ride overlay. Each arm runs on its own fresh boot, because
a reset ends the LAVA job; the job ending in an XBL RamDump banner is the arm's
outcome, and the console then ends with the last `BURST s=<n> <stage>` line and
kernel lines (printk is raised to 7).

| Arm | Gap after the decode closed | Sessions | Trials | Power collapse |
|---|---|---|---|---|
| A | the rotate/flip concurrency suite as built | | 1 | default |
| B | 200 ms | 4 | 5 | default (1.5 s, not reached) |
| C | 3000 ms | 4 | 5 | default, reached: the burst resumes the core |
| D | 200 ms | 32 | 3 | default (not reached) |
| E | 3000 ms | 4 | 5 | delayed to 6 s (msm_vidc_debug bit 0x100), not reached |
| F | as B, after the open-only instance probe (open until refused, close all) | 4 | 5 | default (not reached) |

Run one arm standalone:

    ./run.sh --arm B --app-dir /home/testkit-media/tools/Lava_binaries
