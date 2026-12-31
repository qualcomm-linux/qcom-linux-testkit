# Video_V4L2_Max_Sessions_Concurrency

Run the mixed workload at the session limit of the real streams and require a clean refusal of the next session while it runs.

Level: concurrency. Applies to base and overlay builds with the iris or venus V4L2 codec driver.
Covers the combined encode and decode session limit of the video codec (PRD PR03151).

## Parameters

| Option | Default | Purpose |
| --- | --- | --- |
| `--app` | installed | `iris_v4l2_test` binary |
| `--app-dir` | unset | Directory with a staged `iris_v4l2_test`, used when none is installed |
| `--timeout` | `180` | Per-session deadline in seconds |
| `--max-sessions` | `auto` | `auto` finds the driver's own limit: the codec nodes are opened alone until an open is refused (the instance cap, for example `EBUSY` from iris), then the mixed workload is opened up to that cap until a session is refused (the resource limit, `ENOMEM` at `REQBUFS` or a `STREAMON` refusal). Without an open refusal the search stops at a generic safety bound of 256 sessions (lower when the open-file limit is lower), which is logged as such. `N` caps the search at `N` sessions instead (operator override). The detected limit, the refusal stage and errno, and the source of the cap (`detected`, safety bound or `cli`) are printed |
| `--frames` | `30` | Frames of each 720p AVC encoder session |
| `--hd-frames` | `20` | Frames of each 1080p decoder session |
| `--dec-size` | `1920x1080` | Decoder frame size, must be inside the `ENUM_FRAMESIZES` range the decoder and encoder nodes report for AVC (HEVC decoders are left out when HEVC does not fit); otherwise the suite SKIPs and prints the offered range |
| `--enc-size` | `1280x720` | Encoder frame size, must be inside the encoder's AVC `ENUM_FRAMESIZES` range, otherwise SKIP with the offered range |
| `--enc-client` | `auto` | Encoder client. `auto` uses `iris_v4l2_test`. When it fails with its known client limitation (`VIDIOC_QUERYBUF failed while allocating mmap buf`, the upstream iris driver) and `v4l2-ctl` encodes the same input on the same node with the same controls (profile, level, rate control mode, frame-level rate control, bitrate, header mode, printed as set and as read back), every encoder session of the run uses `v4l2-ctl`, and the console says which client ran. Any other `iris_v4l2_test` failure, or both failing, is a FAIL. `iris_v4l2_test` or `v4l2-ctl` forces one |
| `--enc-profile` | `auto` | AVC encoder profile. `auto` takes the first of high, main and baseline in the encoder's profile menu (`QUERYMENU`), with no profile control set when the menu is not registered. `high`, `main` or `baseline` selects one, SKIP when the menu does not offer it. HEVC encodes use main, and HEVC decoders are left out when the HEVC menu has no main |
| `--fps` | `auto` | Encoder frame rate. `auto` uses 30 when the encoder offers it at both sizes (`ENUM_FRAMEINTERVALS`, NV12), otherwise the nearest offered rate, and 30 when the encoder enumerates no intervals. `N` selects that rate, SKIP when it is outside the offered range. The v4l2-ctl encoder client cannot set a rate (single-plane `VIDIOC_S_PARM`), so its sessions run at the rate a fresh handle reports (`VIDIOC_G_PARM`): a detected rate is replaced by it and printed, and an `N` that differs from it SKIPs. The selected profile, level and rate are printed with their source (`detected`, `cli` or `default`) |

The LAVA YAML maps each parameter to the option of the same name (upper case). An installed
`iris_v4l2_test` takes precedence over the staged copy in `/home/testkit-media/tools/Lava_binaries`.
No clip bundle is needed, the inputs are generated. About 1 GiB free space under the working
directory is needed with the defaults, otherwise the suite SKIPs and names the amount.

## What it checks

1. Discovers the limit as the functional suite does.
2. Generates a deterministic NV12 clip (no download), encodes `--dec-size` streams of the decoder codecs of the run (AVC, and HEVC when both nodes offer it) with the codec itself, decodes each alone and keeps the MD5 of its output as the reference. When `iris_v4l2_test` fails with its known client limitation the same input is encoded with `v4l2-ctl` on the same node, as `--enc-client` describes, and the console says which client ran.
3. Starts `limit` separate processes together, half decoders (`iris_v4l2_test`) and half AVC encoders (`iris_v4l2_test`, or `v4l2-ctl` when the encoder client fell back to it), each with its own JSON, output and log (one process per session, so every session has its own exit status and timing).
4. When every session has output data, opens more sessions through the bundled client, which is given the nodes found at start (a driver at its limit refuses even the open that enumerates them). When the discovery refusal was at open (the instance cap, the same for every session) one more session is tried and must be refused. When it was at `S_FMT`, `REQBUFS` or `STREAMON` the discovery limit comes from idle sessions, which hold other resources than real streams, so client sessions are added up to the search cap until one is refused. When some were accepted first, the real set is raised by that many and run again (at most 4 rounds, a generic bound, within the search cap and the free space), until the first client session opened next to the real set is refused, or a raised real set has sessions refused at admission (`REQBUFS` or `STREAMON`, no output) while the others run, which keeps the set before it. The PASS line names the refused session, the real sessions and any client sessions that ran next to them. An instance cap exceeded at open is a FAIL; no refusal up to the search cap is a SKIP. If a session of the judged set failed, the run FAILs without a retry. If a session ended cleanly before the attempt finished the run is repeated with twice the frames, up to three times, and then SKIPs (a refusal cannot be proven against a session that already ended).
5. Each decoder must exit 0, write the expected frame count and match the solo decode MD5. Each encoder must exit 0 and its stream must decode to the full frame count (also FFmpeg frame count and PSNR when `VIDEO_VERIFY=on` and ffmpeg exist).
6. The discovery limit must be unchanged afterwards and the kernel log must hold no codec fault.

The console prints one `[session] launch` line per session in launch order (tag, role, codec, size, frames, encoder
controls, worker PID, the exact `iris_v4l2_test` or `v4l2-ctl` command and its log), then one `[session] end` line per session with its
exit status, signal, duration and app PID, and the coredump backtrace of a session that died from a signal. Each
`video_session_client.py` call is printed as a `[client] cmd:` line with its end status. The full launch of each
session, with its JSON, is in `<tag>.run.out` next to its log.

The mix is a single codec core shared by all sessions, so the limit is the one of this mix, not a fixed number per board.

## Standalone usage

Copy the repository (or `Runner/utils` and this directory) to the target and run as root:

```sh
cd Runner/suites/Multimedia/Video/Video_V4L2_Max_Sessions_Concurrency
./run.sh --help
./run.sh                    # detect the session limit
./run.sh --max-sessions 8   # search at most 8 sessions (override)
```

The verdict is the same as in LAVA: the result is `Video_V4L2_Max_Sessions_Concurrency.res` in the working directory and the
logs are under `results/Video_V4L2_Max_Sessions_Concurrency/run-*`. No network or LAVA helper is used. The session client is
`Runner/utils/video_session_client.py` (needs `python3`).

## Known limits

The session client starts a decoder session without feeding a bitstream, as the decoder capture
queue only starts once the stream header is parsed. The limit it finds is the driver admission
limit on formats and sizes; the load a session adds also depends on its frame rate, so a session
that the real run adds on top of the discovered limit can still be refused and then FAILs.
