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
Hardware limits (a decoder that supports fewer sessions) show as a FAIL of that
session with its log tail on the console; lower `--clients` to probe the limit.

Parameters: `--clients`, `--codecs`, `--frames` (default 300, 10 s at 30 fps),
`--framerate`, `--timeout`, `--load-workers` (busy-loop CPU load, default 0),
`--decoder-args`, `--keep-work`. SKIP: a decoder, demuxer, muxer, parser or encoder
element is missing (named in the message); GStreamer absent.

## Standalone usage

```sh
cd Runner/suites/Multimedia/GSTreamer/Video/Video_Decode_Stream_Robustness_Concurrency
./run.sh --codecs h265 --clients 3 --load-workers 2
cat Video_Decode_Stream_Robustness_Concurrency.res
```

Logs per session: `results/Video_Decode_Stream_Robustness_Concurrency/`.
