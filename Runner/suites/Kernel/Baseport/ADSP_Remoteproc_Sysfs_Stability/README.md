# ADSP_Remoteproc_Sysfs_Stability

Level: stability. ITERATIONS cycles (default 300) read name/firmware/state and write+read back
`coredump` on the first ADSP remoteproc. Each iteration asserts the instance still exists with
unchanged identity and state. At the end: open fds (limit FD_GROWTH), SUnreclaim growth (limit
SLAB_GROWTH_KB; MemAvailable is informational and gates only with MEM_GROWTH_KB when SUnreclaim is unreadable) and no new remoteproc/ADSP kernel errors. A per-sample table is printed. coredump is
restored. SKIP: no ADSP (FAIL with `--require 1`), unreadable MemAvailable or kernel log.

```sh
./run.sh [--require 0|1] [--iterations N] [--mem-growth-kb N] [--slab-growth-kb N] [--fd-growth N]
```
