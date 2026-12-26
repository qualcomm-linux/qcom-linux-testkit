# Video_V4L2_Encode_Temporal_Layers_Concurrency

Overlapping hierarchical-P encoder sessions on the V4L2 codec (iris or venus), as a
product runs a recording together with a video call.

Scenarios per size: `same-<codec>` (N sessions of one codec), `load-<codec>` (the same
with one CPU busy loop per CPU) and `mixed` (AVC and HEVC sessions together, when both
are in `--codecs`). Session i uses layer count `2 + i%3` and its own files.

Assertions: every session exits cleanly, its stream has the temporal-id cycle of its
own layer count (sessions did not share layer state), its base layer holds
`FRAMES/2^(L-1)` frames and decodes, and no codec kernel fault is logged in the
window. A driver refusing a further session is a FAIL, the codec supports several.
Start and end epochs of the sessions are printed per group.

## Standalone usage

```
./run.sh [--app PATH] [--codecs "avc hevc"] [--sizes 1280x720] [--frames 48]
         [--workers 2] [--bg-load 1] [--timeout 300] [--fps 30]
```

YAML params: `APP`, `APP_FALLBACK_DIR`, `CODECS`, `SIZES`, `FRAMES`, `TIMEOUT`, `FPS`,
`WORKERS`, `BG_LOAD`.

## SKIP conditions

python3 or `iris_v4l2_test` absent, no codec device, hierarchical controls not exposed
for a codec, or the size or layer count exceeds the reported range.
