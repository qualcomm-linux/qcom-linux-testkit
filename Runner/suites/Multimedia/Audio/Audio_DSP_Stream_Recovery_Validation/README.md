# Audio_DSP_Stream_Recovery_Validation

Validate stream interruption and playback after a selected DSP synthetic crash,
through PipeWire on the Config 2/overlay image and through ALSA on base images.

Yocto uses image-provided tools. Debian, Ubuntu and CentOS may recover missing
mapped commands through the shared package provider, respecting privilege and
image-only/recovery opt-outs. Custom assets still need provisioning.
Missing optional evidence produces SKIP, an observed
mismatch or malformed evidence produces FAIL. Logs are retained under
`results/Audio_DSP_Stream_Recovery_Validation/run-*` and the result is `Audio_DSP_Stream_Recovery_Validation.res` in the working directory.

Run `./run.sh --exercise 1` on an isolated target with a provisioned playback route.
The runner discovers the card and DSP from runtime component links, falling back
to enabled sound-card `sound-dai` references beneath the DSP's runtime DT node. It uses
the PCM of the image UCM HiFi speaker device, the only playback PCM or a uniquely
enabled mixer route. A UCM device is enabled before the baseline and again on the
recovered card. It logs the selected identities and skips before injection when
discovery is absent or ambiguous. Use the optional selectors below to narrow
discovery, no board-specific values are required when the runtime selection is
unique. Discovery does not start offline DSPs. Run `./run.sh --help` for all options.
Selectors cannot bypass missing ownership evidence. Matched DT references and
the selected card, PCM and DSP are printed to stdout and retained in the logs.

| Option | Default | Purpose |
| --- | --- | --- |
| `--exercise` | `0` | Explicit opt-in on an isolated target |
| `--card-id` | runtime discovery | Optional stable ALSA card ID override |
| `--pcm` | runtime discovery | Optional hardware playback PCM number override |
| `--processor` | runtime discovery | Optional exact remoteproc name or owner device name override |
| `--timeout` | `60` | Per-operation and recovery deadline in seconds |
| `--play-seconds` | `2` | Baseline and recovered playback duration |
| `--rate` | `48000` | Configured sample rate |
| `--channels` | `2` | Configured ALSA channel count, overlay WAVs are stereo |

The crash is a watchdog crash reported through the remoteproc debugfs `crash`
control, so debugfs must be mounted (`CONFIG_DEBUG_FS`), and the DSP recovery
policy must be `enabled`. Recovery is proven by the kernel's `handling crash` and
`remote processor <name> is now up` messages for the selected instance, the
running state and the re-registered card. Fault blocks attributed to the DSP or
the audio stack during recovery or playback fail the test.
A recovery that does not complete in time fails and logs the kernel tasks
blocked in uninterruptible sleep, with their kernel stacks, to locate the stall.
On the AudioReach overlay (Config 2/overlay image, detected from the loaded
`audioreach` modules) playback uses the image PipeWire speaker sink through
`pw-play`, with a generated stereo WAV of `--play-seconds` at `--rate`. Each
playback must report streaming and complete. After recovery the speaker sink must
return within `--timeout`. `--channels`, the UCM step and the mixer save and restore
apply to base ALSA playback only, which plays S16_LE silence to the selected PCM
and requires the card to re-register with an unchanged control inventory.
The stream variant starts a PipeWire stream of twice `--timeout` seconds and
injects the crash while it streams. Its client must end within its own budget,
with an error or after completing, a hung client fails. On base ALSA the infinite
`aplay` stream must end with a device-disconnect error.
Provide a configured playback route on an isolated device, with no competing audio clients.
The LAVA definition enables crash recovery with `EXERCISE: "1"` by default.
Override it with `EXERCISE: "0"` to skip. Direct `run.sh` execution still requires
`--exercise 1`.
The test proves digital PCM completion, not acoustic output. Missing ownership links
or optional crash controls skip. Recovery failures, hangs and genuine kernel faults fail.
It preserves the DSP recovery policy and, on base ALSA, restores the saved
selected-card mixer state.
No audio services are stopped and no DSP is restarted to manufacture a pass.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
