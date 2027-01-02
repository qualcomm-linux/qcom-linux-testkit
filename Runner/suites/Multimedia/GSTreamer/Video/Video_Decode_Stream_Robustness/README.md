# Video_Decode_Stream_Robustness

Functional robustness of the V4L2 hardware decoders on non-standard streams
(PRD PR77441). Base and overlay build; the decoder elements `v4l2h264dec`,
`v4l2h265dec` and `v4l2vp9dec` come from the image's iris/venus stack.

## What it checks

Streams are generated on the target from software encoder output (`x264enc`,
`x265enc`, `vp9enc`; the V4L2 H.264/H.265 encoders are the fallback), so the
input does not depend on the hardware encoder.

On an image without a VP9 encoder, the standard VP9 rows (`webm_vp9`,
`webm_vp9_vorbis`, `trunc_vp9`, `damaged_vp9` and the seeks of the first two)
decode the VP9 stream of the lab clips instead: the first VP9 IVF clip of
`VIDEO_CLIP_PATH`, remuxed to WebM with `ivfparse ! vp9parse ! webmmux` so only
real key frames are marked and indexed, or the first VP9 WebM clip; clips named
like damaged or truncated streams are never taken. `webm_vp9_vorbis` muxes that
stream with an `audiotestsrc ! vorbisenc` branch. The clean ones are judged like
a lab clip (decoded >= 1, counts printed). Without `vp9parse` the seeks of
these rows SKIP naming it, and a remux that fails with every element present,
or a failed copy of the WebM clip, FAILs them. `VIDEO_CLIP_PATH` takes a
directory, a clip or a tar archive, such as the `video_clips_iris.tar.gz`
clip pack (its `320_240_10fps.ivf` is VP9) when the LAVA controller stages it
there. Rows that need a generated stream (`size_vp9_*`, `vfr_vp9`) SKIP naming
the missing encoder.

| Row | Class | Stream |
|---|---|---|
| `ts_h264`, `ts_h265` | clean | MPEG-TS, HEVC and H.264 |
| `webm_vp9` | clean | WebM VP9 (the lab VP9 stream without a VP9 encoder) |
| `webm_vp9_vorbis` | clean | WebM VP9 with Vorbis audio branch (the lab VP9 stream plus generated Vorbis without a VP9 encoder) |
| `mp4_editlist_<codec>` | clean | MP4 whose first timestamp is 500 ms (muxer writes `elst`) |
| `size_<codec>_<WxH>` | clean | 352x576, 1024x768, 322x242 (not a multiple of 16) |
| `vfr_<codec>` | clean | random 30 % frame drops give variable timestamps |
| `noparams_<codec>` | survive | byte-stream with the first quarter (parameter sets) cut |
| `trunc_<codec>` | eos | last 5 % of the file removed (incomplete last frame) |
| `damaged_<codec>` | survive | 8 x 16 bytes overwritten between 20 % and 90 % |
| `<row>.seek` | seek | `VIDEO_SEEK_COUNT` flush+accurate seeks to seeded random positions |
| `lab_<file>` | by name (clean lab clips: EOS, no errors, decoded >= 1; counts printed) | every clip of `VIDEO_CLIP_PATH` (TS, MP4, WebM/MKV, VP9 IVF, H.264/H.265 byte-stream; names with damag/corrupt/broken/noparam: survive, trunc: eos); other files are logged as skipped |

Verdicts:

* **clean**: rc 0, `Got EOS`, no GStreamer error, and (generated clips only) the number of buffers
  after the decoder equals the number of parsed access units before it.
  The counts are exact pad-probe counts taken by `Runner/utils/video_stream_client.py`
  (python3-gi). Without python3-gi only coalescing `identity` notifications
  exist, so the count comparison is not made and EOS plus decoded output >= 1
  decides (the log line says `count_source=notify`).
* **eos**: rc 0 and EOS (errors on the cut tail are tolerated).
* **survive**: no hang past `--timeout`, no crash (signal exit, SIGSEGV);
  decode errors and an error exit are allowed.
* Kernel: faults in the run window attributed to `qcom-iris|venus|v4l2|vb2|...`
  (`kernel_log_filter_faults`, so unrelated drivers do not fail the suite) FAIL.
