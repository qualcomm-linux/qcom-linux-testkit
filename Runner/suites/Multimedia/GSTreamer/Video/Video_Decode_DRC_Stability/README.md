# Video_Decode_DRC_Stability

Stability validation of DRC: repeated decodes of one DRC stream (PRD FR82787).

Build requirement: base and overlay builds (V4L2 stateful decoder, GStreamer with the v4l2 plugin).

## What it checks

The stream is built once, then decoded `ITERATIONS` times (or for `DURATION` seconds). Every iteration must show the ordered caps transitions and exact frame counts; the first failing iteration is reported. A resource snapshot is taken after every iteration. Iteration 1 is the warm-up; file handles and tasks are compared from its end to the last iteration (`system_resource_growth`), and kernel-held memory is judged on its trend over the iterations (`system_resource_trend_growth`, steady growth only when median and trimmed mean both exceed `--mem-growth-kb`). With fewer than 3 iterations growth is not judged. MemAvailable is reported only. No leftover gst-launch processes and no codec driver faults in the kernel log window of the run (`kernel_log_window_faults`, iris/venus/vidc).

## Parameters

| Option | YAML param | Default |
|---|---|---|
| `--sequence` | `DRC_SEQUENCE` | `1080p_2160p_1080p` |
| `--iterations` | `ITERATIONS` | `10` |
| `--duration` | `DURATION` | `0` (iterations) |
| `--frames` | `DRC_FRAMES` | `30` |
| `--stack` | `VIDEO_STACK` | `auto` |
| `--timeout` | `DRC_TIMEOUT` | `180` |
| `--mem-growth-kb` | | `20480` (kernel_kb growth over the run, judged as a trend, both median and trimmed mean must exceed it) |
| `--file-growth`, `--task-growth` | | `256`, `64` |

## SKIP conditions

- no H.264/HEVC hardware decoder, no encoder, or a segment above the decoder size range.

## Standalone usage

```sh
cd Runner/suites/Multimedia/GSTreamer/Video/Video_Decode_DRC_Stability
./run.sh --help
./run.sh
cat Video_Decode_DRC_Stability.res
```

No LAVA, network or controller is needed. Evidence (streams, gst-launch logs, kernel log extracts) is kept under `results/Video_Decode_DRC_Stability/`. The result file holds `Video_Decode_DRC_Stability PASS|FAIL|SKIP`; the script always exits 0.
