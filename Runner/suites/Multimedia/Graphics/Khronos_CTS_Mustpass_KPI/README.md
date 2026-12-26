# Khronos_CTS_Mustpass_KPI

KPI: wall time (s) and Pass, NotSupported, warning and Fail counts of the caselist, after `--warmup` discarded runs and `--iterations` samples. The table is written to `results/Khronos_CTS_Mustpass_KPI.tsv` and printed with median, min and max. An invalid sample (incomplete qpa, failing status, no Pass) FAILs. Goals are optional and never defaulted: `--max-wall-s` (median wall time) and `--min-pass` (lowest Pass count).

The CTS binary (`deqp-vk` for Vulkan, `glcts` for OpenGL ES), its data
directory and the caselist are an external fixture: they are not built or
fetched here. Provide them in the image or sideload them and pass `--deqp-bin`
(the run starts in the binary's directory so the relative `vulkan/` or
`gl_cts/` data folders resolve).

Build requirement: base image (Turnip/freedreno) or overlay image (Adreno
userspace with `/dev/kgsl-3d0`). The hardware device must be reported by
`vulkaninfo --summary` or `eglinfo`; a software renderer (llvmpipe, lavapipe,
swrast, SwiftShader) is never accepted.

## Verdict

- PASS: the run reached `#endSession`, every `#beginTestCaseResult` has a
  status, there is no `Fail`, `Crash`, `InternalError`, `Timeout`,
  `ResourceError`, `Incomplete` or unknown status, at least one case is `Pass`,
  every name of a plain caselist has a result, and no GPU driver fault block
  (kgsl, adreno, drm/msm, gmu) was logged during the run.
  `Pass`, `NotSupported`, `QualityWarning`, `CompatibilityWarning` and `Waiver`
  are non-fail.
- FAIL: any failing status (case names are logged as `[KHR-FAILED]`), an
  incomplete `.qpa`, a listed case without result, the timeout, a GPU fault,
  an invalid option, or an explicit `--deqp-bin` that is not an executable file.
- SKIP: the CTS binary or the caselist/cases are not provided, `vulkaninfo` or
  `eglinfo` is not installed, or only a software device is present.
  `--required 1` turns these SKIPs into FAIL.

## Standalone usage

```sh
./run.sh --deqp-bin /opt/cts/deqp-vk --caselist /opt/cts/vk-sanity.txt
```

The verdict is written to `Khronos_CTS_Mustpass_KPI.res` in the current directory; logs and the
`.qpa` are kept under `results/Khronos_CTS_Mustpass_KPI/run-*`. The LAVA YAML only maps its
params to these options.

## Options

| Option | YAML param | Default | Purpose |
| --- | --- | --- | --- |
| `--api` | `CTS_API` | per YAML | `vulkan` or `gles` |
| `--deqp-bin` | `CTS_BINARY` | PATH lookup | CTS binary |
| `--caselist` | `CTS_CASELIST` | unset | plain file, one full case name per line |
| `--cases` | `CTS_CASES` | unset | comma separated patterns (`--deqp-case`), used when no caselist |
| `--surface-type` | `CTS_SURFACE_TYPE` | `auto` | `auto` picks `window` when a DRM connector is connected and a Wayland/X session exists, else `pbuffer` |
| `--wsi` | `CTS_WSI` | unset | `--deqp-wsi` (for example `wayland` for the WSI surface cases) |
| `--timeout` | `CTS_TIMEOUT` | `1800` | seconds bound of one CTS run |
| `--required` | `CTS_REQUIRED` | `0` | `1` makes a missing fixture or hardware stack FAIL |
| `--iterations` | `CTS_ITERATIONS` | `3` | measured samples |
| `--warmup` | `CTS_WARMUP` | `1` | discarded runs |
| `--max-wall-s` | `CTS_MAX_WALL_S` | unset | optional wall time goal |
| `--min-pass` | `CTS_MIN_PASS` | unset | optional Pass count goal |

Suggested bounded Vulkan patterns: `dEQP-VK.api.*`, `dEQP-VK.memory.allocation.*`,
`dEQP-VK.pipeline.*`, `dEQP-VK.synchronization.basic.*`, `dEQP-VK.wsi.wayland.*`.
Validate the exact names against the caselists shipped with your CTS build.
