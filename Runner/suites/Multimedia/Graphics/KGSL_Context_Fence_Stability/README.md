# KGSL_Context_Fence_Stability

Repeat submit+write+fence cycles and create-to-max/destroy cycles with resource-health checks.

**Image: Config 2/overlay image only.** `kgsl-dlkm` is packaged only in the
overlay image (meta-qcom `recipes-graphics/kgsl-dlkm/kgsl-dlkm_2.0.4.bb`, pulled
in by `qcom-multimedia-proprietary-image`). The base image has no
`/dev/kgsl-3d0` (the msm DRM driver owns the GPU), so the suite SKIPs there;
that SKIP is a runtime guard, LAVA runs this suite on the overlay image.

| Image | Provider | Result |
|---|---|---|
| base | msm DRM, no KGSL | SKIP: `/dev/kgsl-3d0` absent |
| overlay (Config 2) | `kgsl-dlkm` (`msm_kgsl`) | runs |

Real-world scenario: A long-running GPU client keeps submitting while apps restart and exhaust and release contexts.

## Sub-cases (one console and result line each)

- `stability_submit_fence_cycles`
- `stability_context_create_to_max_cycles`

A context counts against the per-process limit until its last reference is
dropped, which can come after `IOCTL_KGSL_DRAWCTXT_DESTROY` returns. A cycle
whose limit is lower than the reference is re-measured for up to 2 s before it
is called a leak, and a higher limit becomes the new reference.

Each sub-case is guarded by: per-process counters under
`/sys/class/kgsl/kgsl/proc/<pid>/` back to their baseline after close, an
unchanged fd count and, for the run, `gpu_kernel_log_faults` and KGSL's GMU/RGMU error report
(`[ GMU error ]` banner, "Timeout waiting for lowest idle level", "snapshot
created", GPU/GMU/RGMU timeout or failure lines) clean over the kernel log
window. `/sys/class/kgsl/kgsl/page_alloc` is system-wide, so it is
not a gate.

## Parameters

| YAML param | Option | Default |
|---|---|---|
| `WALL_TIMEOUT` | `--wall-timeout` | 580 |
| `TIMEOUT_MS` | `--timeout-ms` | 5000 |
| `ITERATIONS` | `--iterations` | 1000 |
| `CYCLES` | `--cycles` | 200 |
| `MAX_CONTEXTS` | `--max-contexts` | 1024 |
| `MAX_SLAB_KB` | `--max-slab-kb` | 32768 |

## Standalone usage

Copy the checkout (or `Runner/utils` and this folder) to the target and run:

```sh
cd Runner/suites/Multimedia/Graphics/KGSL_Context_Fence_Stability
./run.sh            # same defaults and verdict as the LAVA job
./run.sh --help
```

Result: `KGSL_Context_Fence_Stability.res` (`KGSL_Context_Fence_Stability PASS|FAIL|SKIP`), evidence under
`results/KGSL_Context_Fence_Stability/`. Everything needed to debug a FAIL is printed to stdout.

## SKIP conditions

- `python3` missing.
- `/dev/kgsl-3d0` absent and no `msm_kgsl` module for the running kernel (the
  image does not ship kgsl-dlkm, as on the base image). When the module is
  shipped but the node is absent or does not open as root, the suite FAILs.
- KGSL UAPI major version older than 3 (client struct layouts).
- Submit and fence sub-cases: GPU core (`chip_id >> 24`) not 0x06 or 0x07 (a6xx), 0x43 (a7xx) or 0x44 (a8xx), whose
  PM4 type-7 packets the client encodes.

## FAIL conditions

Wrong errno, unretired timestamp, unsignaled or wrongly signaled fence, leaked
context or per-process counter, changed fd count, a KGSL or GPU fault in the
kernel log window (the console shows the scan parameters, each counted,
not-counted and benign line with its rule, and a summary), or a client hang (bounded by `--wall-timeout`).

When the kernel log cannot be read, the fault gate is not run: a SKIP line
names the cause and the client cases decide the result.

## References

UAPI: `include/uapi/linux/msm_kgsl.h` of `qualcomm-linux/kgsl` at revision
`9ae39989` (SRCREV of meta-qcom `kgsl-dlkm_2.0.4.bb`); decisions in `kgsl.c`
(`kgsl_ioctl_drawctxt_*`, `kgsl_context_init`, `kgsl_ioctl_timestamp_event`) and
`kgsl_sync.c` (`kgsl_add_fence_event`).
