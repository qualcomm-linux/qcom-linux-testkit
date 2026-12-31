# Video_V4L2_Decode_Random_Seek_Concurrency

WORKERS decoder instances in separate processes, each with its own codec rotation, plan and seed, alternating IDR and random seeks, seeking independently at the same time.

Even-numbered instances run IDR seeks and odd-numbered ones random seeks. Every instance verifies its own seeks by frame MD5 (isolation of state) while the others run, and the kernel log has no codec fault.

## Standalone usage

```sh
cd Runner/suites/Multimedia/Video/Video_V4L2_Decode_Random_Seek_Concurrency
./run.sh --streams /path/video_clips_iris.tar.gz --app /path/iris_v4l2_test
```

The script needs no LAVA and no network. The verdict is written to
`Video_V4L2_Decode_Random_Seek_Concurrency.res` in the working directory and evidence to `results/Video_V4L2_Decode_Random_Seek_Concurrency/run-*`.
`./run.sh --help` lists the options, which have the same defaults as the YAML
params: `--streams`, `--app`, `--app-dir`, `--codecs` (default `h264 hevc vp9 av1`),
`--av1-clip`, `--seek-count` (20), `--seed` (random, logged), `--timeout` (120),
`--gen-frames` (150), `--gop` (15), `--iterations` (3), `--workers` (2),
`--samples` (5), `--max-seek-overhead-ms`.

## How it works

- AVC and HEVC streams are encoded on the device with the GStreamer
  `v4l2h264enc`/`v4l2h265enc` elements (320x240 ball pattern, key frame every
  `--gop` frames). Without the encoder the bundled iris clip is used. VP9 uses the
  bundled IVF clip, AV1 the clip of `--av1-clip`.
- `Runner/utils/video_seek_tool.py` parses the stream for frame count and key
  frames (Annex-B NAL types, VP9 and AV1 IVF frame headers), builds a seeded
  plan of seek positions and IDR targets, stages the decoder JSON with a `DynamicCommands` array and compares the
  decoded YUV against the plain decode of the same stream frame by frame (MD5).
- DynamicCommands entries follow the iris_v4l2_test config parser
  (quic/v4l-video-test-app `ConfigParser.cpp`, `V4l2Codec::setDynamicCommands`):
  `{"Id": "IDRSeek"|"RandomSeek", "Vtype": "String", "Value": "<target>", "Fnum": n}`.
  The app runs a command when its input frame counter reaches `Fnum`, stops and
  restarts the OUTPUT queue, seeks the parser and sets the counter to the
  target. IDRSeek takes the target frame from `Value`; RandomSeek picks its own
  target (`rand()` seeded with the time) and logs `Random seek to <n>`. The
  suite reads the performed seeks from the app log, so `--seed` reproduces the
  seek positions and IDR targets, not the RandomSeek targets.
- Up to `InputBufferCount` queued input frames are dropped when a seek stops the
  OUTPUT queue, so IDR targets are taken outside that window (a key frame more
  than that many frames before the seek, or after it), where the restart is
  visible in the output. The next IDRSeek comes at least `InputBufferCount` + 9
  frames after the previous target (8 frames for the decoder's output latency).
- RandomSeek: the app only waits for the lowest pending `Fnum`, so a target above
  it stops every later command. The first random seek falls inside the first
  second and the others in the last frames of the stream.
- Every decode must end with the drain LAST buffer (`last flag for drain arrived`
  in the app log) and the plain decode must hold every frame of the stream
  (NV12 frames without stride padding). `iris_v4l2_test` ends a decode with status 0
  on a transient mem2mem `poll error received` (both queues empty); the FAIL
  reason then names it.

## Image matrix

| Image | Decoder | Result |
| --- | --- | --- |
| base (upstream `qcom_iris`) | iris decoder nodes | runs |
| overlay (Config 2, `iris-video-dlkm`) | iris decoder nodes | runs |

## SKIP conditions

- `iris_v4l2_test` missing, or its binary has no `RandomSeek`/`IDRSeek` strings.
- Codec not enumerated by `v4l2-ctl --list-formats-out`, clip missing, no AV1
  clip, fewer than `InputBufferCount` + 8 frames or no key frame parsed (per
  codec; SKIP overall when no codec could run).
- Unreadable kernel log.

A hang past `--timeout`, a frame MD5 mismatch, a stale or repeated frame, an app
error marker or a codec kernel fault is FAIL. The console prints the plan with its
seed, every app command line, the per-run frame check (runs, discontinuities,
unmatched frames, drain LAST buffers, poll errors) on PASS and FAIL and the
deciding app log lines on FAIL.
