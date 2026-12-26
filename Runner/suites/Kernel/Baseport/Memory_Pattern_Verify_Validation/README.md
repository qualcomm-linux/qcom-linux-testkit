# Memory_Pattern_Verify_Validation

Functional data-path check behind the memory load suites. memtester writes
and reads back its test patterns over a buffer of nominal size, once and
without background load, so a load suite FAIL can be read as "breaks under
load or over time" when this suite passes on the same board and image. Base
build.

Steps:

1. Size the buffer: `--percent` of MemAvailable, bounded by the remaining
   cgroup `memory.max` (v2) or `memory.limit_in_bytes` (v1) and, under
   `vm.overcommit_memory=2`, by `CommitLimit - Committed_AS`, with 128 MiB
   left free and at most `--max-mib` (`memory_test_working_set_mib`). Printed
   as `[MPV-BUDGET]`.
2. `memtester <N>M 1`, the primary engine (memtester 4.7.1 in the image, 16
   tests), with `MEMTESTER_TEST_MASK` unset so every test runs. Every test
   must print `ok`, no `FAILURE` line may appear and the run must reach
   `Done.`. The stuck address (address lines), bit flip and walking
   ones/zeroes (single bit cells) and checkerboard (adjacent cell coupling)
   tests must be among them; the others (random value, compare
   XOR/SUB/MUL/DIV/OR/AND, sequential increment, solid bits, block
   sequential, bit spread) run as well. memtester must test the whole
   buffer: it shrinks the buffer when `malloc` fails, and when `mlock` fails
   because `RLIMIT_MEMLOCK` (`ulimit -l`) is below the size and the process
   lacks `CAP_IPC_LOCK`, so the requested (`want`) and tested (`got`) bytes
   are compared, and a smaller run does not verify the buffer. Without the
   permission to lock at all (`ulimit -l 0`) it tests the full size unlocked,
   which counts and is shown as `lock=unlocked`. Only the first 64
   `FAILURE` lines are kept in the log, with the count of the others.
3. The bundled `Runner/utils/memory_pattern_client.py` (python3 standard
   library only) as the fallback engine, when memtester is not installed,
   its build did not run the required tests or it tested a smaller buffer,
   or after memtester with `--engine both`. The client needs no `mlock`. It maps the buffer as private anonymous memory, checks
   that it reads zero, touches every page and checks the `RssAnon` growth
   (with the part reclaim moved to swap), then writes and verifies
   walking-ones, address-in-address, seeded random and inverse 64-bit words
   `--passes` times. A mismatch prints `MPC-MISMATCH` with the offset, page,
   expected and actual word, their XOR and a re-read. When memtester passed,
   the client does not run in the default `--engine auto`: its pattern set
   would only repeat the coverage.
4. Kernel log since the start and the EDAC counters under
   `/sys/devices/system/edac`. A fault block counts when it was raised in mm
   code (a WARNING or BUG at `mm/`, `mm_percpu_wq` work, an Oops whose `pc`
   is an mm function), whatever task raised it, or when its task is the
   test's process (`memory_pattern`, memtester, the runner) or an mm kernel
   thread (kswapd, khugepaged, kcompactd, ksmd, oom_reaper); other blocks are
   printed as `[KERNEL-OTHER-FAULT]` warnings. An uncorrectable EDAC/ECC
   report or counter increase, a bad page or RSS counter report, a global OOM
   or an OOM of the test's tasks or cgroup FAILs. Corrected errors, other
   cgroups' OOMs, page allocation failures and EDAC counters that disappeared
   are reported without failing.

The client's copy-on-write, tmpfs, memfd and THP checks, and its RSS
accounting over the mapping life cycle, belong to the scenario suite
`Memory_Alloc_Touch_Verify_Validation`.

## Standalone usage

```
./run.sh [--size-mib N] [--percent P] [--max-mib N] [--engine auto|memtester|both]
         [--timeout S] [--passes N] [--client-timeout S]
```

| Option | YAML param | Default |
|---|---|---|
| `--size-mib` | `SIZE_MIB` | unset: `--percent` of the bounded MemAvailable |
| `--percent` | `PERCENT` | 10 |
| `--max-mib` | `MAX_MIB` | 128 |
| `--engine` | `ENGINE` | `auto`: memtester, the client when memtester cannot verify the buffer; `memtester`: memtester only; `both`: memtester, then the client |
| `--timeout` | `TIMEOUT` | 600 s for memtester |
| `--passes` | `PASSES` | 3 client passes |
| `--client-timeout` | `CLIENT_TIMEOUT` | 300 s for the client |

Evidence goes to `results/Memory_Pattern_Verify_Validation/run-*/` under the
current directory: the memtester log and summary, the client log, the kernel
log window with its fault and note files, and the EDAC snapshots.

## Results

* PASS: memtester, or the client when it ran instead, verified the buffer
  (`[MPV-RESULT]` names the engines), and the kernel log and EDAC counters
  show no memory error.
* FAIL: a memtester `FAILURE` or test not `ok` (whatever size it tested), a
  memtester run that did not finish, a client mismatch, RSS that did not grow or return, a run past its
  bound, or a kernel memory error counted as above.
* SKIP: less than 16 MiB can be used safely, or no engine could verify the
  buffer (memtester missing and python3 missing, or the client refused the
  size). With `--engine memtester`, also when memtester is missing, lacks a
  required test, or tested a smaller buffer than requested: run as root or
  raise `ulimit -l` above the buffer size. The kernel checks alone do not make the suite PASS.

## Related suites

Load suites that rely on this baseline: `Kernel/Stress/Stress-ng` (vm
stressors), `Kernel/Stress/Stressapptest`, `Kernel/Stress/Cache_Coherency_Stress`,
`Performance/Sysbench_Performance` (memory mode),
`Kernel/Baseport/QCOM_BWMON_Validation` and the `memory_load_workers_start`
suites. The user-scenario partner is
`Kernel/Baseport/Memory_Alloc_Touch_Verify_Validation`.
