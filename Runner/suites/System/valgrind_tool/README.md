# valgrind_tool

Checks whether the `valgrind` launcher is available and ready on the DUT. It
runs a bounded `valgrind --version` readiness check, without a memory-error
workload.

## What this test checks

The test looks for `valgrind` in the DUT's current `PATH`, attempts configured
package-provider recovery when allowed, then runs `valgrind --version` with a
five-second deadline. It replays the command output for diagnostics.

## Result semantics

- **PASS** when `valgrind --version` completes successfully within five seconds and produces output.
- **FAIL** when Valgrind remains unavailable after configured recovery, or its readiness command fails or times out.

## Output

The test writes its result in the invocation directory and stores diagnostic
output under a unique directory in `results/valgrind_tool/`:

```text
valgrind_tool.res
```

Expected result format:

```text
valgrind_tool PASS
valgrind_tool FAIL
```
