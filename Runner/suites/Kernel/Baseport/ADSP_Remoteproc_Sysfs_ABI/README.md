# ADSP_Remoteproc_Sysfs_ABI

Level: functional. Exercises `/sys/class/remoteproc/remoteprocN/{name,firmware,state,recovery,coredump}`
of every instance whose name or firmware contains `adsp`, against
`drivers/remoteproc/remoteproc_sysfs.c` (qcom-next).

Cases per instance: identity, valid `state`/`recovery`/`coredump` values, repeated-read
consistency, EINVAL for bogus `state`/`recovery`/`coredump` writes with the value
unchanged, coredump and recovery round trips (original value restored), EBUSY for a
firmware rename while running, `name` read-only, state unchanged, and no new
remoteproc/ADSP kernel errors (expected dev_err lines from the negative writes are excluded).
It never writes `start`, `stop` or `detach`.

```sh
cd Runner/suites/Kernel/Baseport/ADSP_Remoteproc_Sysfs_ABI
./run.sh [--require 0|1] [--read-repeat N]
```

SKIP: no ADSP remoteproc and no enabled ADSP in DT (FAIL with `--require 1`); read-only
sysfs, crashed or non-running state skip the dependent write cases; kernel log unavailable.
FAIL: ADSP in DT but not exposed, or DT unscannable. Evidence in `results/`.