* Seek rows (client in `Runner/utils/video_stream_client.py`; a watchdog names the phase of a hang in the log): each seek finishes (ASYNC_DONE) within the timeout, buffers flow
  after the flush and the stream still reaches EOS. After the last seek the rest plays out
  unsynchronised, so a clip longer than the timeout is not a hang; only a stall of the timeout
  with no buffer reaching the sink FAILs. The shell bounds a seek row by
  (seek count + 2) x (timeout + 20 s) plus the clip length, and a real-time play by the timeout
  plus the clip length.

## SKIP conditions

* GStreamer tools absent (whole suite).
* A row: decoder element for the codec, demuxer, muxer, parser or encoder is not
  registered (the exact names are printed); the muxer wrote no `elst` atom; a
  byte mutation does not fit the file.
* Not a SKIP: a V4L2 decoder that was registered when the suite started and is
  gone later, an H.264/H.265 decoder missing while the codec driver is bound and
  the video4linux2 plugin is installed, a decoder probe that did not return
  within `GST_PROBE_TIMEOUT` or found the codec driver down, or a present
  encoder that fails to generate the stream. These FAIL and print the codec fatal kernel lines (a
  codec that crashed earlier in the boot no longer opens). The kernel gate also
  FAILs on codec firmware system errors, watchdogs, failed firmware boots and
  SMMU faults on the codec's stream IDs.
* Seek rows: python3 with `gi` and GStreamer bindings missing, or, for a lab clip (`--clip-path`) only, a demuxer that reports no duration and refuses the seek. A suite-generated clip passes its known length to the client, so a refused seek on it is a FAIL.
* VP9 rows that need a generated stream (`size_vp9_*`, `vfr_vp9`) on an image without a VP9 encoder (no image ships `vp9enc`/vpx). The standard VP9 rows then need a VP9 clip in `VIDEO_CLIP_PATH`; without one they SKIP saying so.
* A seek hang stays FAIL. The console then prints the client phase, the kernel log tail and a control run of the same seeks with a software decoder (avdec_*), which shows whether the hang follows the V4L2 decoder.

## Parameters

`--codecs` (VIDEO_CODECS), `--cases` (row-name substrings), `--frames`,
`--framerate`, `--timeout` (per pipeline, default 60 s), `--seek-count`
(0 disables), `--seek-seed`, `--decoder-args` (`auto`, `none` or properties),
`--clip-path` (directory, clip or tar archive), `--keep-work`, `--gst-debug`.
A bad option or number, or a `--clip-path` that is not a readable directory,
clip or archive, publishes FAIL.

## Per-image applicability

| Image | Ships | Expected |
|---|---|---|
| `qcom-multimedia-image` (base) | GStreamer with plugins-good (the `v4l2` decoders), plugins-bad (`ivfparse`, parsers) and the Python bindings ([qcom-multimedia-image.bb#L14-L18](https://github.com/qualcomm-linux/meta-qcom-distro/blob/330e65edac8a1bf652fa56435ba6de53128d28e2/recipes-products/images/qcom-multimedia-image.bb#L14-L18)); the upstream iris/venus driver; no VP9 encoder | runs; VP9 from the lab clips |
| `qcom-multimedia-proprietary-image` (overlay) | the base set plus `iris-video-dlkm` ([qcom-multimedia-proprietary-image.bb#L20](https://github.com/qualcomm-linux/meta-qcom-distro/blob/330e65edac8a1bf652fa56435ba6de53128d28e2/recipes-products/images/qcom-multimedia-proprietary-image.bb#L20)) | runs; VP9 from the lab clips |
| images without GStreamer | - | SKIP, GStreamer tools absent |

The Concurrency and Stability suites use the same table.

## Standalone usage

```sh
cd Runner/suites/Multimedia/GSTreamer/Video/Video_Decode_Stream_Robustness
./run.sh --codecs h265 --cases ts_ --timeout 30
cat Video_Decode_Stream_Robustness.res
```

Logs per row are under `results/Video_Decode_Stream_Robustness/`. The result is
the worst row. The run needs no network or LAVA helper.
