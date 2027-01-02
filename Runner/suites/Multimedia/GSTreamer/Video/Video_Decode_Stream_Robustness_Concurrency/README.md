# Video_Decode_Stream_Robustness_Concurrency

Overlapping V4L2 decode sessions (PRD PR77441), base and overlay build. Clips are
generated on the target (software encoder) and played in real time (`sync=true`)
so the sessions really overlap.

Per enabled codec (h264, h265: MPEG-TS; vp9: WebM):

1. `same_<codec>`: `--clients` sessions (2..8) decode the same clean clip at once.
2. `mixed_<codec>`: `--clients - 1` clean sessions plus one session on a
   byte-damaged copy.

Every session is judged on its own log: clean = EOS, rc 0, no GStreamer error and
decoded buffers equal parsed access units; damaged = no hang, no crash. A round
also FAILs when the sessions did not overlap (last start not before the first end of
a clean session). Kernel faults attributed to `qcom-iris|venus|v4l2|vb2|...` FAIL.
`--clients auto` (the default) first opens the codec decoder node until the
driver refuses another instance (iris EBUSY, venus and msm_vidc EAGAIN at their
session limit) and runs that many sessions, with a generic bound of 8; the count
and the refusing errno are printed. When the node or the count cannot be found
the suite runs 2 sessions and says so. The capacity probe is bounded by
`GST_PROBE_TIMEOUT` (default 60 s); an open of the node that does not return in
that time FAILs, with the video node inventory and the hung-task and codec
kernel lines. The kernel-fault window starts before this probe. In a mixed round,
a damaged session that ended before the last clean session started is logged. An explicit `--clients` above the
detected capacity SKIPs naming it; a session refused at or below it FAILs with
its log tail on the console.

Without a VP9 encoder on the image (no image ships `vp9enc`/vpx), the VP9
rounds decode the VP9 stream of `--clip-path` (VIDEO_CLIP_PATH: a directory, a clip
or a tar archive, such as the `video_clips_iris.tar.gz` clip pack, whose
`320_240_10fps.ivf` is VP9, when the LAVA controller stages it there), remuxed
to WebM with `ivfparse ! vp9parse ! webmmux`, and judge the
clean sessions like a lab clip (EOS, no error, decoded >= 1). Without such a
clip they SKIP saying so. Images and what they ship: see the per-image table
in [Video_Decode_Stream_Robustness](../Video_Decode_Stream_Robustness/README.md#per-image-applicability).

Parameters: `--clients` (default `auto`), `--codecs`, `--frames` (default 300, 10 s at 30 fps),
`--framerate`, `--timeout`, `--load-workers` (busy-loop CPU load, default 0),
`--clip-path`, `--decoder-args`, `--keep-work`. SKIP: a decoder, demuxer, muxer, parser or encoder
element is missing (named in the message); GStreamer absent.

## Standalone usage

```sh
cd Runner/suites/Multimedia/GSTreamer/Video/Video_Decode_Stream_Robustness_Concurrency
./run.sh --codecs h265 --clients 3 --load-workers 2
cat Video_Decode_Stream_Robustness_Concurrency.res
```

Logs per session: `results/Video_Decode_Stream_Robustness_Concurrency/`.
