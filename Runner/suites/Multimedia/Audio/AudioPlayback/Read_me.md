# Audio Playback Validation Script for Qualcomm Linux-based Platform (Yocto)

## Overview

This suite automates the validation of audio playback capabilities on Qualcomm Linux-based platforms. It supports PipeWire, PulseAudio, and direct ALSA backends with robust evidence-based PASS/FAIL logic, asset management, and diagnostic logging.


## Features

### Active DT and FIT preflight

Before test-driven DSP startup, the runner reports the live DT model, complete
compatible list and sound-card identities. CQS, CQM, IQS and future boards are
discovered from runtime data, not a fixed variant/PCM table. EFI
`VendorDtbOverlays` is read separately without mounting, writing or rebooting.
FIT DT overlays are independent of the audio `--overlay` package/runtime mode.

`dt-fit-preflight/` under the suite log directory retains active DT identity,
sound-card nodes, EFI selection, FIT candidates, configuration/FDT-reference
inventory and extraction diagnostics. Only already accessible boot directories
and mounted FAT filesystems are searched. Raw boot partitions are not mounted
or read. A discovered FIT is a candidate, not proof of what booted.

Optional CLI-only controls (no environment-variable equivalents):

- `--expected-dt-compatible TEXT` requires an exact compatible in the live DT.
  Use a board-specific compatible, not a generic SoC fallback.
- `--fit-image PATH` asserts that this is the intended boot FIT. With a readable
  EFI selector and image-provided `fdtget`, `dumpimage` and `timeout`, the test
  resolves configuration metadata and the ordered base/overlay references.
  An unavailable/ambiguous selection or base-identity mismatch fails preflight.

Automatic mode reports missing DT/EFI/FIT tools as unavailable verification and
preserves normal audio discovery. A candidate-FIT mismatch warns until the boot
FIT is explicitly supplied. Matching the base DT does not prove every overlay
was applied or independently identify the physical board. No packages or DT
assets are installed for this inspection. FIT configurations with compressed
base FDTs are currently reported as unverifiable. Configuration traversal is
bounded to 30 seconds between entries and 512 entries, each tool call to 5 seconds.

Selector matching prefers a unique literal FIT compatible. A compound EFI value
such as `vendor,board,feature` can match `vendor,board-feature` when the FIT
metadata contains every qualifier. Qualifier order may differ, but unknown,
missing or extra qualifiers are never silently discarded. Ambiguous matches
remain unverifiable. `dt-fit-preflight/selected_fit_config.txt` records the
selected configuration, compatible, ordered FDT references and match type.

Examples, use the compatible and FIT from your own device/build:

```sh
./run.sh
./run.sh --expected-dt-compatible qcom,shikra-iqs-evk
./run.sh --expected-dt-compatible qcom,shikra-iqs-evk --fit-image /boot/qclinux_fit.img
```

Run these commands from the suite directory. The FIT path is illustrative,
replace it with the intended build's accessible FIT. For CQS or CQM base
validation, replace the expected compatible with `qcom,shikra-cqs-evk` or
`qcom,shikra-cqm-evk`. These examples do not introduce script-side variant maps.

Suite-specific examples, with the requested clip already provisioned:

```sh
# Base playback, discover the speaker PCM dynamically.
./run.sh --backend alsa --sink speakers --clip-name playback_config1 \
    --expected-dt-compatible qcom,shikra-iqs-evk

# Prepared CQS/IQS AudioReach image, this does not select a boot DT.
./run.sh --overlay --sink speakers --clip-name playback_config1 \
    --expected-dt-compatible qcom,shikra-iqs-evk
```

Expected outcomes: a matching DT permits the normal test to run, it does not
itself produce PASS. An explicit DT mismatch or unverifiable explicit FIT
produces FAIL before audio validation. Missing optional automatic FIT/EFI
evidence reports unverified detection and preserves the suite's normal
PASS/FAIL/SKIP policy. Inspect `dt-fit-preflight/report.txt` and the accompanying
inventory/tool logs under the suite's retained log directory.

### Runtime ALSA routing and image-provided assets

Base playback uses UCM first. Without a matching UCM route, the shared helper
matches an exposed mixer frontend (for example, `MultiMedia1`) to the PCM name
reported by `aplay -l`. Direct-codec cards use their named speaker DAI link.
Card and PCM numbers are discovered, not inferred from a SoC or form factor.
Multiple frontends connected to the same backend are valid candidates. Automatic
selection uses the lowest registered PCM number, then validates it with the
existing bounded playback probe. Mixer and frontend volume writes follow that
selected PCM. An explicit PCM must map to the requested route. This does not
scan unrelated devices or hide a selected PCM's execution failure.
A conflicting backend or ambiguous PCM mapping for one frontend fails preparation instead
of falling back to an unrelated headphones/USB device. Existing generic-card
and UCM paths remain available. Mixer writes are bounded and failures are
reported, with the selected card, control and value on stderr.

The kernel selects and loads any required topology. The test checks registered
cards, PCMs, routing and actual streams without requiring a topology file at a
guessed path. Provision audio assets and clients in the build. Kernel-reported
errors remain in the retained diagnostics.

For base ALSA or automatic backend selection, an applicable audio remoteproc is
followed by a single 90-second deadline for a card and playback PCM. Use
`--registration-timeout 120` to override it, or `0` to check once. A timeout reports registration failure with ALSA
and remoteproc inventory. Explicit managed backends, overlay and null routes
do not acquire this ALSA readiness requirement.

When registration times out, the result stays FAIL and the test observes for
another 15 seconds to capture late remoteproc watchdog/recovery messages. It
does not restart the DSP or turn late registration into PASS. A crash/recovery
observed before registration completes also fails preparation. Diagnostics are
stored under `results/AudioPlayback_<suffix>/run-<timestamp>.<id>/remoteproc-preflight/` (without the
suffix when none is supplied): kernel snapshot, filtered errors, access status,
remoteproc state/inventory, current-window audio events, attributed remoteproc
failures and deferred probes. Key evidence is replayed to stdout. At normal
completion the same health classifier reuses the final kernel snapshot, without
recapturing it. Old messages and crashes from unrelated remoteprocs do not
become current-run failures. Missing kernel-log access is reported as a
diagnostic limitation, never proof of a healthy DSP. `--no-dmesg` disables kernel
capture and the extra observation window, but retains sysfs failure diagnostics.

Preflight retains the complete kernel snapshot. Scanner output is kept in
`kernel_capture.log`, but only current-window audio/selected-remoteproc events
are replayed. Unrelated PCIe/Ethernet messages and benign dummy-regulator context
are not presented as audio failures. Selected remoteproc crash evidence is retained.

The final scan also writes `audio_kernel_errors.log` and
`audio_kernel_warnings.log` beside the raw snapshot, and replays findings to
stdout. APM timeouts and DAPM/no-backend warnings remain visible even when the
streams pass. Counts cover the recorded preparation window, or boot history
when no window was established. Missing or empty kernel evidence is unverified,
not clean. These diagnostics do not change functional PASS policy or the
separate selected-DSP crash gate.

ALSA preparation announces its start before discovery, route and mixer checks.
Each attempt's diagnostics are replayed on completion and retained in
`alsa_playback_probe.log` under the suite result directory. Stream-probe duration is
reported separately from total preparation time. Media invocation and result
policy are unchanged. `[AUDIO-PHASE]` lines show discovery, route/mixer
preparation and each mixer write with elapsed seconds and status. These phases
are nested, not additive. They identify setup delays without extending the stream
duration or changing command timeouts. The post-execution snapshot can show inactive streams
after successful playback. These counters are not continuous monitoring, and
existing log-derived/fallback evidence remains part of the summary.

Issue #624 coverage uses the same runner and capability discovery:

| Form factor | Base route | Build topology | Overlay |
| --- | --- | --- | --- |
| CQS | TDM speaker frontend | `shikra-cqs-evk-tplg.bin` | PipeWire |
| CQM | Named WSA speaker link | No q6apm topology required | Not in scope |
| IQS | MI2S speaker frontend | `shikra-iqs-evk-tplg.bin` | PipeWire |

