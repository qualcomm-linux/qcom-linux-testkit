# KGSL_Cache_Ops_Stability

Bounded repetition of the KGSL buffer life cycle (alloc, mmap, write, clean/flush/invalidate by id, address, gpuobj sync, bulk, verify data, free) rotating over the four allocation kinds and cache modes. Every iteration asserts success, intact data and EINVAL for a freed id; fd count and per-process counters are checked every tenth of the run and at the end, and the driver must still answer. SKIPs when /dev/kgsl-3d0 is absent.

Level: stability, PRD PR26260. **Config 2/overlay image only**: KGSL ships only on the overlay image; on the base
image (msm DRM owns the GPU, no `/dev/kgsl-3d0`) the suite SKIPs with that reason.
Uses the bundled `Runner/utils/kgsl_uapi_client.py` (UAPI 3.14 layouts from the
public `msm_kgsl.h`, version-checked) through `Runner/utils/lib_kgsl.sh`.

One case `stability_cycles`. Per-iteration evidence (iteration, kind, mode, latency, result) is kept in `iterations.log` under the run directory; the first failing iteration is named in the FAIL reason. MemAvailable is not a gate (system-wide).

Every case also checks that the fd count and the numeric per-process counters in
`/sys/class/kgsl/kgsl/proc/<pid>/` return to baseline, and the kernel log is
scanned with `gpu_kernel_log_faults` after the run. The console shows the scan
parameters, each benign and counted line with its rule (`[KGSL-SCAN-BENIGN]`,
`[KGSL-SCAN-FAULT]`) and a summary; a FAIL names the first counted line.

## Parameters

| Option | YAML param | Default | Purpose |
| --- | --- | --- | --- |
| `--device` | `DEVICE` | `/dev/kgsl-3d0` | KGSL node |
| `--timeout` | `TIMEOUT` | `300` | client runtime limit (s) |
| `--iterations` | `ITERATIONS` | `5000` | Cycles to run |
| `--duration` | `DURATION` | `120` | Stop after this many seconds (CI budget), 0 = no time limit |
| `--size-kib` | `SIZE_KIB` | `64` | Buffer size in KiB, at least 16 |

## Standalone usage

Copy the repository to the target and run `./run.sh` as root, optionally with
the options above. Result: `KGSL_Cache_Ops_Stability.res`; evidence under
`results/KGSL_Cache_Ops_Stability/run-*`. No LAVA, network or controller is needed.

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
