# KGSL_Fence_Sync_Validation

Validate KGSL timestamp-event sync_file fences: signal on retire, future timestamps, merge, invalid requests and cancel on context destroy.

**Image: Config 2/overlay image only.** `kgsl-dlkm` is packaged only in the
overlay image (meta-qcom `recipes-graphics/kgsl-dlkm/kgsl-dlkm_2.0.4.bb`, pulled
in by `qcom-multimedia-proprietary-image`). The base image has no
`/dev/kgsl-3d0` (the msm DRM driver owns the GPU), so the suite SKIPs there;
that SKIP is a runtime guard, LAVA runs this suite on the overlay image.

| Image | Provider | Result |
|---|---|---|
| base | msm DRM, no KGSL | SKIP: `/dev/kgsl-3d0` absent |
| overlay (Config 2) | `kgsl-dlkm` (`msm_kgsl`) | runs |

Real-world scenario: A compositor imports GPU fences as explicit-sync fds and merges them before scan-out.

## Sub-cases (one console and result line each)

- `fence_signals_on_retire`
- `fence_on_retired_timestamp`
- `fence_future_timestamp`
- `fence_merge`
- `fence_invalid_requests`
- `fence_server_cancel_on_ctx_destroy`

`fence_future_timestamp`, `fence_merge` and `fence_server_cancel_on_ctx_destroy`
fence a timestamp that is not submitted yet. `kgsl_add_event()` refuses that
with EINVAL unless the context sets `KGSL_CONTEXT_USER_GENERATED_TS`, so these
cases create such a context and pass each timestamp in `IOCTL_KGSL_GPU_COMMAND`.

`fence_invalid_requests` fences the context's RETIRED timestamp, which
`kgsl_add_fence_event()` signals at once without `kgsl_add_event()`, so only
the check under test can refuse each request: a control through the owner fd
must return a signaled fence, then an unknown context id, a blob length of 8,
the context through another fd and an unknown event type must each fail with
EINVAL.

A fence counts as signaled when its sync_file polls readable; its error status
is read with `SYNC_IOC_FILE_INFO` (the dma_fence status), because
`sync_file_poll()` reports only readiness. A fence that signals with a
negative status FAILs where the case expects a clean signal.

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

## Standalone usage

Copy the checkout (or `Runner/utils` and this folder) to the target and run:

```sh
cd Runner/suites/Multimedia/Graphics/KGSL_Fence_Sync_Validation
./run.sh            # same defaults and verdict as the LAVA job
./run.sh --help
```

Result: `KGSL_Fence_Sync_Validation.res` (`KGSL_Fence_Sync_Validation PASS|FAIL|SKIP`), evidence under
`results/KGSL_Fence_Sync_Validation/`. Everything needed to debug a FAIL is printed to stdout.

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
