# Sched_Uclamp_ABI_Validation

Checks the utilization clamp part of the `sched_setattr()` ABI
(`kernel/sched/syscalls.c`): which requests the kernel rejects, that a
rejected request changes nothing, and that valid requests read back as
requested.

`Runner/utils/sched_load_client.py uclamp-abi` forks a child task. The child
first switches to `SCHED_OTHER` (an inherited RT policy would make a reset
read `sched_util_clamp_min_rt_default` as uclamp.min) and prints
`ABI-POLICY policy= errno=`. It then resets its clamps (-1/-1) before each case, makes the case's setup request
when it has one, reads its clamps with `sched_getattr()`, sends the request
with `SCHED_FLAG_KEEP_POLICY | SCHED_FLAG_KEEP_PARAMS` and
`SCHED_FLAG_UTIL_CLAMP_MIN`/`MAX` for the clamps it sets, and reads them
again. The parent then sets the child's clamps by pid. Each case prints one
line: `ABI case= errno= errname= expect= setup= before= after= want= eff=`,
where `setup` is the clamps the setup request should leave (`-` without
one), and `eff` the effective clamps from `/proc/<pid>/sched` (`-1/-1`
without `CONFIG_SCHED_DEBUG`). A case whose `before` differs from its
`setup` FAILs as "setup not applied": its request would not test what the
case describes.

| case | setup | request | expected |
|---|---|---|---|
| min_above_scale | - | min=1025 | EINVAL, clamps unchanged |
| max_above_scale | - | max=1025 | EINVAL, clamps unchanged |
| min_above_max | - | min=800 max=400 | EINVAL, clamps unchanged |
| min_above_current_max | max=400 | min=800 | EINVAL (`uclamp_validate()` uses the current max) |
| max_below_current_min | min=300 | max=200 | EINVAL (uses the current min) |
| attr_size_ver0 | - | min=256, `size` 48 (`SCHED_ATTR_SIZE_VER0`) | EINVAL (`sched_copy_attr()`: clamps need `SCHED_ATTR_SIZE_VER1`) |
| full_scale | - | 1024/1024 | accepted, reads 1024/1024 |
| zero | - | 0/0 | accepted, reads 0/0 |
| min_equals_max | - | 512/512 | accepted, reads 512/512 |
| reset_both | 300/600 | -1/-1 | accepted, reads the defaults 0/1024 |
| reset_min_only | 300/600 | min=-1 | accepted, reads 0/600 |
| remote_pid | - | 256/768 by pid, from the parent | accepted, reads 256/768 |
| other_user_pid | - | 256/768 for pid 1, only when not root, without `CAP_SYS_NICE` and pid 1 belongs to another user | EPERM (`check_same_owner()`), clamps unchanged |

The effective clamps are reported, not judged: `sched_util_clamp_min`,
`sched_util_clamp_max` and the task's cgroup `cpu.uclamp.*` limit them, and
the log shows both sysctls.

The kernel needs no privilege for these requests. The first accepted
request enables the uclamp static key (`sched_uclamp_enable()`,
`sched_uclamp_used`), which stays enabled until the next boot: from then on
every enqueue and dequeue runs the run queue clamp accounting. Tests that
run later on the same boot run with it.

## Results

- SKIP: python3 is missing, or the first reset fails with `EOPNOTSUPP` and
  the kernel config does not have `CONFIG_UCLAMP_TASK=y` (the log shows the
  kernel config value when it is readable).
- FAIL: `EOPNOTSUPP` with `CONFIG_UCLAMP_TASK=y`, the child could not run as
  `SCHED_OTHER`, a setup request was not applied, a case returns another
  errno than expected, a rejected request changed the clamps, an accepted
  one reads back other clamps, the client failed or reported fewer than the
  12 cases (13 with `other_user_pid`).
- PASS: every case behaved as expected.

## Usage

```
cd Runner/suites/Kernel/Scheduler/Sched_Uclamp_ABI_Validation
./run.sh
```

Evidence is saved to `results/Sched_Uclamp_ABI_Validation/run-*/abi.txt`.
The frequency effect of the clamps is checked by
`Kernel/DCVS/Schedutil_Uclamp_Frequency_Validation`.

## Kernel source

- `kernel/sched/syscalls.c`: `sched_copy_attr`, `uclamp_validate`,
  `__setscheduler_uclamp`, `sched_getattr`, `sched_uclamp_enable`.
- `kernel/sched/core.c`: `uclamp_eff_value`, `sched_uclamp_used`.
