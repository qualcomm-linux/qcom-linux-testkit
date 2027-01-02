# KGSL_Context_Fence_Validation

Validate KGSL draw-context create/destroy semantics, per-process limit and leak behaviour.

**Image: Config 2/overlay image only.** `kgsl-dlkm` is packaged only in the
overlay image (meta-qcom `recipes-graphics/kgsl-dlkm/kgsl-dlkm_2.0.4.bb`, pulled
in by `qcom-multimedia-proprietary-image`). The base image has no
`/dev/kgsl-3d0` (the msm DRM driver owns the GPU), so the suite SKIPs there;
that SKIP is a runtime guard, LAVA runs this suite on the overlay image.

| Image | Provider | Result |
|---|---|---|
| base | msm DRM, no KGSL | SKIP: `/dev/kgsl-3d0` absent |
| overlay (Config 2) | `kgsl-dlkm` (`msm_kgsl`) | runs |

Real-world scenario: A GL/CL/Vulkan client creates and tears down many contexts, some abnormally (process exit with live contexts).

## Sub-cases (one console and result line each)

- `ctx_create_destroy`
- `ctx_destroy_invalid_id`
- `ctx_double_destroy`
- `ctx_destroy_foreign_fd`
- `ctx_every_priority`
- `ctx_all_flags_masked_or_rejected`
- `ctx_create_to_max_destroy`
- `ctx_create_to_max_fd_close`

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
| `WALL_TIMEOUT` | `--wall-timeout` | 240 |
| `TIMEOUT_MS` | `--timeout-ms` | 5000 |
| `MAX_CONTEXTS` | `--max-contexts` | 1024 |

## Standalone usage

Copy the checkout (or `Runner/utils` and this folder) to the target and run:

```sh
cd Runner/suites/Multimedia/Graphics/KGSL_Context_Fence_Validation
./run.sh            # same defaults and verdict as the LAVA job
./run.sh --help
```

Result: `KGSL_Context_Fence_Validation.res` (`KGSL_Context_Fence_Validation PASS|FAIL|SKIP`), evidence under
`results/KGSL_Context_Fence_Validation/`. Everything needed to debug a FAIL is printed to stdout.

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
