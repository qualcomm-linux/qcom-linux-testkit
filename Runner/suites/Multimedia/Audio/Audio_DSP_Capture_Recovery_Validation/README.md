# Audio_DSP_Capture_Recovery_Validation

Validate ALSA capture before and after a synthetic crash of the DSP that owns
the sound card: every requested frame must arrive and the samples must not be
all zeros, both times. Config 1/base image only: on the Config 2/overlay image
PipeWire and AudioReach own the capture PCMs and the suite skips (see below).

Yocto uses image-provided tools. Debian, Ubuntu and CentOS may recover missing
mapped commands through the shared package provider, respecting privilege and
image-only/recovery opt-outs. Logs are retained under
`results/Audio_DSP_Capture_Recovery_Validation/run-*` and the result is
`Audio_DSP_Capture_Recovery_Validation.res` in the working directory.

Run `./run.sh --exercise 1` as root on an isolated target with a capture route.
Run `./run.sh --help` for all options.

| Option | Default | Purpose |
| --- | --- | --- |
| `--exercise` | `0` | Explicit opt-in on an isolated target, crashes the DSP |
| `--card-id` | runtime discovery | Optional stable ALSA card ID override |
| `--capture-pcm` | runtime discovery | Optional capture PCM number override |
| `--processor` | runtime discovery | Optional exact remoteproc name or owner device name override |
| `--capture-mixer` | none | Mixer settings `<control>=<value>;...` applied before every capture |
| `--timeout` | `60` | Per-operation and recovery deadline in seconds |
| `--capture-seconds` | `2` | Baseline and recovered capture duration |
| `--rate` | `48000` | Capture sample rate, converted by plughw to the PCM rate |
| `--channels` | `1` | Capture channel count, converted by plughw to the PCM channels |

The card and its DSP are discovered as in Audio_DSP_Idle_Recovery_Validation:
runtime component links, else enabled sound-card `sound-dai` references below
the DSP's DT node. An explicit `--capture-pcm` selects that PCM (the UCM
microphone device is enabled only when it is on the same PCM) and fails when
the card does not register it. Otherwise the capture PCM is the image UCM HiFi
microphone device of that card, else the only capture PCM. A card without a
capture PCM skips. The mixer state of the card is saved, the UCM device is enabled and
`--capture-mixer` applied before the baseline, and all three are applied again
on the recovered card, because the restart recreates the card and its
controls. The saved mixer state is restored on exit.

Each capture is `arecord -D plughw:CARD=<id>,DEV=<pcm> -t wav -f S16_LE` for
`--capture-seconds`. It passes when arecord succeeds without an overrun or
error, the WAV data holds at least rate x channels x 2 x seconds bytes, and
the shared WAV validator finds nonzero samples.

The crash is a watchdog crash through the remoteproc debugfs `crash` control
(`CONFIG_DEBUG_FS`, recovery policy `enabled`). Recovery needs the kernel's
`handling crash` and `remote processor <name> is now up` messages for the
instance, then the card must come back with a new sysfs inode (freed and
registered again) and the same capture PCM within `--timeout`. A recovery that
does not complete logs the blocked kernel tasks with their stacks.

Three kernel-log windows are scanned: the baseline capture, the recovery (from
the crash injection through the card re-registration and route restore, up to
the recovered capture) and the recovered capture. Fault blocks attributed to
the DSP or the audio stack and DSP or ASoC error lines fail the test. In the
recovery window the `crash detected` and `handling crash` lines of the
injected crash are expected, as exact lines; any further crash line counts.
Each scan prints its window and patterns, every benign and counted line with
its rule and a `collected/benign/counted` summary, and a FAIL names the first
counted line. Every arecord, alsactl, alsaucm and amixer command and the crash
write are printed before they run.

On the AudioReach overlay (Config 2, `packagegroup-audioreach`, detected from
the loaded `audioreach` modules) PipeWire and the AudioReach graph own the
capture PCMs, so the suite skips there: it validates the base ALSA path. The
LAVA definition enables the crash with `EXERCISE: "1"`; direct runs still need
`--exercise 1`. The test proves digital capture, not acoustic input.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
