# KGSL_Cache_Ops_Stability

Config 2/overlay build required (kgsl module, /dev/kgsl-3d0). Bounded repetition of the KGSL buffer life cycle (alloc, mmap, write, clean/flush/invalidate by id, address, gpuobj sync, bulk, verify data, free) rotating over the four allocation kinds and cache modes. Every iteration asserts success, intact data and EINVAL for a freed id; fd count and per-process counters are checked every tenth of the run and at the end, and the driver must still answer. SKIPs when /dev/kgsl-3d0 is absent.

Level: stability, PRD PR26260. **Config 2 / overlay build required**; on the base
image (msm DRM owns the GPU, no `/dev/kgsl-3d0`) the suite SKIPs with that reason.
Uses the bundled `Runner/utils/kgsl_uapi_client.py` (UAPI 3.14 layouts from the
public `msm_kgsl.h`, version-checked) through `Runner/utils/lib_kgsl.sh`.

One case `stability_cycles`. Per-iteration evidence (iteration, kind, mode, latency, result) is kept in `iterations.log` under the run directory; the first failing iteration is named in the FAIL reason. MemAvailable is not a gate (system-wide).

Every case also checks that the fd count and the numeric per-process counters in
`/sys/class/kgsl/kgsl/proc/<pid>/` return to baseline, and the kernel log is
scanned with `gpu_kernel_log_faults` after the run.

## Parameters

| Option | YAML param | Default | Purpose |
| --- | --- | --- | --- |
| `--device` | `DEVICE` | `/dev/kgsl-3d0` | KGSL node |
| `--timeout` | `TIMEOUT` | `600` | client runtime limit (s) |
| `--iterations` | `ITERATIONS` | `5000` | Cycles to run |
| `--duration` | `DURATION` | `300` | Stop after this many seconds (CI budget), 0 = no time limit |
| `--size-kib` | `SIZE_KIB` | `64` | Buffer size in KiB, at least 16 |

## Standalone usage

Copy the repository to the target and run `./run.sh` as root, optionally with
the options above. Result: `KGSL_Cache_Ops_Stability.res`; evidence under
`results/KGSL_Cache_Ops_Stability/run-*`. No LAVA, network or controller is needed.

## SKIP reasons

* `/dev/kgsl-3d0` absent (base image or kgsl module not loaded)
* python3 missing, KGSL UAPI older than 3.14, non-LP64 userspace
* no readable kernel log
* a run in which every case SKIPs
