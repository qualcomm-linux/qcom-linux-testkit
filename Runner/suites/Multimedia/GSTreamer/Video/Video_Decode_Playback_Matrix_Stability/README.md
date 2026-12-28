# Video_Decode_Playback_Matrix_Stability

Stability level of the V4L2 decode playback matrix. Base and overlay build.

One clip (default H.264 1280x720 30 fps mp4, 90 frames, produced by the V4L2
encoder) is played `ITERATIONS` times in realtime mode (`sync=true`). Every
iteration must reach EOS, select the v4l2 decoder (no software decoder), report
the stream WxH, decode exactly the expected frame count and drop no frame. After
the run it checks that no gst-launch process is left, prints MemAvailable and
Slab before/after (optional `MAX_MEM_DROP_KB` limit; system-wide memory is
report-only by default) and fails on new codec-driver errors in dmesg (baseline
subtracted). The first failing iteration stops the run and its log tail is
printed.

## Parameters (YAML param = option)

`VIDEO_CODEC --codec`, `VIDEO_WXH --wxh`, `VIDEO_FPS --fps`, `VIDEO_FRAMES --frames`,
`VIDEO_CONTAINER --container`, `ITERATIONS --iterations` (20),
`DURATION --duration` (0 = off; when > 0 iterate until SEC elapsed, ITERATIONS ignored),
`VIDEO_STACK --stack`, `MAX_MEM_DROP_KB --max-mem-drop-kb`, `MAX_SLAB_GROWTH_KB --max-slab-growth-kb`, `MAX_FD_GROWTH --max-fd-growth` (optional gates, report-only when empty), `VIDEO_CLIP_FILE --clip-file` (decode this clip instead of generating one; the codec/size/fps/frames options must describe it; without it an absent or failing V4L2 encoder SKIPs the suite), `REQUIRE --require`.

## SKIP reasons

No V4L2 decoder or encoder element, clip generation failed, or fewer than two
iterations completed (duration too short). Reasons are printed.

## Standalone usage

```
cd Runner/suites/Multimedia/GSTreamer/Video/Video_Decode_Playback_Matrix_Stability
./run.sh --iterations 20
cat Video_Decode_Playback_Matrix_Stability.res
```

Evidence: `results/Video_Decode_Playback_Matrix_Stability/run-*/` with
`iterations.tsv`, per-iteration logs and dmesg captures.
