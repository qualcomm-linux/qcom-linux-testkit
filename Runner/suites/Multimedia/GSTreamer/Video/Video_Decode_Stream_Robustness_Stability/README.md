# Video_Decode_Stream_Robustness_Stability

Repeated decode of a clean and a byte-damaged stream per codec (PRD PR77441), base
and overlay build. Clips are generated once; each iteration decodes every clip.

Per iteration: the clean clip must reach EOS with every parsed buffer decoded and
no error, the damaged clip must not hang or crash, no pipeline process
(`gst-launch-1.0` or the `video_stream_client.py` python3 client) may remain, and
the open `/dev/video*` and `/dev/media*` handles of processes started during the
run must not grow beyond `--max-fd-growth` from iteration 1 (processes running
before iteration 1 belong to other components and are not counted). A line with the system resource snapshot is printed per iteration.
The run stops at the first failing iteration and names it. At the end the decoder
elements must still be registered (the element cache is dropped first, so
gst-inspect probes again, bounded by `GST_PROBE_TIMEOUT`), and from 4 iterations on the trend of
kernel-held memory (`system_resource_trend_growth`, iteration 1 is warm-up) must not
exceed `--max-kernel-growth-kb` in both median and trimmed mean. The measured kernel-held
memory is printed per iteration. The default (32768 kB) is borrowed from the BWMON
stability suite and is a catch-gross-leak ceiling; the per-iteration series printed by
the LAVA runs is the basis for tightening it.

Without a VP9 encoder on the image (no image ships `vp9enc`/vpx), the VP9
clips decode the VP9 stream of `--clip-path` (VIDEO_CLIP_PATH: a directory, a clip
or a tar archive, such as the `video_clips_iris.tar.gz` clip pack, whose
`320_240_10fps.ivf` is VP9, when the LAVA controller stages it there), remuxed
to WebM with `ivfparse ! vp9parse ! webmmux`, and judge the
clean sessions like a lab clip (EOS, no error, decoded >= 1). Without such a
clip they SKIP saying so. Images and what they ship: see the per-image table
in [Video_Decode_Stream_Robustness](../Video_Decode_Stream_Robustness/README.md#per-image-applicability).

Parameters: `--iterations` (default 10), `--duration` (seconds, 0 = off; one of the
two limits is required), `--codecs`, `--frames`, `--framerate`, `--timeout`,
`--max-kernel-growth-kb`, `--max-fd-growth`, `--clip-path`, `--decoder-args`, `--keep-work`.
SKIP: GStreamer absent or no clip could be generated (missing element named);
the kernel-fault gate still runs before that SKIP.

## Standalone usage

```sh
cd Runner/suites/Multimedia/GSTreamer/Video/Video_Decode_Stream_Robustness_Stability
./run.sh --iterations 20 --codecs h264,h265
cat Video_Decode_Stream_Robustness_Stability.res
```

Logs per pipeline: `results/Video_Decode_Stream_Robustness_Stability/`.
