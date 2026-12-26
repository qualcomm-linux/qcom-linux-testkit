# Memory_Alloc_Touch_Verify_Validation

User scenario behind the memory load suites: an application allocates a
working set of realistic size, touches it, fills it and reads it back, and
the kernel accounts for it over its life cycle. The bundled
`Runner/utils/memory_pattern_client.py` (python3 standard library only, named
`memory_pattern` in the kernel log) does the work, once per variant. Base
build. The cell-level pattern tests (memtester's stuck address, bit flip,
walking and checkerboard) belong to `Memory_Pattern_Verify_Validation`; this
suite checks what memtester does not: RSS accounting from map to unmap, tmpfs,
memfd and THP backing, and fork copy-on-write.

Working-set size: `--percent` of MemAvailable, bounded by the remaining cgroup
`memory.max` (v2) or `memory.limit_in_bytes` (v1) and, under
`vm.overcommit_memory=2`, by `CommitLimit - Committed_AS`
(`memory_test_working_set_mib`), with 128 MiB left free and at most
`--max-mib`. The client checks MemAvailable and, under strict
overcommit, the commit headroom again before it maps (for every variant: tmpfs
and memfd pages are charged when they are allocated), refuses a size that does
not fit (SKIP), and sets its own `oom_score_adj` to 1000. Its `MPC-BUDGET`
line prints the swap size, `vm.swappiness` and the cgroup `memory.high`.

Per variant the client:

1. maps the working set and checks that it reads zero (anon-thp writes first,
   so the check reads the huge pages the kernel cleared);
2. writes one byte to every page and checks that the RSS counter of the
   mapping type in `/proc/self/status` (`RssAnon`, or `RssShmem` for tmpfs and
   memfd) plus the part that reclaim moved to swap meanwhile (`VmSwap`, or the
   shmem `Swap` of `/proc/self/smaps_rollup`) grew by at least 95% of the
   size; anon-thp also prints the `AnonHugePages` growth and the
   `thp_fault_alloc`/`thp_fault_fallback` counts;
3. writes and verifies four patterns of 64-bit words: walking-ones,
   address-in-address (each word holds its own offset), random from the printed
   `--seed`, and its inverse, so every bit cell toggles;
4. anon and anon-thp: forks a child that must read the parent's data and
   writes into one page in 16 of its copy-on-write copy (splitting the huge
   pages of anon-thp); the parent's data must stay intact;
5. tmpfs and memfd: reads the last pattern back through `pread()`, a path
   independent of the mapping;
6. unmaps and checks that the RSS counter, with its swapped part, returned.

Variants (`--variants`):

* `anon`: private anonymous memory (`MAP_PRIVATE | MAP_ANONYMOUS`).
* `anon-thp`: the same, advised `MADV_HUGEPAGE`; its PASS line gives the kB
  backed by huge pages. Not applicable (NA, logged and left out of the
  verdict) when transparent huge pages are disabled
  (`/sys/kernel/mm/transparent_hugepage/enabled` absent or `[never]`) or when
  the kernel allocated no huge page for the range (`AnonHugePages` +0 kB, a
  fragmented or reserved memory state, not a defect): the data still
  verified, but on base pages only.
* `tmpfs-file`: a `MAP_SHARED` file on a tmpfs mounted at
  `results/.../tmpfs` under the current directory, unmounted afterwards. When
  the mount is not permitted (not root), a memfd is used, which the kernel backs
  with its internal tmpfs.
* `memfd`: a `MAP_SHARED` memfd directly.

All variants share the `--timeout` budget (840 s, under the 20 min test-shell
budget of a LAVA definition): each variant gets the time left, and a variant
with less than 60 s left is not started and is reported as not run.

A mismatch prints `MPC-MISMATCH` with the region offset, page, expected and
actual word, their XOR and a re-read of the same word, so a stuck bit, an
aliased page or a transient read error can be told apart. Every phase prints
its throughput.

The kernel log since the start and the EDAC counters are then checked as in
`Memory_Pattern_Verify_Validation`: a fault block counts when it was raised in
mm code, whatever task raised it, or when its task is the test's process or
an mm kernel thread, and other blocks are printed as `[KERNEL-OTHER-FAULT]` warnings; an uncorrectable
EDAC/ECC error, a bad page or RSS counter report, a global OOM or an OOM of
the test's tasks or cgroup FAILs; corrected errors and other cgroups' OOMs are
printed as `[MEM-KERNEL-NOTE]`.

## Standalone usage

```
./run.sh [--size-mib N] [--percent P] [--max-mib N] [--timeout S] [--seed N]
         [--variants LIST]
```

| Option | YAML param | Default |
|---|---|---|
| `--size-mib` | `SIZE_MIB` | unset: `--percent` of the bounded MemAvailable |
| `--percent` | `PERCENT` | 25 |
| `--max-mib` | `MAX_MIB` | 512 |
| `--timeout` | `TIMEOUT` | 840 s for all variants |
| `--seed` | `SEED` | unset: derived from the PID and time, printed |
| `--variants` | `VARIANTS` | `anon anon-thp tmpfs-file` |

Pass the printed seed with `--seed` to repeat a failing random pattern.
Evidence goes to `results/Memory_Alloc_Touch_Verify_Validation/run-*/`.

## Results

* PASS: every selected variant that applies verified its working set and its
  RSS, and the kernel log and EDAC counters show no memory error.
* FAIL: a pattern mismatch, RSS that did not grow or return, a fork child that
  saw wrong data, a run past its deadline, or a kernel memory error.
* SKIP: python3 missing, less than 16 MiB can be used safely, or a selected
  variant did not verify (refused size, not run within the budget, no memfd):
  a run that covered only part of the memory types does not PASS.

## Related suites

Same load suites as `Kernel/Baseport/Memory_Pattern_Verify_Validation`, which
is the functional data-path partner of this scenario.
