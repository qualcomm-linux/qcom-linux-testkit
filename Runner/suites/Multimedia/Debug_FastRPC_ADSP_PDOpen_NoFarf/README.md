# Debug_FastRPC_ADSP_PDOpen_NoFarf

Temporary debug experiment, not a product suite. PASS means the diagnosis was
confirmed, not that the code under test passed. Config 2/overlay image only.

It repeats the image `fastrpc_test` in rotated rounds over these arms (default `LN LN AN`):

| Arm | Command | Variable |
|---|---|---|
| AN | `cd /usr/bin && ./fastrpc_test -d 0 -t linux -U 0` | ADSP signed PD, no `.farf` file |
| AF | same, with `fastrpc_test.farf` (0x1f) prepended to the DSP search paths | ADSP signed PD, runtime FARF on |
| CN | `cd /usr/bin && ./fastrpc_test -d 3 -t linux -U 0` | CDSP signed PD, no `.farf` file |
| LN | a burst of `--burst K` concurrent AN clients (LB), then one AN run | ADSP signed PD, no file, after concurrent ADSP load |

Before the rounds it checks that no `.farf` file exists in any DSP search path.
Every run prints `[DBG-RUN]`. A failed run prints its client output, every host
library journal line of the process and the FastRPC kernel lines of its window.

Verdict with an LN arm: PASS (diagnosis confirmed) when a no-file run under load
(LN or LB) fails with 0x80000406 and no idle AN run does; FAIL (refuted)
otherwise. Without an LN arm: PASS when an AN run fails with 0x80000406.

    ./run.sh --rounds 200 --arms 'LN LN AN' --burst 4 --timeout 30 --settle 1 --deadline 1500
