# KGSL_Cache_Ops_Concurrency

Config 2/overlay build required (kgsl module, /dev/kgsl-3d0). Overlapping KGSL cache maintenance clients: per-CPU threads issue clean, invalidate and flush on one shared buffer per cache mode (data must stay intact), run private alloc/sync/free cycles on all allocation kinds alone and under CPU background load, and race sync against free (only success or EINVAL allowed). Asserts per-thread correctness, no leak and no GPU fault. SKIPs when /dev/kgsl-3d0 is absent.

Level: concurrency, PRD PR26260. **Config 2 / overlay build required**; on the base
image (msm DRM owns the GPU, no `/dev/kgsl-3d0`) the suite SKIPs with that reason.
Uses the bundled `Runner/utils/kgsl_uapi_client.py` (UAPI 3.14 layouts from the
public `msm_kgsl.h`, version-checked) through `Runner/utils/lib_kgsl.sh`.

Cases: `concurrent_shared_sync_<mode>` (4), `concurrent_private_cycles`, `concurrent_private_cycles_cpu_load` (one busy process per CPU), `concurrent_sync_vs_free_race` (a sync thread pool races the free of the same buffer id; every result must be 0 or EINVAL and the id must be EINVAL afterwards).

Every case also checks that the fd count and the numeric per-process counters in
`/sys/class/kgsl/kgsl/proc/<pid>/` return to baseline, and the kernel log is
scanned with `gpu_kernel_log_faults` after the run.

## Parameters

| Option | YAML param | Default | Purpose |
| --- | --- | --- | --- |
| `--device` | `DEVICE` | `/dev/kgsl-3d0` | KGSL node |
| `--timeout` | `TIMEOUT` | `900` | client runtime limit (s) |
| `--threads` | `THREADS` | `0` | Worker threads, 0 = min(nproc,8) and at least 2 |
| `--loops` | `LOOPS` | `200` | Loops per thread |
| `--size-kib` | `SIZE_KIB` | `64` | Buffer size in KiB, at least 16 |

## Standalone usage

Copy the repository to the target and run `./run.sh` as root, optionally with
the options above. Result: `KGSL_Cache_Ops_Concurrency.res`; evidence under
`results/KGSL_Cache_Ops_Concurrency/run-*`. No LAVA, network or controller is needed.

## SKIP reasons

* `/dev/kgsl-3d0` absent (base image or kgsl module not loaded)
* python3 missing, KGSL UAPI older than 3.14, non-LP64 userspace
* no readable kernel log
* a run in which every case SKIPs
