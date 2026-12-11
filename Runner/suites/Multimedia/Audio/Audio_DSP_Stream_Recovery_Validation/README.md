# Audio_DSP_Stream_Recovery_Validation

Validate ALSA stream interruption and playback after a selected DSP synthetic crash.

Yocto uses image-provided tools. Debian, Ubuntu and CentOS may recover missing
mapped commands through the shared package provider, respecting privilege and
image-only/recovery opt-outs. Custom assets still need provisioning.
Missing optional evidence produces SKIP, an observed
mismatch or malformed evidence produces FAIL. Logs are retained under
`results/Audio_DSP_Stream_Recovery_Validation/run-*` and the result is `Audio_DSP_Stream_Recovery_Validation.res` in the working directory.

Run `./run.sh --exercise 1` on an isolated target with a provisioned playback route.
The runner discovers the card and DSP from runtime component links, falling back
to enabled sound-card `sound-dai` references beneath the DSP's runtime DT node. It uses
the only playback PCM or a uniquely enabled mixer route. It logs the selected
identities and skips before injection when discovery is absent or ambiguous.
Use the optional selectors below to narrow discovery, no board-specific values
are required when the runtime selection is unique. Discovery does not configure
mixers or start offline DSPs. Run `./run.sh --help` for all options.
Selectors cannot bypass missing ownership evidence. Matched DT references and
the selected card, PCM and DSP are printed to stdout and retained in the logs.

| Option | Default | Purpose |
| --- | --- | --- |
| `--exercise` | `0` | Explicit opt-in on an isolated target |
| `--card-id` | runtime discovery | Optional stable ALSA card ID override |
| `--pcm` | runtime discovery | Optional hardware playback PCM number override |
| `--processor` | runtime discovery | Optional exact remoteproc name or owner device name override |
| `--timeout` | `60` | Per-operation and recovery deadline in seconds |
| `--play-seconds` | `2` | Baseline and recovered silence playback duration |
| `--rate` | `48000` | Configured S16_LE sample rate |
| `--channels` | `2` | Configured channel count |

Requires the Remoteproc_Restart_Validation implementation from PR #643.
Provide a configured ALSA route on an isolated device, with no competing audio clients.
The LAVA definition enables crash recovery with `EXERCISE: "1"` by default.
Override it with `EXERCISE: "0"` to skip. Direct `run.sh` execution still requires
`--exercise 1`.
The test proves digital PCM completion, not acoustic output. Missing ownership links
or optional crash controls skip. Recovery failures, hangs and genuine kernel faults fail.
It preserves DSP recovery policy and restores the saved selected-card mixer state.
No audio services are stopped and no DSP is restarted to manufacture a pass.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