These names document the current build requirements, not a script lookup table.
See the public [qcom-next DTs](https://github.com/qualcomm-linux/kernel/tree/qcom-next/arch/arm64/boot/dts/qcom),
[topology loader](https://github.com/qualcomm-linux/kernel/blob/qcom-next/sound/soc/qcom/qdsp6/topology.c),
and [AudioReach configuration assets](https://github.com/AudioReach/audioreach-conf/tree/master/qcom/qli).

On a prepared Yocto image, with a non-silent WAV already under `/home/AudioClips`:

```sh
# Base ALSA, choose the speaker route from runtime inventory.
./run.sh --backend alsa --sink speakers --formats wav --durations short --audio-clips-path /home/AudioClips --no-extract-assets --timeout 0

# CQS/IQS overlay, require the physical PipeWire speaker route.
./run.sh --overlay --sink speakers --formats wav --durations short --audio-clips-path /home/AudioClips --no-extract-assets --timeout 0
```

Both `--overlay` and runtime-detected AudioReach modules select PipeWire,
without ALSA or PulseAudio fallback. An incompatible explicit backend fails,
except that `--backend alsa` on runtime-detected modules without `--overlay`
reports SKIP, because the ALSA backend validates base images.
Detection alone does not request package installation. On an already provisioned
CQS/IQS overlay image, the normal playback command works without `--overlay`:

```sh
./run.sh --clip-name "playback_config1 playback_config7" \
    --audio-clips-path /var/AudioClips/AudioClips
```

Before overlay service preparation or route polling, the selected test user must
have `wpctl` and either `pw-play` or a `pw-cat` supporting `--playback`. Missing
clients fail immediately with the required image capabilities in stdout and
`overlay-services/clients.log`, without waiting for nonexistent routes or
installing packages. Optional `pw-cli` supplies richer diagnostics, its absence
is reported as unavailable evidence, not a shell error.

On Debian and CentOS, both explicit and detected overlays use the existing
desktop-user runtime preparation. Active unchanged PipeWire is preserved even
when its control plane is unresponsive, then bounded physical-route discovery
must succeed. An inactive or failed service gets one existing bounded restart.
Pending jobs, transitional or incomplete core-unit evidence fail without restart.
An explicitly requested package transition retains its existing restart policy.
Automatic detection does not request an overlay package transition. Ubuntu's
explicit-overlay SKIP, base ALSA/PulseAudio paths, and native system-service
policies are unchanged. RHEL does not gain Debian/CentOS package or desktop
service preparation. Non-systemd images require image-provided running services.
An active server with no physical sinks still fails, with no ALSA fallback.

On readiness failure, `overlay-services/failure-server.log` also captures
startup logs for the current PipeWire/WirePlumber processes, bounded by their
reported start time, PID and current boot. Root reads desktop logs from the
system journal using the exact test UID and user-unit names, so missing per-user
journal files do not hide initialization errors. Non-root and native runs keep
their journal scope. Missing tools, identity or access remain diagnostic limits.
`initialization-errors.log` retains up to 20 distinct ACDB-open and AGM graph-init
errors and replays them to stdout. The final failure reason includes a short
summary with paths reported by the runtime, without board-specific mappings.
An ACDB-open error does not prove file absence, check image provisioning and
service permissions. Startup history only explains failed readiness, it does
not fail a successful stream or trigger service resets, downloads or permission
changes. Topology binaries do not replace the image's required ACDB payload.

For the runtime-selected modem overlay, setup follows this order:

1. Verify DT/FIT policy and provisioned firmware, then start the selected DSP
   only if it is offline. No numeric remoteproc index is assumed.
2. Wait up to 10 seconds per device for modem passthrough and its audio heap.
   Log original mode, owner and service user, then check test-user access.
   **No chmod or chown is performed.** Missing/inaccessible devices fail.
3. Reuse active PipeWire, including after DSP startup, when it responds in
   the test-user session, the requested playback route exists and
   `pipewire.service` is active. Discover and deduplicate installed audio-unit
   aliases before reuse, then require every discovered service/socket to have
   no pending job or transitional state. No setup marker is used.
   Wait up to `PIPEWIRE_READY_TIMEOUT` (default 120 seconds) for its route,
   with individually bounded client queries. If discovery still fails, report
   FAIL without resetting active services. If PipeWire is inactive or failed,
   snapshot activity and perform one reset-and-start attempt using the installed
   audio units. Recheck device access before starting PipeWire. No repeated
   recovery attempt is made.
4. Wait for live readiness and require the requested playback route
   before playing clips. Readiness or routing failure is FAIL, not SKIP.
5. After readiness succeeds, retain the prepared native overlay services for
   subsequent tests and reruns. Do not stop a recovered PipeWire service just
   because it was initially inactive or failed. Incomplete setup still rolls
   back initial activity, and rollback failure makes the suite FAIL.

This one-time service recovery is restricted to native systemd modem-audio overlays.
Desktop user sessions and non-modem platforms keep their established service
paths. Non-systemd images use already provisioned running audio services.
Pending jobs, transitional states or incomplete unit queries prevent both reuse
and startup, with FAIL and no service mutation by this preparation. Wait for the
existing jobs to settle before retrying. Optional inactive services/sockets are
not required to be active. Pre-existing failed optional units remain visible in
the inventory, the requested live route and functional stream are still required.
`overlay-services/preflight-units` and its `.raw` file retain the canonical unit
set and refreshed states/jobs before the decision, also replayed to stdout.
`reuse-units` rechecks those states after route discovery. `reuse-route.log`
retains each reuse probe's return code, target and diagnostics. `route-check.log`
does the same after startup. Readiness failures capture `failure-server.log`
and `failure-nodes.log` before rollback, replaying service identity, recent
journal errors and node inventory to stdout. Missing diagnostic tools are
reported without replacing the original failure. A startup crash remains FAIL
even if rollback restores the initial activity.
The reuse message reports control-plane readiness, not a clean audio data path.
Existing optional-unit failures and DSP/APM errors remain visible, and playback
must still pass its normal functional checks.
`overlay-services/` retains unit inventory, initial activity, setup/restore
output and failed PipeWire status. Service actions are queued nonblocking, then
wait for final activity with no pending job, using the existing
`PIPEWIRE_SYSTEMCTL_TIMEOUT` (default 180 seconds). Command return codes, unit
states, results, job IDs and configured systemd timeouts are retained in
`setup-*` and `restore-*` artifacts, with progress on stdout. The completion
bound does not cancel systemd jobs. A timeout fails, and cleanup refuses to
queue conflicting restoration while audio jobs remain pending. Inspect the
retained jobs before retrying. Every rerun checks live readiness again, without
trusting a persistent setup marker. A stream failure remains FAIL and does not
trigger a retry or automatically undo a successfully prepared service stack.
`discovery-failure/` retains kernel evidence
for terminal discovery failures unless `--no-dmesg` is supplied.

The modem path requires `/dev/aud_pasthru_modem` and uses
`/dev/dma_heap/qcom,audio`, even if device registration fails. Other overlays
retain the system heap. `AUDIO_DMA_HEAP_NODE` remains an override.
Ubuntu's explicit overlay SKIP and Debian/CentOS package preparation policy are
unchanged. Base automatic discovery still SKIPs absent optional routes, but a
candidate that fails preparation or playback makes exhausted discovery FAIL.
A working alternative automatic route can still be selected.

Use `AudioPlayback.yaml` with `AUDIO_BACKEND=alsa` for base CI, or
`AudioPlayback_Overlay.yaml` for overlay CI. ALSA inventory and mixer contents
are retained alongside the existing PipeWire/PulseAudio diagnostics. Successful
playback proves stream execution, not acoustic output at the physical speaker.

- Supports **PipeWire**, **PulseAudio**, and direct **ALSA** backends
- **30-clip table**: playback_config1-30 (sample rates: 8KHz-384KHz and 768KHz, bit depths: 8b-32b, channels: 1ch-8ch); playback_config1-10 are the 10 AudioClips v1.1 clips
- **Flexible clip selection**: 
  - Use generic config names (playback_config1-playback_config30) for easy selection
  - Use descriptive names (e.g., play_48KHz_8b_2ch) for specific formats
  - Auto-discovery mode tests all available clips
- **Clip filtering**: Filter tests by sample rate, bit rate, or channel configuration
- **CI/LAVA integration**: 
  - Unique result file suffixes prevent file collisions in parallel test runs
  - Unique testcase IDs prevent LAVA testcase ID collisions
  - Enables running multiple AudioPlayback configurations simultaneously in CI
- Plays audio clips with configurable format, duration, and loop count
- Validates every WAV before playback and emits machine-readable
  `AUDIO_VALIDATION` records for both clip integrity and playback execution
- **Network operations are optional**: By default, no network connection is attempted. Use `--enable-network-download` to enable downloading missing audio files
- Automatically downloads and extracts audio assets if missing

Playback clip validation blocks only on basic integrity failures: corrupt or
empty WAV files, header-only payloads, all-zero audio, materially short clips,
or filename metadata that disagrees with the WAV header. RMS, peak, clipping,
digital-silence runs, DC offset, large sample transitions, and silent-channel
counts are reported as diagnostic `AUDIO_VALIDATION` metrics and do not fail the
default policy. Complete RIFF chunks after the audio `data` chunk are reported
as `post_data_chunks` metadata and are not misclassified as trailing audio.
The rate label of the clip name sets the expected sample rate: 8KHz, 16KHz,
22.05KHz (also written 22.050KHz), 24KHz, 32KHz, 44.1KHz, 48KHz, 88.2KHz,
96KHz, 176.4KHz, 192KHz, 352.8KHz, 384KHz and 768KHz. A clip with another
rate label is played without the rate check, and the run logs a warning.
- Validates playback using multiple evidence sources:
  - PipeWire/PulseAudio streaming state
  - ALSA and ASoC runtime status
  - Kernel logs (`dmesg`)
- Diagnostic logs: dmesg scan, mixer dumps, playback logs	
- Evidence-based validation (user-space, ALSA, ASoC, dmesg)	
- Generates `.res` result file and optional JUnit XML output
								 

## Audio Clip Configurations

`playback_configN` (also `ConfigN`) selects the clip that the table below names
for N. A clips directory that holds any clip of the table is a table clip set:
there N selects only its table clip, and a run whose table clip is not
installed reports SKIP. In a custom clip set, a directory without any of the
table clips, N selects the N-th clip of the sorted directory listing. Entries
1-10 are the AudioClips v1.1 clips in their sorted order, so a directory that
holds only those clips resolves playback_config1-10 to the same clips either
way. A run without `--clip-name` and `--clip-filter` plays every clip in the
directory.

| Config   | Config Name       | File Name                            | Sample Rate | Bit Rate | Channels |
|----------|-------------------|--------------------------------------|-------------|----------|----------|
| Config01 | playback_config1  | yesterday_16KHz_30s_16b_2ch.wav      | 16 KHz      | 16-bit   | 2ch      |
| Config02 | playback_config2  | yesterday_16KHz_30s_8b_6ch.wav       | 16 KHz      | 8-bit    | 6ch      |
| Config03 | playback_config3  | yesterday_22.050KHz_30s_8b_1ch.wav   | 22.05 KHz   | 8-bit    | 1ch      |
| Config04 | playback_config4  | yesterday_24KHz_30s_24b_6ch.wav      | 24 KHz      | 24-bit   | 6ch      |
| Config05 | playback_config5  | yesterday_24KHz_30s_32b_1ch.wav      | 24 KHz      | 32-bit   | 1ch      |
| Config06 | playback_config6  | yesterday_32KHz_30s_16b_2ch.wav      | 32 KHz      | 16-bit   | 2ch      |
| Config07 | playback_config7  | yesterday_32KHz_30s_8b_8ch.wav       | 32 KHz      | 8-bit    | 8ch      |
| Config08 | playback_config8  | yesterday_44.1KHz_30s_16b_1ch.wav    | 44.1 KHz    | 16-bit   | 1ch      |
| Config09 | playback_config9  | yesterday_48KHz_30s_8b_2ch.wav       | 48 KHz      | 8-bit    | 2ch      |
| Config10 | playback_config10 | yesterday_8KHz_30s_8b_1ch.wav        | 8 KHz       | 8-bit    | 1ch      |
| Config11 | playback_config11 | yesterday_16KHz_30s_24b_8ch.wav      | 16 KHz      | 24-bit   | 8ch      |
| Config12 | playback_config12 | yesterday_176.4KHz_30s_24b_1ch.wav   | 176.4 KHz   | 24-bit   | 1ch      |
| Config13 | playback_config13 | yesterday_176.4KHz_30s_8b_2ch.wav    | 176.4 KHz   | 8-bit    | 2ch      |
| Config14 | playback_config14 | yesterday_192KHz_30s_24b_1ch.wav     | 192 KHz     | 24-bit   | 1ch      |
| Config15 | playback_config15 | yesterday_192KHz_30s_8b_2ch.wav      | 192 KHz     | 8-bit    | 2ch      |
| Config16 | playback_config16 | yesterday_22.050KHz_30s_32b_6ch.wav  | 22.05 KHz   | 32-bit   | 6ch      |
| Config17 | playback_config17 | yesterday_22.050KHz_30s_32b_8ch.wav  | 22.05 KHz   | 32-bit   | 8ch      |
| Config18 | playback_config18 | yesterday_24KHz_30s_16b_8ch.wav      | 24 KHz      | 16-bit   | 8ch      |
| Config19 | playback_config19 | yesterday_352.8KHz_30s_16b_1ch.wav   | 352.8 KHz   | 16-bit   | 1ch      |
| Config20 | playback_config20 | yesterday_352.8KHz_30s_8b_2ch.wav    | 352.8 KHz   | 8-bit    | 2ch      |
| Config21 | playback_config21 | yesterday_384KHz_30s_8b_1ch.wav      | 384 KHz     | 8-bit    | 1ch      |
| Config22 | playback_config22 | yesterday_44.1KHz_30s_8b_2ch.wav     | 44.1 KHz    | 8-bit    | 2ch      |
| Config23 | playback_config23 | yesterday_48KHz_30s_16b_1ch.wav      | 48 KHz      | 16-bit   | 1ch      |
| Config24 | playback_config24 | yesterday_88.2KHz_30s_32b_2ch.wav    | 88.2 KHz    | 32-bit   | 2ch      |
| Config25 | playback_config25 | yesterday_88.2KHz_30s_8b_1ch.wav     | 88.2 KHz    | 8-bit    | 1ch      |
| Config26 | playback_config26 | yesterday_8KHz_30s_16b_6ch.wav       | 8 KHz       | 16-bit   | 6ch      |
| Config27 | playback_config27 | yesterday_8KHz_30s_24b_2ch.wav       | 8 KHz       | 24-bit   | 2ch      |
| Config28 | playback_config28 | yesterday_96KHz_30s_16b_1ch.wav      | 96 KHz      | 16-bit   | 1ch      |
| Config29 | playback_config29 | yesterday_96KHz_30s_8b_2ch.wav       | 96 KHz      | 8-bit    | 2ch      |
| Config30 | playback_config30 | yesterday_768KHz_30s_16b_2ch.wav     | 768 KHz     | 16-bit   | 2ch      |

**Coverage Summary:**
- Config01-Config10 (AudioClips v1.1): 8, 16, 22.05, 24, 32, 44.1 and 48 KHz; 8, 16, 24 and 32-bit; 1, 2, 6 and 8 channels
- Config11-Config30 add 88.2, 96, 176.4, 192, 352.8, 384 and 768 KHz

## ALSA test definitions

This folder holds one LAVA definition per ALSA playback test, named
`AudioPlayback_ALSA_<sink>_<rate>kHz_<bits>bit_<channels>ch.yaml`: the sink
is `Speaker` (the speaker, `SINK_CHOICE` `speakers`) or `Headphones` (the
headphones, `headphones`). Each one plays the clip of its `playback_configN`
(column Config) from `/home/AudioClips`, once and at full length
(`--timeout 0`). Its params `AUDIO_BACKEND` (`alsa`) and `SINK_CHOICE` are
passed as `--backend` and `--sink`. `RES_SUFFIX` and `LAVA_TESTCASE_ID`
repeat the file name, so the result file `AudioPlayback_<RES_SUFFIX>.res` and
the LAVA test case carry the name of the definition. The runner removes an
earlier result file before its first check and reports FAIL for an invalid
`--loops` value, so a run that stops early leaves no result file for
`send-to-lava.sh` to publish.

| Definition | Config | Sample Rate | Bit Depth | Channels | Sink |
|------------|--------|-------------|-----------|----------|------|
| `AudioPlayback_ALSA_Speaker_8kHz_16bit_6ch.yaml` | playback_config26 | 8 KHz | 16-bit | 6ch | speakers |
| `AudioPlayback_ALSA_Speaker_8kHz_24bit_2ch.yaml` | playback_config27 | 8 KHz | 24-bit | 2ch | speakers |
| `AudioPlayback_ALSA_Speaker_16kHz_24bit_8ch.yaml` | playback_config11 | 16 KHz | 24-bit | 8ch | speakers |
| `AudioPlayback_ALSA_Speaker_22.05kHz_32bit_6ch.yaml` | playback_config16 | 22.05 KHz | 32-bit | 6ch | speakers |
| `AudioPlayback_ALSA_Speaker_24kHz_32bit_1ch.yaml` | playback_config5 | 24 KHz | 32-bit | 1ch | speakers |
| `AudioPlayback_ALSA_Speaker_32kHz_8bit_8ch.yaml` | playback_config7 | 32 KHz | 8-bit | 8ch | speakers |
| `AudioPlayback_ALSA_Speaker_44.1kHz_8bit_2ch.yaml` | playback_config22 | 44.1 KHz | 8-bit | 2ch | speakers |
| `AudioPlayback_ALSA_Speaker_48kHz_8bit_2ch.yaml` | playback_config9 | 48 KHz | 8-bit | 2ch | speakers |
| `AudioPlayback_ALSA_Speaker_88.2kHz_8bit_1ch.yaml` | playback_config25 | 88.2 KHz | 8-bit | 1ch | speakers |
| `AudioPlayback_ALSA_Speaker_96kHz_8bit_2ch.yaml` | playback_config29 | 96 KHz | 8-bit | 2ch | speakers |
| `AudioPlayback_ALSA_Speaker_176.4kHz_8bit_2ch.yaml` | playback_config13 | 176.4 KHz | 8-bit | 2ch | speakers |
| `AudioPlayback_ALSA_Speaker_192kHz_24bit_1ch.yaml` | playback_config14 | 192 KHz | 24-bit | 1ch | speakers |
| `AudioPlayback_ALSA_Speaker_352.8kHz_16bit_1ch.yaml` | playback_config19 | 352.8 KHz | 16-bit | 1ch | speakers |
| `AudioPlayback_ALSA_Speaker_384kHz_8bit_1ch.yaml` | playback_config21 | 384 KHz | 8-bit | 1ch | speakers |
| `AudioPlayback_ALSA_Speaker_768kHz_16bit_2ch.yaml` | playback_config30 | 768 KHz | 16-bit | 2ch | speakers |
| `AudioPlayback_ALSA_Headphones_8kHz_8bit_1ch.yaml` | playback_config10 | 8 KHz | 8-bit | 1ch | headphones |
| `AudioPlayback_ALSA_Headphones_16kHz_8bit_6ch.yaml` | playback_config2 | 16 KHz | 8-bit | 6ch | headphones |
| `AudioPlayback_ALSA_Headphones_16kHz_16bit_2ch.yaml` | playback_config1 | 16 KHz | 16-bit | 2ch | headphones |
| `AudioPlayback_ALSA_Headphones_22.05kHz_32bit_8ch.yaml` | playback_config17 | 22.05 KHz | 32-bit | 8ch | headphones |
| `AudioPlayback_ALSA_Headphones_24kHz_16bit_8ch.yaml` | playback_config18 | 24 KHz | 16-bit | 8ch | headphones |
| `AudioPlayback_ALSA_Headphones_24kHz_24bit_6ch.yaml` | playback_config4 | 24 KHz | 24-bit | 6ch | headphones |
| `AudioPlayback_ALSA_Headphones_32kHz_16bit_2ch.yaml` | playback_config6 | 32 KHz | 16-bit | 2ch | headphones |
| `AudioPlayback_ALSA_Headphones_44.1kHz_16bit_1ch.yaml` | playback_config8 | 44.1 KHz | 16-bit | 1ch | headphones |
| `AudioPlayback_ALSA_Headphones_48kHz_16bit_1ch.yaml` | playback_config23 | 48 KHz | 16-bit | 1ch | headphones |
| `AudioPlayback_ALSA_Headphones_88.2kHz_32bit_2ch.yaml` | playback_config24 | 88.2 KHz | 32-bit | 2ch | headphones |
| `AudioPlayback_ALSA_Headphones_96kHz_16bit_1ch.yaml` | playback_config28 | 96 KHz | 16-bit | 1ch | headphones |
| `AudioPlayback_ALSA_Headphones_176.4kHz_24bit_1ch.yaml` | playback_config12 | 176.4 KHz | 24-bit | 1ch | headphones |
| `AudioPlayback_ALSA_Headphones_192kHz_8bit_2ch.yaml` | playback_config15 | 192 KHz | 8-bit | 2ch | headphones |
| `AudioPlayback_ALSA_Headphones_352.8kHz_8bit_2ch.yaml` | playback_config20 | 352.8 KHz | 8-bit | 2ch | headphones |
| `AudioPlayback_ALSA_Headphones_768kHz_16bit_2ch.yaml` | playback_config30 | 768 KHz | 16-bit | 2ch | headphones |

With the ALSA backend requested (`--backend alsa`, as in these definitions,
or `AUDIO_BACKEND=alsa`), clip discovery mode adds two checks to every loop
that the existing checks passed. The loop reports FAIL when `aplay` exits
with a status other than 0 (a stop at the watchdog of an explicit `--timeout`
after enough playback is accepted; with `--timeout 0` the automatic watchdog,
clip duration plus five seconds, stops only an `aplay` that did not finish),
or when `aplay` prints error or XRUN text for that loop: `ERROR`, `FAIL`,
`NO SUCH`, `COMMAND NOT FOUND`, and the messages after which `aplay` recovers
and exits 0 (`UNDERRUN`, `OVERRUN`, `ATTEMPTING RECOVER`, `TRYING RESUME`),
any letter case; the clip path is removed before the scan. `aplay` runs with
`LC_ALL=C`, so these messages are the untranslated ones. The FAIL line shows
the matched text with `&`, `<` and `>` written as `&amp;`, `&lt;` and `&gt;`,
so that LAVA cannot mistake it for a test result or another LAVA message; the
loop log keeps the text as `aplay` printed it. The ALSA probe lines that a
run replays on the console are escaped the same way, and the probe log keeps
them as printed. Every loop must
pass, as in AudioRecord; without the ALSA backend requested, one passing loop
is enough. The checks log `AUDIO_VALIDATION scope=playback-runtime
policy=alsa-explicit check=player-exit|player-output status=PASS|FAIL`. With
`--sink headphones`, once the headphone route is found, a run also logs
`AUDIO_HEADSET_STATE` with `connected`, `not-connected` or `unknown`, read
from the jack control that the UCM device declares; the state never changes
the result.

| Dependency | Result when it is missing |
|------------|---------------------------|
| Base image (no `audioreach` kernel module loaded) | SKIP: the ALSA backend applies to base images |
| Headphones: a UCM HiFi playback device for the headphones route | SKIP when `alsaucm` lists the HiFi devices of every card and none is a headphones device; FAIL when the UCM data cannot be read or a headphones device is listed but cannot be used |
| Speaker: a UCM HiFi playback device, else a playback device in the ALSA inventory | SKIP when `alsaucm` lists the HiFi devices of every card, none is a speaker device and the ALSA inventory has no playback device; FAIL when the UCM data cannot be read or a device is found but cannot be used |
| `alsaucm` | Headphones definitions FAIL (no UCM route); speaker definitions use the ALSA inventory |
| `aplay` | SKIP on Yocto images (the image-provided client is absent); on Debian, Ubuntu and CentOS the runner installs it and reports FAIL when that fails |
| The definition's clip (the table clip of its `CLIP_NAMES`) in `/home/AudioClips`; the definitions download nothing, and the clips of playback_config11-30 are not in the AudioClips v1.1 release | SKIP: the requested clip assets are unavailable |
| A valid WAV clip (not corrupt, empty, all-zero, short or mismatched) | FAIL: clip validation |
| Headset plugged in (headphones definitions) | The test runs; without a headset the audio is not heard |
| `amixer` (headphones definitions) | Headset state `unknown`; no effect on the result |
| A device tree that matches `EXPECTED_DT_COMPATIBLE`, when that parameter is set | FAIL: DT/FIT preflight |

## Prerequisites

Yocto images must provide the following components. The suite does not change
the Yocto package flow.

- PipeWire: `pw-play` or `pw-cat --playback`, plus `wpctl`. CentOS provides
  these playback clients in the `pipewire-utils` image package.
- PulseAudio: `paplay`, `pactl`
- ALSA: `aplay`, `amixer`, `alsaucm` when UCM is available
- Common tools: `pgrep`, `timeout`, `grep`, `tar`, and either `curl` or `wget`
- Daemon: `pipewire` or `pulseaudio` must be running

On Debian, Ubuntu, and CentOS, the selected backend controls client package
recovery. PipeWire ensures `pw-play`, `pw-record`, and `wpctl`; ALSA ensures
`aplay` and `arecord`; PulseAudio ensures `paplay`, `parecord`, and `pactl`.
Yocto continues to use image-provided clients.

### Audio asset extraction

Before downloading a missing clip archive, the suite checks gzip-tar extraction
with a small local archive. On CentOS, missing or unusable extraction tools
trigger the shared provider's complete `audio-extract` set, `tar gzip`, followed
by another capability check. Recovery respects the provider's installation
policy and permissions. Healthy reruns do not perform extractor package work.
Yocto, Debian, Ubuntu, RHEL and other OSes retain their image-provided extraction
policy. A tar implementation with built-in gzip support does not require a
separate `gzip` executable. Extraction errors are retained under the current
run's artifact directory and printed to stdout. Unavailable prerequisites or
failed preparation retain the existing asset SKIP behavior.

On LRH/CentOS, request missing-asset preparation with:

```sh
./run.sh --enable-network-download --clip-name playback_config1
```

If matching clips are already provisioned, they are reused without downloading
or installing extraction tools. Neither base nor overlay audio backend selection
is changed by this preparation.

### Ubuntu package preparation

When run as root, the suite uses the shared package provider to install missing
Ubuntu audio packages. It does not run a blanket distribution upgrade.
When network download is requested and neither downloader is present, Ubuntu
uses the shared package provider to install the complete `audio-download` set,
`curl wget`, from the image's configured APT sources. Other distributions keep
their image-provided downloader policy. Each displayed download attempt has a
finite deadline. If recovery is unavailable or fails, the suite skips and
reports the missing prerequisite.

If the target already has a valid global IPv4 address but the generic ICMP
probe is blocked, the suite preserves the active interface and lets the bounded
HTTPS download validate endpoint reachability. It does not cycle Wi-Fi, renew
DHCP, or probe unrelated network services in that state. CentOS targets using
the systemd-managed `NetworkManager.service` are recognized through `nmcli`
when network activation is actually required. The absence of
`systemd-networkd` or ConnMan is not reported when NetworkManager is active.

- `auto` is the default profile. It selects `desktop` when `graphical.target`
  is active and otherwise selects `server`.
- `server` ensures `alsa-utils` for ALSA playback.
- `desktop` ensures `alsa-utils`, `pipewire`, `pipewire-pulse`, `wireplumber`,
  `pipewire-bin`, and `pulseaudio-utils`.
- AudioReach is not enabled for Ubuntu. An explicit `--overlay` request reports
  SKIP before any AudioReach source refresh or package operation. Rerun without
  `--overlay` to validate the Ubuntu base Audio stack.
- Set `AUDIO_PACKAGE_UPDATE=1` only when installed packages should be upgraded
  as part of the test preparation.

The optional `snd-soc-wcd938x` codec module is loaded only when the running
kernel provides it. Targets without that module are unchanged.

### CentOS Stream 10 overlay preparation

An explicit `./run.sh --overlay` request ensures EPEL and the Qualcomm CentOS
10 aarch64 and noarch repositories, refreshes DNF metadata, and installs:

```text
audioreach-dkms audioreach-pal audioreach-pipewire-plugin
```

If the DKMS package changes, the suite requests a reboot before validation.
In base mode, CentOS recovers only the complete client set for the selected
backend from the configured distribution repositories.

Backend client checks run after package recovery. PipeWire uses `pw-play` when
available and falls back to `pw-cat --playback`. Automatic backend selection
falls back to an available ALSA path. Package-recovery failure is reported as
FAIL before any audio-clip download begins.

When launched by root on Debian or CentOS, the suite discovers and prepares the
regular desktop audio user, then runs PipeWire, PulseAudio, UCM, mixer, and PCM
operations in that user's context. Yocto retains its native execution model,
and Ubuntu continues to use its dynamically discovered desktop session.

```sh
# Let the suite detect a server or desktop Ubuntu image
./run.sh --clip-name "playback_config1 playback_config7"

# Force desktop package preparation
AUDIO_PACKAGE_PROFILE=desktop \
  ./run.sh --clip-name "playback_config1 playback_config7"

# Upgrade the selected profile's installed packages
AUDIO_PACKAGE_PROFILE=desktop AUDIO_PACKAGE_UPDATE=1 \
  ./run.sh --clip-name "playback_config1 playback_config7"
```

## Backend and Route Selection

When no route is requested, `auto` discovers speakers first and then headphones on the running target. A physical PipeWire audio sink uses `pw-play` or `pw-cat --playback`, and a physical PulseAudio sink uses `paplay`. `speaker` and `speakers` explicitly select the speaker route. `headphone`, `headphones`, and `headset` explicitly select the headphones route. A generic physical output remains a compatibility fallback for automatic or explicit speaker selection, but an explicitly named headphones endpoint is never used as speakers. Dummy, null, monitor, and loopback PipeWire sinks are not accepted as physical routes. `--sink auto` also restores automatic route selection. The selected backend, request source, explicitness, requested alias, canonical route, runtime target, and UCM device are emitted to standard output in an `AUDIO_ROUTE` record.

If automatic selection finds no matching managed sink, the suite probes direct ALSA speakers and then headphones. UCM discovery enumerates every card and HiFi device, retrieves `PlaybackPCM`, enables the exact device, verifies `_enadevs`, and functionally opens the resulting PCM. An explicit semantic route is never replaced by another route. An explicit route that cannot be discovered and opened reports FAIL, while automatic discovery with no applicable physical output reports SKIP. The remaining UCM namespace, `plughw:` conversion, legacy speaker fallback, and audio-remoteproc applicability rules remain unchanged.

With the ALSA backend on a base image, an explicit route that the board does not have reports SKIP: `alsaucm` lists the HiFi devices of every card, none of them is a device of the route and, for speakers, the ALSA inventory has no playback device. The SKIP reason names the UCM devices of each card. An explicit route whose UCM data cannot be read, or whose device is found but cannot be used, reports FAIL.

An explicit backend request is never replaced:

- `--backend pipewire` or `AUDIO_BACKEND=pipewire` runs `pw-play` or `pw-cat --playback`. A client absent from the image remains an optional-capability SKIP for compatibility, but a ready backend with no requested physical sink fails.
- `--backend pulseaudio` or `AUDIO_BACKEND=pulseaudio` runs `paplay` only. A ready backend with no requested sink fails.
- `--backend alsa` or `AUDIO_BACKEND=alsa` runs `aplay` with the discovered ALSA route.

Existing Yocto/LAVA YAML definitions keep their `SINK_CHOICE=speakers` contract,
which is treated as an explicit speaker validation. Override that parameter with
`auto` when a job should choose speakers or headphones from runtime evidence.

PulseAudio discovery rejects null, dummy, monitor, loopback, and freewheel
endpoints before selecting a physical route. It uses the endpoint name,
description, form factor, and active port to distinguish speakers from
headphones while preserving a generic physical sink as the compatibility
fallback on older distributions with sparse metadata.

## Audio Remoteproc Preflight

Before backend discovery, the suite identifies audio remoteprocs from runtime
inventory, including Shikra's modem-hosted audio path. A running instance is
reused without requiring its firmware file to remain accessible. An offline
instance is started only when its firmware is provisioned, using shared firmware
discovery. Preparation or startup failures on an applicable instance remain FAIL.
The suite never stops a remoteproc. Non-Shikra modems are not audio dependencies,
and targets with no applicable audio remoteproc continue normal backend discovery.

## Overlay Build Support

For overlay builds using audioreach kernel modules, the test automatically:
- Detects the overlay build configuration
- Checks image-provided DMA heap access without changing permissions
- Restarts PipeWire service
- Waits for the service to be ready

This happens transparently before tests run. No manual configuration needed.

## Directory Structure

```bash
Runner/
├── run-test.sh
├── utils/
│   ├── functestlib.sh
│   └── audio_common.sh
└── suites/
    └── Multimedia/
        └── Audio/
            └── AudioPlayback/
                ├── run.sh
                ├── Read_me.md
                ├── AudioPlayback.yaml                
                ├── AudioPlayback_ALSA_*.yaml
                ├── AudioPlayback_Config01.yaml
                ├── AudioPlayback_Config02.yaml
                ├── ...
                └── AudioPlayback_Config10.yaml
```

## Usage

Instructions:
1. Copy repo to Target Device: Use scp to transfer the scripts from the host to the target device. The scripts should be copied to any directory on the target device.
2. Verify Transfer: Ensure that the repo has been successfully copied to any directory on the target device.
3. Run Scripts: Navigate to the directory where these files are copied on the target device and execute the scripts as needed.

Run a specific test using:
---
Quick Example
```
git clone <this-repo>
cd <this-repo>
scp -r Runner user@target_device_ip:<Path in device>
ssh user@target_device_ip 

**Using Unified Runner**
cd <Path in device>/Runner

# Run AudioPlayback using PipeWire (auto-detects backend if not specified)
./run-test.sh AudioPlayback

# Force PulseAudio backend
AUDIO_BACKEND=pulseaudio ./run-test.sh AudioPlayback

# Custom options via environment variables
AUDIO_BACKEND=pipewire PLAYBACK_TIMEOUT=20s PLAYBACK_LOOPS=2 ./run-test.sh AudioPlayback

# Disable asset extraction (offline mode)
EXTRACT_AUDIO_ASSETS=false ./run-test.sh AudioPlayback

# Provide Wi-Fi credentials for asset download
SSID="MyNetwork" PASSWORD="MyPassword" ./run-test.sh AudioPlayback

# Override network probe targets (useful in restricted networks)
NET_PROBE_ROUTE_IP=192.168.1.1 NET_PING_HOST=192.168.1.254 ./run-test.sh AudioPlayback

# Run without network (requires local clips)
./run.sh

# Enable network download for missing clips
./run.sh --enable-network-download

# Provide WiFi credentials (auto-enables download)
./run.sh --ssid "MyNetwork" --password "MyPassword"

# Offline mode with local clips only
./run.sh --no-extract-assets

# CI workflow: Use pre-staged clips at custom location
./run.sh --audio-clips-path /tmp/ci-audio-staging/AudioClips

# CI workflow: Via environment variable
AUDIO_CLIPS_BASE_DIR="/tmp/ci-audio-staging/AudioClips" ./run-test.sh AudioPlayback

**Directly from Test Directory**
cd Runner/suites/Multimedia/Audio/AudioPlayback

# Test every clip of the folder (auto-discovery mode)
./run.sh --no-extract-assets

# Test specific clips using playback_config naming (playback_config1 to playback_config30)
./run.sh --no-extract-assets --clip-name "playback_config1"
./run.sh --no-extract-assets --clip-name "playback_config1 playback_config5 playback_config10"

# Test specific clips using descriptive names
./run.sh --no-extract-assets --clip-name "play_48KHz_8b_2ch"
./run.sh --no-extract-assets --clip-name "play_8KHz_8b_1ch"
./run.sh --no-extract-assets --clip-name "play_44.1KHz_16b_1ch"

# Filter clips by sample rate
./run.sh --no-extract-assets --clip-filter "48KHz"
./run.sh --no-extract-assets --clip-filter "16KHz"

# Filter clips by bit depth
./run.sh --no-extract-assets --clip-filter "16b"
./run.sh --no-extract-assets --clip-filter "24b"

# Filter clips by channel configuration
./run.sh --no-extract-assets --clip-filter "2ch"
./run.sh --no-extract-assets --clip-filter "8ch"

# Combine filters (tests clips matching any pattern)
./run.sh --no-extract-assets --clip-filter "48KHz 16b"
# Show usage/help
./run.sh --help

# Run with PipeWire, 3 loops, 10s timeout, speakers sink
./run.sh --backend pipewire --sink speakers --loops 3 --timeout 10s

# Select headphones using the runtime PipeWire endpoint
./run.sh --backend pipewire --sink headphones --loops 1

# Select headphones through the dynamically discovered UCM card and PlaybackPCM
./run.sh --backend alsa --sink headphones --loops 1

# Run with PulseAudio, null sink, strict mode, verbose
./run.sh --backend pulseaudio --sink null --strict --verbose

# Disable asset extraction (offline mode)
./run.sh --no-extract-assets

# Provide JUnit output and disable dmesg scan
./run.sh --junit results.xml --no-dmesg

# CI/LAVA workflow: Using pre-configured YAML files
# Each configuration has its own YAML file in the same directory as run.sh
# These can be run directly by LAVA as separate test cases

# Method 1: Using the pre-configured YAML files directly (recommended for LAVA)
# LAVA will execute these automatically based on the YAML definitions

# Method 2: Using run.sh with specific configurations
./run.sh --clip-name "playback_config1" --res-suffix "Config01" --audio-clips-path /home/AudioClips/ --no-extract-assets
./run.sh --clip-name "playback_config7" --res-suffix "Config07" --audio-clips-path /home/AudioClips/ --no-extract-assets
# This generates AudioPlayback_Config01.res and AudioPlayback_Config07.res (no overwriting)



Environment Variables:
Variable	             Description	                                   Default
AUDIO_BACKEND	         Selects backend: pipewire, pulseaudio, or alsa	       auto-detect
SINK_CHOICE	             Playback sink: auto, speakers, headphones, or null	   auto
CLIP_NAMES               Test specific clips (e.g., "playback_config1 playback_config2")    playback_config1
CLIP_FILTER              Filter clips by pattern (e.g., "48KHz" or "16b" or "2ch")          unset
FORMATS	                 Audio formats: e.g. wav	                       wav
DURATIONS	             Playback durations: short, medium, long (legacy mode only)    ""
LOOPS	                 Number of playback loops	                       1
TIMEOUT	                 Playback timeout per loop (0=automatic for discovered clips) "10s"
STRICT	                 Enable strict mode (fail on any error)            0
DMESG_SCAN	             Scan dmesg for errors after playback	           1
VERBOSE	                 Enable verbose logging                            0
EXTRACT_AUDIO_ASSETS     Download/extract audio assets if missing	       true
ENABLE_NETWORK_DOWNLOAD  Enable network download of missing audio files    false
AUDIO_CLIPS_BASE_DIR     Custom path to pre-staged audio clips (CI use)    unset
AUDIO_PACKAGE_PROFILE    Ubuntu package profile: auto, server, or desktop  auto
AUDIO_PACKAGE_UPDATE     Upgrade selected Ubuntu audio packages             0
JUNIT_OUT                Path to write JUnit XML output                    unset
SSID                     Wi-Fi SSID for network connection                 unset
PASSWORD                 Wi-Fi password for network connection             unset
NET_PROBE_ROUTE_IP       IP used for route probing (default: 1.1.1.1)      1.1.1.1
NET_PING_HOST            Host used for ping reachability check             8.8.8.8
RES_SUFFIX               Suffix for unique result file and log directory   unset
LAVA_TESTCASE_ID         Unique testcase ID written into the .res file for LAVA    AudioPlayback


CLI Options
Option	                    Description
--backend	                Select backend: pipewire, pulseaudio, or alsa
--sink	                    Playback sink: auto, speaker(s), headphone(s), headset, or null
--clip-name <names>         Test specific clips using playback_config1-playback_config30 or descriptive names (space-separated)
--clip-filter <patterns>    Filter clips by sample rate, bit rate, or channels (space-separated patterns)
--formats	                Audio formats (space/comma separated): e.g. wav 
--durations	                Playback durations: short, medium, long (legacy mode only)
--loops	                    Number of playback loops
--timeout <duration>      Playback timeout per loop; 0 uses clip duration plus five seconds in discovery mode
--strict	                Enable strict mode
--no-dmesg	                Disable dmesg scan
--no-extract-assets         Disable asset extraction entirely (skips all asset operations)
--enable-network-download   Enable network operations to download missing audio files (default: disabled)
--audio-clips-path <path>   Custom location for audio clips (for CI with pre-staged clips)
--res-suffix <suffix>       Suffix for unique result file and log directory (e.g., "Config01" generates AudioPlayback_Config01.res and results/AudioPlayback_Config01/)
--lava-testcase-id <id>     Unique testcase ID written into the .res file for LAVA (e.g., "AudioPlayback_Config01")
--junit <file.xml>	        Write JUnit XML output
--verbose	                Enable verbose logging
--help	                    Show usage instructions

```

Sample Output:

**Example 1: Testing specific clip using playback_config naming**
```
sh-5.3# ./run.sh --no-extract-assets --clip-name "playback_config1"
[INFO] 2026-01-22 17:46:33 - ---------------- Starting AudioPlayback ----------------
[INFO] 2026-01-22 17:46:33 - Platform Details: machine='Qualcomm Technologies, Inc. Robotics RB3gen2' target='Kodiak' kernel='6.18.0-00393-g27507852413b' arch='aarch64'
[INFO] 2026-01-22 17:46:33 - Args: backend=auto sink=speakers loops=1 timeout=0 formats='wav' durations='short' strict=0 dmesg=1 extract=false network_download=false clips_path=default
[INFO] 2026-01-22 17:46:33 - Using backend: pipewire
[INFO] 2026-01-22 17:46:33 - Routing to sink: id=52 name='Built-in Audio Speaker playback' choice=speakers
[INFO] 2026-01-22 17:46:33 - Using clip discovery mode
[INFO] 2026-01-22 17:46:33 - Discovered 1 clips to test
[INFO] 2026-01-22 17:46:33 - [play_16KHz_16b_2ch] Using clip: yesterday_16KHz_30s_16b_2ch.wav (1922036 bytes)
[INFO] 2026-01-22 17:46:33 - [play_16KHz_16b_2ch] loop 1/1 start=2026-01-22T17:46:33Z clip=yesterday_16KHz_30s_16b_2ch.wav backend=pipewire sink=speakers(52)
[INFO] 2026-01-22 17:46:33 - [play_16KHz_16b_2ch] exec: pw-play -v "AudioClips/yesterday_16KHz_30s_16b_2ch.wav"
[INFO] 2026-01-22 17:47:04 - [play_16KHz_16b_2ch] evidence: pw_streaming=1 pa_streaming=0 alsa_running=1 asoc_path_on=1 pw_log=1
[PASS] 2026-01-22 17:47:04 - [play_16KHz_16b_2ch] loop 1 OK (rc=0, 30s)
[INFO] 2026-01-22 17:47:04 - Summary: total=1 pass=1 fail=0 skip=0
[PASS] 2026-01-22 17:47:04 - AudioPlayback PASS
```

**Example 2: Testing multiple clips**
```
sh-5.3# ./run.sh --no-extract-assets --clip-name "playback_config1 playback_config3 playback_config5"
[INFO] 2026-01-22 17:42:30 - Using clip discovery mode
[INFO] 2026-01-22 17:42:30 - Discovered 3 clips to test
[INFO] 2026-01-22 17:42:30 - [play_16KHz_16b_2ch] Using clip: yesterday_16KHz_30s_16b_2ch.wav (1922036 bytes)
[PASS] 2026-01-22 17:43:00 - [play_16KHz_16b_2ch] loop 1 OK (rc=0, 30s)
[INFO] 2026-01-22 17:43:00 - [play_22.050KHz_8b_1ch] Using clip: yesterday_22.050KHz_30s_8b_1ch.wav (662284 bytes)
[PASS] 2026-01-22 17:43:30 - [play_22.050KHz_8b_1ch] loop 1 OK (rc=0, 30s)
[INFO] 2026-01-22 17:43:31 - [play_24KHz_32b_1ch] Using clip: yesterday_24KHz_30s_32b_1ch.wav (2883004 bytes)
[PASS] 2026-01-22 17:44:01 - [play_24KHz_32b_1ch] loop 1 OK (rc=0, 30s)
[INFO] 2026-01-22 17:44:01 - Summary: total=3 pass=3 fail=0 skip=0
[PASS] 2026-01-22 17:44:01 - AudioPlayback PASS
```

**Example 3: Filtering clips by sample rate**
```
sh-5.3# ./run.sh --no-extract-assets --clip-filter "48KHz"
[INFO] 2026-01-22 17:54:45 - Using clip discovery mode
[INFO] 2026-01-22 17:54:45 - Discovered 1 clips to test
[INFO] 2026-01-22 17:54:45 - [play_48KHz_8b_2ch] Using clip: yesterday_48KHz_30s_8b_2ch.wav (2883002 bytes)
[PASS] 2026-01-22 17:55:15 - [play_48KHz_8b_2ch] loop 1 OK (rc=0, 30s)
[INFO] 2026-01-22 17:55:15 - Summary: total=1 pass=1 fail=0 skip=0
[PASS] 2026-01-22 17:55:15 - AudioPlayback PASS
```

**Example 4: Testing all 10 clips (auto-discovery mode)**
```
sh-5.3# ./run.sh --no-extract-assets --timeout 5s
[INFO] 2026-01-22 17:51:32 - Auto-detected clip discovery mode (found clips in /home/AudioClips/)
[INFO] 2026-01-22 17:51:32 - Using clip discovery mode
[INFO] 2026-01-22 17:51:32 - Discovered 10 clips to test
[INFO] 2026-01-22 17:51:32 - [play_16KHz_16b_2ch] Using clip: yesterday_16KHz_30s_16b_2ch.wav (1922036 bytes)
[PASS] 2026-01-22 17:51:37 - [play_16KHz_16b_2ch] loop 1 OK (rc=0, 5s)
[INFO] 2026-01-22 17:51:37 - [play_16KHz_8b_6ch] Using clip: yesterday_16KHz_30s_8b_6ch.wav (2883002 bytes)
[PASS] 2026-01-22 17:51:43 - [play_16KHz_8b_6ch] loop 1 OK (rc=0, 5s)
[INFO] 2026-01-22 17:51:43 - [play_22.050KHz_8b_1ch] Using clip: yesterday_22.050KHz_30s_8b_1ch.wav (662284 bytes)
[PASS] 2026-01-22 17:51:48 - [play_22.050KHz_8b_1ch] loop 1 OK (rc=0, 5s)
[INFO] 2026-01-22 17:51:48 - [play_24KHz_24b_6ch] Using clip: yesterday_24KHz_30s_24b_6ch.wav (12973134 bytes)
[PASS] 2026-01-22 17:51:53 - [play_24KHz_24b_6ch] loop 1 OK (rc=0, 5s)
[INFO] 2026-01-22 17:51:53 - [play_24KHz_32b_1ch] Using clip: yesterday_24KHz_30s_32b_1ch.wav (2883004 bytes)
[PASS] 2026-01-22 17:51:58 - [play_24KHz_32b_1ch] loop 1 OK (rc=0, 5s)
[INFO] 2026-01-22 17:51:58 - [play_32KHz_16b_2ch] Using clip: yesterday_32KHz_30s_16b_2ch.wav (3843964 bytes)
[PASS] 2026-01-22 17:52:03 - [play_32KHz_16b_2ch] loop 1 OK (rc=0, 5s)
[INFO] 2026-01-22 17:52:03 - [play_32KHz_8b_8ch] Using clip: yesterday_32KHz_30s_8b_8ch.wav (7687832 bytes)
[PASS] 2026-01-22 17:52:09 - [play_32KHz_8b_8ch] loop 1 OK (rc=0, 5s)
[INFO] 2026-01-22 17:52:09 - [play_44.1KHz_16b_1ch] Using clip: yesterday_44.1KHz_30s_16b_1ch.wav (2648774 bytes)
[PASS] 2026-01-22 17:52:14 - [play_44.1KHz_16b_1ch] loop 1 OK (rc=0, 5s)
[INFO] 2026-01-22 17:52:14 - [play_48KHz_8b_2ch] Using clip: yesterday_48KHz_30s_8b_2ch.wav (2883002 bytes)
[PASS] 2026-01-22 17:52:19 - [play_48KHz_8b_2ch] loop 1 OK (rc=0, 5s)
[INFO] 2026-01-22 17:52:19 - [play_8KHz_8b_1ch] Using clip: yesterday_8KHz_30s_8b_1ch.wav (240362 bytes)
[PASS] 2026-01-22 17:52:24 - [play_8KHz_8b_1ch] loop 1 OK (rc=0, 5s)
[INFO] 2026-01-22 17:52:24 - Summary: total=10 pass=10 fail=0 skip=0
[PASS] 2026-01-22 17:52:24 - AudioPlayback PASS
```

**Example 5: Invalid config name (shows helpful error)**
```
sh-5.3# ./run.sh --no-extract-assets --clip-name "playback_config99"
[INFO] 2026-01-22 17:59:52 - Using clip discovery mode
[SKIP] 2026-01-22 17:59:52 - AudioPlayback SKIP - Invalid clip/config name(s) provided. Available range: playback_config1 to playback_config10
```

**Example 6: CI/LAVA workflow with unique result files**
```
sh-5.3# ./run.sh --clip-name "playback_config1" --res-suffix "Config01" --audio-clips-path /home/AudioClips/ --no-extract-assets
[INFO] 2026-01-22 17:46:33 - Using unique result file: ./AudioPlayback_Config01.res
[INFO] 2026-01-22 17:46:33 - ---------------- Starting AudioPlayback ----------------
[INFO] 2026-01-22 17:46:33 - Using clip discovery mode
[INFO] 2026-01-22 17:46:33 - Discovered 1 clips to test
[INFO] 2026-01-22 17:46:33 - [play_16KHz_16b_2ch] Clip duration: 30s (minimum successful runtime: 29s)
[PASS] 2026-01-22 17:47:04 - [play_16KHz_16b_2ch] loop 1 OK (rc=0, 30s)
[PASS] 2026-01-22 17:47:04 - AudioPlayback PASS

sh-5.3# cat AudioPlayback_Config01.res
AudioPlayback PASS

sh-5.3# ./run.sh --clip-name "playback_config7" --res-suffix "Config07" --audio-clips-path /home/AudioClips/ --no-extract-assets
[INFO] 2026-01-22 17:48:34 - Using unique result file: ./AudioPlayback_Config07.res
[PASS] 2026-01-22 17:49:05 - AudioPlayback PASS

sh-5.3# cat AudioPlayback_Config07.res
AudioPlayback PASS

# Both result files exist without overwriting
sh-5.3# ls -1 AudioPlayback*.res
AudioPlayback_Config01.res
AudioPlayback_Config07.res
```

**Example 7: CI/LAVA workflow with unique testcase IDs (prevents LAVA collisions)**
```
# Using --lava-testcase-id ensures unique testcase IDs in LAVA results
# This prevents testcase ID collisions when running multiple AudioPlayback configs in parallel

sh-5.3# ./run.sh --clip-name "playback_config1" --res-suffix "Config01" --lava-testcase-id "AudioPlayback_Config01" --audio-clips-path /home/AudioClips/ --no-extract-assets
[INFO] 2026-01-22 18:10:15 - Using unique result file: ./AudioPlayback_Config01.res
[PASS] 2026-01-22 18:10:45 - AudioPlayback PASS

sh-5.3# cat AudioPlayback_Config01.res
AudioPlayback_Config01 PASS

sh-5.3# ./run.sh --clip-name "playback_config7" --res-suffix "Config07" --lava-testcase-id "AudioPlayback_Config07" --audio-clips-path /home/AudioClips/ --no-extract-assets
[INFO] 2026-01-22 18:11:30 - Using unique result file: ./AudioPlayback_Config07.res
[PASS] 2026-01-22 18:12:00 - AudioPlayback PASS

sh-5.3# cat AudioPlayback_Config07.res
AudioPlayback_Config07 PASS

# LAVA will receive unique testcase IDs:
# - AudioPlayback_Config01 PASS
# - AudioPlayback_Config07 PASS
# No testcase ID collisions!
```

Results:
- Results are stored in a unique run directory below CWD/results/AudioPlayback/ (or CWD/results/AudioPlayback_<suffix>/ when using --res-suffix).
- Summary result file: AudioPlayback.res (or AudioPlayback_<suffix>.res when using --res-suffix)
- JUnit XML (if enabled): <your-path>.xml
- Diagnostic logs: dmesg snapshots, mixer dumps, playback logs per test case, and `alsa_playback_probe.log` containing the selected direct-ALSA candidate, probe command, exit status, and `aplay` error output
- **Note**: When using --res-suffix, both result files AND log directories are unique per invocation, preventing log collisions in CI/LAVA workflows


## Notes

- The script validates the presence of required tools before executing tests; missing tools result in SKIP.
- If any critical tool is missing, the script exits with an error message.
- Logs include dmesg snapshots, mixer dumps, and playback logs.
- **Network operations are disabled by default**. Use `--enable-network-download` to download missing audio files.
- Pass Wi-Fi credentials via `--ssid` and `--password` CLI flags (or SSID/PASSWORD environment variables) to auto-enable network download.
- If audio clips are present locally, the test runs without any network operations (offline-capable).
- If clips are missing and network download is disabled, the test will SKIP with a helpful message.
- You can override default network probe targets using NET_PROBE_ROUTE_IP and NET_PING_HOST to avoid connectivity-related failures in restricted environments.
- Evidence-based PASS/FAIL logic ensures reliability even if backend quirks occur.

## Working directory and reruns

Clip selection is resolved before audio-user/service and DSP preparation.
The inventory prints each runtime filename, the `playback_configN` selector
that resolves to it and its semantic selector when the filename can be parsed.
`playback_configN` follows the rule in Audio Clip Configurations: the table
clip in a table clip set, otherwise the N-th clip of the sorted installed
inventory. A clip that no `playback_configN` selects is listed without one.
Exact WAV basenames are also accepted. Clip directory paths may contain spaces,
but individual filenames must not contain whitespace.

Malformed selectors, conflicting modes and discovery-tool/access errors FAIL.
Absent requested assets SKIP with the available inventory. A partially matched
explicit list does not run only its available subset. Existing network-download
opt-in and image-package policy remain unchanged. For example:

```sh
./run.sh --overlay --sink speakers --clip-name playback_config1 --audio-clips-path /var/AudioClips/AudioClips
./run.sh --overlay --sink speakers --clip-name yesterday_16KHz_30s_16b_2ch.wav --audio-clips-path /var/AudioClips/AudioClips
```

The second example requires that exact installed filename. PipeWire clients
receive `--target`, and playback does not change the session default sink.
Temporary sink volume/mute changes are snapshotted and restored on the same
object serial, with readback verification. If `pw-cli` is absent, volume/mute
state is left unchanged with a warning. `playback-volume.initial` retains the
original properties. A replacement node is never modified during restoration.

Launch from a writable directory. Test-owned logs, scratch files and default
result files are stored under that invocation directory, even when using an
absolute path to `run.sh`. An inherited `TMPDIR=/data/local/tmp` is not used.
Source/config discovery still uses the installed test directory. Existing
explicit output-path options remain supported.

If a minimal image needs a test-started audio daemon, its private runtime
directory is a short `.ar.<id>` child of CWD. An excessively long CWD fails
with a request to use a shorter directory, rather than exceeding Linux's
Unix-socket path limit. Existing system-managed runtime directories are reused.

Each invocation retains a separate `results/AudioPlayback[_suffix]/run-<timestamp>.<id>/` directory for playback logs, download logs/archives, route probes and diagnostics. Default clips are stored in `CWD/AudioClips` for reuse across runs. Desktop-user commands use a dedicated writable scratch child, while the existing session socket stays in its system-managed location.

For example, use the suite directory on the DUT:

```sh
cd /var/qcom-linux-testkit/Runner/suites/Multimedia/Audio/AudioPlayback
./run.sh
```

Keep the same working directory when publishing the `AudioPlayback.res` file.
The LAVA definitions already launch from the suite directory. A CWD permission
or artifact-creation error must be corrected before rerunning, it is not proof
that audio hardware is absent.

## License

SPDX-License-Identifier: BSD-3-Clause(C) Qualcomm Technologies, Inc. and/or its subsidiaries.

## Bounded playback reporting

When an explicit playback timeout ends a run and stream activity was observed,
the existing acceptance policy reports PASS. The message identifies the configured
playback limit and does not claim the entire clip completed. For example:

```sh
./run.sh --backend pipewire --sink speakers --clip-name playback_config1 --timeout 10s
```

A clip longer than ten seconds is intentionally bounded in this example.
Unexpected exits retain their warnings. Automatic clip-duration timeouts,
backend selection, runtime evidence and result classification are unchanged.
