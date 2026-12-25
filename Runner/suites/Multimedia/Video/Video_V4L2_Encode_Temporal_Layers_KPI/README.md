# Video_V4L2_Encode_Temporal_Layers_KPI

Encoder throughput and bitrate with 1 (no hierarchy), 2, 3 and 4 temporal layers.

Workload: generated NV12 moving pattern (`--frames`, default 48, at `--sizes`), VBR
8 Mbit/s target, one `iris_v4l2_test` encode session per sample. Build: the image under
test (base or overlay), reported with the kernel version.

Metrics per codec, size and layer count, after `--warmup` unmeasured runs and `--samples`
measured runs: `fps` = frames / wall time of the whole session (it includes session
setup, so compare layer counts with each other, not with a steady-state rate) and
`bitrate_kbps` of the output stream. Min, median and max are printed, and every sample
is written to `results/.../kpi.csv`.

Every sample must also be a valid hierarchical stream (cycle and base layer checks),
otherwise the measurement is invalid and the case FAILs. No threshold is built in:
`--min-fps N` sets an optional goal for the median fps, 0 only reports.

## Standalone usage

```
./run.sh [--app PATH] [--codecs "avc hevc"] [--sizes 1280x720] [--frames 48]
         [--samples 5] [--warmup 1] [--min-fps 0] [--timeout 300] [--fps 30]
```

YAML params: `APP`, `APP_FALLBACK_DIR`, `CODECS`, `SIZES`, `FRAMES`, `TIMEOUT`, `FPS`,
`SAMPLES`, `WARMUP`, `MIN_FPS`.

## SKIP conditions

python3 or `iris_v4l2_test` absent, no codec device, hierarchical controls not exposed
for a codec, or the size exceeds the reported range.
