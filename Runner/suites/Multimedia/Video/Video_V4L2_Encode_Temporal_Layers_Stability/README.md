# Video_V4L2_Encode_Temporal_Layers_Stability

Bounded repetition of hierarchical-P encode, temporal-id check and base layer decode on
the V4L2 codec. Iteration i uses codec `CODECS[i % n]`, layer count `2 + i%3`, and every
fourth iteration changes the layer count mid-stream. The first size of `--sizes` is used.

Per iteration: the case passes (cycle, frame count, base layer decode), no codec kernel
fault is logged, no `iris_v4l2_test` process is left, the test shell holds no more file
descriptors than at the start, and the codec device stays bound. MemAvailable and Slab
are printed per iteration but not gated, they are system wide. The first failing
iteration stops the run and is reported with its evidence.

## Standalone usage

```
./run.sh [--app PATH] [--codecs "avc hevc"] [--sizes 1280x720] [--frames 48]
         [--iterations 6] [--duration 0] [--timeout 300] [--fps 30]
```

`--duration N` runs for N seconds instead of a fixed iteration count. YAML params: `APP`,
`APP_FALLBACK_DIR`, `CODECS`, `SIZES`, `FRAMES`, `TIMEOUT`, `FPS`, `ITERATIONS`, `DURATION`.

## SKIP conditions

python3 or `iris_v4l2_test` absent, no codec device, or no listed codec exposes the
hierarchical coding controls.
