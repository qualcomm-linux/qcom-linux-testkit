# KGSL_Cache_Ops_KPI

KPI: latency of IOCTL_KGSL_GPUMEM_SYNC_CACHE (clean, invalidate, flush of the whole buffer) per cache mode and buffer size on a mapped gpumem_id buffer, with warm-up, several samples and median/min/max in microseconds, written to results/<run>/kgsl_cache_sync_kpi.csv and the log. Workload: idle GPU, single thread. An optional MAX_US goal applies to cached non-coherent buffers only. SKIPs when /dev/kgsl-3d0 is absent.

Level: kpi, PRD PR26260. **Config 2/overlay image only**: KGSL ships only on the overlay image; on the base
image (msm DRM owns the GPU, no `/dev/kgsl-3d0`) the suite SKIPs with that reason.
Uses the bundled `Runner/utils/kgsl_uapi_client.py` (UAPI 3.14 layouts from the
public `msm_kgsl.h`, version-checked) through `Runner/utils/lib_kgsl.sh`.

Cases: `kpi_sync_<mode>_<size>kib_<op>` (4 modes x sizes x clean/inv/flush). PASS when the measurement completed with verified data and no leak; FAIL when a supplied MAX_US goal is missed. No threshold is built in. Uncached and write-combined buffers return without maintenance, their numbers show the ioctl overhead.

Every case also checks that the fd count and the numeric per-process counters in
`/sys/class/kgsl/kgsl/proc/<pid>/` return to baseline, and the kernel log is
scanned with `gpu_kernel_log_faults` after the run. The console shows the scan
parameters, each benign and counted line with its rule (`[KGSL-SCAN-BENIGN]`,
`[KGSL-SCAN-FAULT]`) and a summary; a FAIL names the first counted line.

## Parameters

| Option | YAML param | Default | Purpose |
| --- | --- | --- | --- |
| `--device` | `DEVICE` | `/dev/kgsl-3d0` | KGSL node |
| `--timeout` | `TIMEOUT` | `900` | client runtime limit (s) |
| `--samples` | `SAMPLES` | `9` | Measured samples per point |
| `--warmup` | `WARMUP` | `2` | Warm-up samples dropped, 0 allowed |
| `--loops` | `LOOPS` | `50` | ioctls averaged per sample |
| `--sizes-kib` | `SIZES_KIB` | `4 64 1024` | Space separated buffer sizes in KiB |
| `--max-us` | `MAX_US` | `unset` | Optional median goal in microseconds (cached non-coherent buffers) |

## Standalone usage

Copy the repository to the target and run `./run.sh` as root, optionally with
the options above. Result: `KGSL_Cache_Ops_KPI.res`; evidence under
`results/KGSL_Cache_Ops_KPI/run-*`. No LAVA, network or controller is needed.

## SKIP reasons

* `/dev/kgsl-3d0` absent on an image that does not ship the kgsl module (base image). On an image
  that ships `msm_kgsl.ko` (overlay) a missing `/dev/kgsl-3d0` is a FAIL with the module path and
  the kgsl/adreno/gmu kernel lines.
* `/dev/kgsl-3d0` present but the open is refused for permission (EACCES/EPERM). Any other
  open error, or a failed KGSL_PROP_VERSION read, on a present node is a FAIL with the
  kgsl/adreno/gmu kernel lines: opening the node starts the GPU.
* python3 missing, KGSL UAPI older than 3.14, non-LP64 userspace
* no readable kernel log
* a run in which every case SKIPs

## Image applicability

| Image | Packaging | Expected verdict |
|---|---|---|
| base, `qcom-multimedia-image` | no `kgsl-dlkm`: meta-qcom-distro `qcom-multimedia-image.bb` does not list it (only the overlay image does); the msm DRM driver owns the GPU | SKIP, naming the DRM card drivers and the absent module |
| overlay, `qcom-multimedia-proprietary-image` | `kgsl-dlkm` (`qcom-multimedia-proprietary-image.bb` line 21; meta-qcom `recipes-graphics/kgsl-dlkm/kgsl-dlkm_2.0.4.bb`, `KERNEL_MODULE_PROBECONF += "msm_kgsl"`) installs `msm_kgsl.ko` and `/dev/kgsl-3d0`; `python3` comes with `gstreamer1.0-python` (`qcom-multimedia-image.bb` line 18) | runs; `/dev/kgsl-3d0` missing is a FAIL |
| debug, RT | the same image recipes; meta-qcom `ci/debug.yml` and `ci/linux-qcom-rt-6.18.yml` change only `local.conf` and the kernel | as base/overlay |
