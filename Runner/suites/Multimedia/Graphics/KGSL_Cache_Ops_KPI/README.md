# KGSL_Cache_Ops_KPI

Config 2/overlay build required (kgsl module, /dev/kgsl-3d0). KPI: latency of IOCTL_KGSL_GPUMEM_SYNC_CACHE (clean, invalidate, flush of the whole buffer) per cache mode and buffer size on a mapped gpumem_id buffer, with warm-up, several samples and median/min/max in microseconds, written to results/<run>/kgsl_cache_sync_kpi.csv and the log. Workload: idle GPU, single thread. An optional MAX_US goal applies to cached non-coherent buffers only. SKIPs when /dev/kgsl-3d0 is absent.

Level: kpi, PRD PR26260. **Config 2 / overlay build required**; on the base
image (msm DRM owns the GPU, no `/dev/kgsl-3d0`) the suite SKIPs with that reason.
Uses the bundled `Runner/utils/kgsl_uapi_client.py` (UAPI 3.14 layouts from the
public `msm_kgsl.h`, version-checked) through `Runner/utils/lib_kgsl.sh`.

Cases: `kpi_sync_<mode>_<size>kib_<op>` (4 modes x sizes x clean/inv/flush). PASS when the measurement completed with verified data and no leak; FAIL when a supplied MAX_US goal is missed. No threshold is built in. Uncached and write-combined buffers return without maintenance, their numbers show the ioctl overhead.

Every case also checks that the fd count and the numeric per-process counters in
`/sys/class/kgsl/kgsl/proc/<pid>/` return to baseline, and the kernel log is
scanned with `gpu_kernel_log_faults` after the run.

## Parameters

| Option | YAML param | Default | Purpose |
| --- | --- | --- | --- |
| `--device` | `DEVICE` | `/dev/kgsl-3d0` | KGSL node |
| `--timeout` | `TIMEOUT` | `900` | client runtime limit (s) |
| `--samples` | `SAMPLES` | `9` | Measured samples per point |
| `--warmup` | `WARMUP` | `2` | Warm-up samples dropped |
| `--loops` | `LOOPS` | `50` | ioctls averaged per sample |
| `--sizes-kib` | `SIZES_KIB` | `4 64 1024` | Space separated buffer sizes in KiB |
| `--max-us` | `MAX_US` | `unset` | Optional median goal in microseconds (cached non-coherent buffers) |

## Standalone usage

Copy the repository to the target and run `./run.sh` as root, optionally with
the options above. Result: `KGSL_Cache_Ops_KPI.res`; evidence under
`results/KGSL_Cache_Ops_KPI/run-*`. No LAVA, network or controller is needed.

## SKIP reasons

* `/dev/kgsl-3d0` absent (base image or kgsl module not loaded)
* python3 missing, KGSL UAPI older than 3.14, non-LP64 userspace
* no readable kernel log
* a run in which every case SKIPs
