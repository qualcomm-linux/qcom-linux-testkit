# Video_Decode_DRC_Concurrency

Concurrency validation of DRC: several overlapping decode sessions on the hardware decoders (PRD FR82787).

Build requirement: base and overlay builds (V4L2 stateful decoder, GStreamer with the v4l2 plugin).

## What it checks

`--sessions` (2 to 8) gst-launch decodes start together and are waited for individually; sessions alternate between `--seq-a` and `--seq-b` and rotate through the codecs that have a decoder. Round one runs idle, round two under `--load-workers` CPU burners (0 disables it). Every session is judged on its own log: ordered caps transitions, exact frames per segment, EOS, no error. A session that fails because the decoder refuses a second instance is a FAIL: the codec driver is expected to accept concurrent sessions. The kernel log is checked at the end.

Sessions are paced at 30 fps, started together on a barrier file and each records its start and end (uptime centiseconds). A round FAILs, with the intervals on the console, when the sessions share no common instant, since then concurrent DRC was not exercised.

## Parameters

| Option | YAML param | Default |
|---|---|---|
| `--codecs` | `DRC_CODECS` | `h264,h265` |
| `--sessions` | `DRC_SESSIONS` | `2` |
| `--frames` | `DRC_FRAMES` | `30` |
| `--stack` | `VIDEO_STACK` | `auto` |
| `--load-workers` | `DRC_LOAD_WORKERS` | `2` |
| `--timeout` | `DRC_TIMEOUT` | `240` |

## SKIP conditions

- no decoder for any selected codec, no encoder to build a stream, or a segment above the decoder size range.

## Standalone usage

```sh
cd Runner/suites/Multimedia/GSTreamer/Video/Video_Decode_DRC_Concurrency
./run.sh --help
./run.sh
cat Video_Decode_DRC_Concurrency.res
```

No LAVA, network or controller is needed. Evidence (streams, gst-launch logs, kernel log extracts) is kept under `results/Video_Decode_DRC_Concurrency/`. The result file holds `Video_Decode_DRC_Concurrency PASS|FAIL|SKIP`; the script always exits 0.
