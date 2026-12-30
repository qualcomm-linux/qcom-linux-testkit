# Resume_Check

Verifies that the system resumed from suspend without errors. Suspending the
system and providing the wakeup source are out of scope: this test runs after
the system is back up and only inspects what the kernel recorded about the
cycle that already happened.

Run [Pre_Suspend_Check](../Pre_Suspend_Check/README.md) before the suspend to
get a baseline. Without it the test still runs, but it cannot tell a resume
from a reboot and falls back to the counter baselines given on the command
line.

## What it checks

| Check | Source |
|---|---|
| `boot_id` unchanged (no reboot) | state file |
| no PM test level selected (the cycle was not a debug transition) | `/sys/power/pm_test` |
| no PM test delay logged during the cycle | `suspend debug: Waiting for` in the kernel log |
| new successful cycle counted | `/sys/power/suspend_stats/success` |
| no new failed cycles | `/sys/power/suspend_stats/fail` |
| no new failures in any suspend/resume phase | `/sys/power/suspend_stats/failed_*` |
| suspend entered after Pre_Suspend_Check ran | kernel log |
| suspend exit logged | kernel log |
| no errors matching `ERROR_PATTERN` during the cycle | kernel log |
| cycle ran in `SUSPEND_MODE` (when set and not `default`) | `PM: suspend entry (<mode>)` in the kernel log |

The kernel log checks cover the records stamped after `DMESG_BOUNDARY` from
the state file. When the ring buffer has dropped some of them, a missing
suspend entry is reported as a warning rather than a failure, and a clean
error scan is reported as a warning rather than a pass, since the dropped
records may have held the entry or an error. Without a boundary, the checks
cover the last cycle the kernel logged.

When the kernel log cannot be read, the reason recorded in
`kernel-log/dmesg_access.log` is repeated in the test log. With
`lava-signal: kmsg` the kernel log also holds the LAVA test shell signals.
They are left out of `dmesg-resume.log`, which the checks scan and from
which the errors found are printed, so that LAVA never parses them a second
time.

Only a new successful cycle in `suspend_stats` confirms the resume. The
kernel logs the suspend entry and exit even when the suspend fails, for
example with `-EBUSY`, so the log markers are checked but never confirm a
cycle on their own. A PM test level in `/sys/power/pm_test` makes the
kernel count a cycle that never suspended, so a selected level, or its delay
message in the cycle's kernel log, fails the test.

A baseline that the state file leaves empty is treated as unavailable: the
check that needs it is skipped with a warning and the result relies on the
other evidence. The command line baselines are used only without a state
file.

Every check is logged individually, but they are folded into a single result
written to `Resume_Check.res`:

- **FAIL** - any check failed, or an option or state file field is invalid
  (unknown option or mode, negative or non-numeric baseline, invalid
  `ERROR_PATTERN`)
- **PASS** - no check failed and `suspend_stats` counted a new successful
  cycle
- **SKIP** - no check failed, but `suspend_stats` or its baseline was not
  available to confirm the resume, or a `SUSPEND_MODE` other than `default`
  was requested and the kernel log does not show the cycle ran in it

With `--suspend-mode MODE` the result is named `Resume_Check_MODE` instead,
e.g. `Resume_Check_deep`, so that the result shows which mode the cycle
used. `--res-suffix NAME` appends `_NAME` after the mode, e.g.
`Resume_Check_deep_rtc`, so that jobs testing the same mode with different
wake sources report different results; letters, digits, `_` and `-` only.
Only the `PM: suspend entry (<mode>)` record of the cycle proves the
mode: the `/sys/power/mem_sleep` selection is logged for diagnosis, but a
write of `freeze` to `/sys/power/state` runs s2idle whatever it selects, so
without that record (unreadable kernel log, or a kernel older than v4.15)
the mode check is reported as unavailable and a mode-specific result cannot
PASS. The result of an earlier run is removed first.

## Usage

```sh
./run.sh [--state-file PATH] [--baseline-success N] [--baseline-fail N] \
         [--error-pattern REGEXP] [--suspend-mode default|s2idle|shallow|deep] \
         [--res-suffix NAME]
```

The same values can be passed through the `STATE_FILE`, `BASELINE_SUCCESS`,
`BASELINE_FAIL`, `ERROR_PATTERN`, `SUSPEND_MODE` and `SUSPEND_RES_SUFFIX`
environment variables; command line options take precedence. An empty option value counts as not
given, so the environment variable or the default applies.

## Example LAVA job

See the [example job](../Pre_Suspend_Check/README.md#example-lava-job) in the
Pre_Suspend_Check README: it runs Pre_Suspend_Check, suspends the board,
has the lab wake it and then runs this test.
