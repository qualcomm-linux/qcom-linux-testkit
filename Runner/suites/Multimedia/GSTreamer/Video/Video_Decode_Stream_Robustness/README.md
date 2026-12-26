# Video_Decode_Stream_Robustness

Functional robustness of the V4L2 hardware decoders on non-standard streams
(PRD PR77441). Base and overlay build; the decoder elements `v4l2h264dec`,
`v4l2h265dec` and `v4l2vp9dec` come from the image's iris/venus stack.

## What it checks

Streams are generated on the target from software encoder output (`x264enc`,
`x265enc`, `vp9enc`; the V4L2 H.264/H.265 encoders are the fallback), so the
input does not depend on the hardware encoder.

| Row | Class | Stream |
|---|---|---|
| `ts_h264`, `ts_h265` | clean | MPEG-TS, HEVC and H.264 |
| `webm_vp9_vorbis` | clean | WebM VP9 with Vorbis audio branch |
| `mp4_editlist_<codec>` | clean | MP4 whose first timestamp is 500 ms (muxer writes `elst`) |
| `size_<codec>_<WxH>` | clean | 352x576, 1024x768, 322x242 (not a multiple of 16) |
| `vfr_<codec>` | clean | random 30 % frame drops give variable timestamps |
| `noparams_<codec>` | survive | byte-stream with the first quarter (parameter sets) cut |
| `trunc_<codec>` | eos | last 5 % of the file removed (incomplete last frame) |
| `damaged_<codec>` | survive | 8 x 16 bytes overwritten between 20 % and 90 % |
| `<row>.seek` | seek | `VIDEO_SEEK_COUNT` flush+accurate seeks to seeded random positions |
| `lab_<file>` | by name (clean lab clips: EOS, no errors, decoded >= 1; counts printed) | every clip under `VIDEO_CLIP_PATH` (names with damag/corrupt/broken/noparam: survive, trunc: eos) |

Verdicts:

* **clean**: rc 0, `Got EOS`, no GStreamer error, and (generated clips only) the number of buffers
  after the decoder equals the number of parsed access units before it.
* **eos**: rc 0 and EOS (errors on the cut tail are tolerated).
* **survive**: no hang past `--timeout`, no crash (signal exit, SIGSEGV);
  decode errors and an error exit are allowed.
* Kernel: faults in the run window attributed to `qcom-iris|venus|v4l2|vb2|...`
  (`kernel_log_filter_faults`, so unrelated drivers do not fail the suite) FAIL.
* Seek rows: each seek finishes (ASYNC_DONE) within the timeout, buffers flow
  after the flush and the stream still reaches EOS.

## SKIP conditions

* GStreamer tools absent (whole suite).
* A row: decoder element for the codec, demuxer, muxer, parser or encoder is not
  registered (the exact names are printed); the generator could not produce the
  stream; the muxer wrote no `elst` atom; a byte mutation does not fit the file.
* Seek rows: python3 with `gi` and GStreamer bindings missing, or no duration.

## Parameters

`--codecs` (VIDEO_CODECS), `--cases` (row-name substrings), `--frames`,
`--framerate`, `--timeout` (per pipeline, default 60 s), `--seek-count`
(0 disables), `--seek-seed`, `--decoder-args` (`auto`, `none` or properties),
`--clip-path`, `--keep-work`, `--gst-debug`. A bad option or number publishes FAIL.

## Standalone usage

```sh
cd Runner/suites/Multimedia/GSTreamer/Video/Video_Decode_Stream_Robustness
./run.sh --codecs h265 --cases ts_ --timeout 30
cat Video_Decode_Stream_Robustness.res
```

Logs per row are under `results/Video_Decode_Stream_Robustness/`. The result is
the worst row. The run needs no network or LAVA helper.
