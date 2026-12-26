# Audio Record Validation Script for Qualcomm Linux-based Platform (Yocto)

## Overview

This suite automates the validation of audio recording capabilities on Qualcomm Linux-based platforms. It supports PipeWire, PulseAudio, and direct ALSA backends with robust evidence-based PASS/FAIL logic, asset management, and diagnostic logging.

The default CI policy blocks corrupt or empty WAV files, header-only payloads,
all-zero audio, materially short captures, and explicitly requested format
mismatches. RMS, peak, clipping, digital-silence runs, DC offset, large sample
transitions, and silent-channel counts are emitted as diagnostic
`AUDIO_VALIDATION` metrics. Strict signal mode adds only a global minimum-RMS
check, it does not require every channel to carry a signal or reject clipping.
The summary reports the selected signal policy, one-based inactive channel
indices and each channel's activity ratio. Analysis covers the full payload or
a bounded sample, distributed windows with Python and a prefix without Python.
These measurements do not establish physical microphone count or acoustic quality.
Complete RIFF chunks after the
audio `data` chunk are reported as metadata rather than as trailing audio.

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

Suite-specific examples, with an active non-silent microphone source:

```sh
# Base mono capture, discover the microphone PCM dynamically.
./run.sh --backend alsa --source mic --config-name record_48KHz_1ch \
    --record-seconds 10s --expected-dt-compatible qcom,shikra-iqs-evk

# Prepared CQS/IQS AudioReach image, this does not select a boot DT.
./run.sh --overlay --source mic --config-name record_48KHz_1ch \
    --record-seconds 10s --expected-dt-compatible qcom,shikra-iqs-evk
```

Expected outcomes: a matching DT permits the normal test to run, it does not
itself produce PASS. An explicit DT mismatch or unverifiable explicit FIT
produces FAIL before audio validation. Missing optional automatic FIT/EFI
evidence reports unverified detection and preserves the suite's normal
PASS/FAIL/SKIP policy. Inspect `dt-fit-preflight/report.txt` and the accompanying
inventory/tool logs under the suite's retained log directory.

### Runtime microphone routing and image-provided assets

Base recording uses the installed UCM `CapturePCM` first. For the existing
VA-DMIC mixer path without UCM, the shared helper matches the exposed
`MultiMedia` frontend to the capture PCM name from `arecord -l`. Direct-codec
cards use the named `VA DMIC Capture` link. It does not select a PCM by SoC,
form-factor name, or fixed card/device number. Multiple frontends for the same
microphone backend are valid candidates. Automatic selection chooses the lowest
registered PCM number, then runs the existing bounded capture probe. Preparation
uses that PCM's mixer link, including when the caller supplies an explicit PCM.
Conflicting backends or ambiguous PCM mappings for a single frontend still fail
instead of probing an unrelated headset input. Failed mixer writes
and missing required VA-DMIC controls fail preparation with diagnostics.

The kernel selects and loads any required topology. The test checks registered
cards, PCMs, routing and actual streams without requiring a topology file at a
guessed path. Provision audio assets and clients in the build. Kernel-reported
errors remain in the retained diagnostics.

For base ALSA or automatic backend selection, an applicable audio remoteproc is
followed by a single 90-second deadline for a card and capture PCM. Use
`--registration-timeout 120` to override it, or `0` to check once. A timeout reports registration failure with ALSA
and remoteproc inventory. Explicit managed backends, overlay and null routes
do not acquire this ALSA readiness requirement.

When registration times out, the result stays FAIL and the test observes for
another 15 seconds to capture late remoteproc watchdog/recovery messages. It
does not restart the DSP or turn late registration into PASS. A crash/recovery
observed before registration completes also fails preparation. Diagnostics are
stored under `results/AudioRecord_<suffix>/run-<timestamp>.<id>/remoteproc-preflight/` (without the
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
`audio_kernel_health.log` records whether diagnostics need triage or evidence
is unavailable. Codec-to-stream attribution remains unverified until the saved
route and kernel evidence establish it.

ALSA preparation announces its start before discovery, route and mixer checks.
Each attempt's diagnostics are replayed on completion and retained in
`alsa_capture_probe.log` under the suite result directory. Each candidate logs
its PCM, format, rate, channels, exit status, elapsed stream time and byte count.
Total preparation time is reported separately. Media invocation and WAV validation
policy are unchanged. `[AUDIO-PHASE]` lines show discovery, per-device
route/mixer preparation and each mixer write with elapsed seconds and status.
These phases are nested, not additive, and do not change stream command timeouts.
The post-execution snapshot can show inactive streams after
a valid capture. These counters are not continuous monitoring, and existing
log-derived/fallback evidence remains part of the summary. A silent channel in
an otherwise valid stereo WAV remains a warning under the default policy, not
proof of working stereo microphones.

On a prepared Yocto image with a microphone connected and a non-silent source:

The explicit `record_48KHz_1ch` configuration covers the mono DMIC use case.
The existing automatic ten-configuration matrix and numbered aliases are
unchanged, select this additional configuration by name.

```sh
# Base ALSA capture, shared by all three form factors.
./run.sh --backend alsa --source mic --config-name record_48KHz_1ch --record-seconds 10s

# Overlay capture, supported scope is CQS and IQS only.
./run.sh --overlay --source mic --config-name record_48KHz_1ch --record-seconds 10s
```

Before overlay service preparation or route polling, the selected test user must
have `wpctl` and `pw-record`. Missing clients fail immediately with the required
image capabilities in stdout and `overlay-services/clients.log`, without waiting
for nonexistent routes or installing packages. Optional `pw-cli` supplies richer
diagnostics and volume control, its absence is reported as unavailable evidence,
not a shell error.

On Debian and CentOS, both explicit and detected overlays use the existing
desktop-user runtime preparation. Active unchanged PipeWire is preserved even
when its control plane is unresponsive, then bounded physical-route discovery
must succeed. An inactive or failed service gets one existing bounded restart.
Pending jobs, transitional or incomplete core-unit evidence fail without restart.
An explicitly requested package transition retains its existing restart policy.
Ubuntu's explicit-overlay SKIP, base ALSA/PulseAudio paths, and native
system-service policies are unchanged. RHEL does not gain Debian/CentOS package
or desktop service preparation. Non-systemd images require image-provided
running services. An active server with no physical sources still fails, without
ALSA fallback.

On readiness failure, `overlay-services/failure-server.log` includes current
PipeWire/WirePlumber process startup logs, bounded by service start time, PID and
current boot. Root uses the system journal filtered by test UID and user-unit
names, avoiding dependence on per-user journal files. Native and non-root paths
retain their scope. Missing tools, identity or access remain diagnostic limits.
`initialization-errors.log` retains and prints up to 20 distinct ACDB-open and
AGM graph-init errors. The final failure reason includes a short summary with
runtime-reported paths, without board mappings or assumed package names. Check
image provisioning and service access, an open error alone does not prove that
a file is absent. Startup history explains failed readiness only, it is excluded
from recording-window validation. No service reset, package installation or
permission change is performed by these diagnostics.

Explicit overlay selection or runtime-detected AudioReach modules require
PipeWire. Base ALSA fallback is disabled during discovery and recording.
On runtime-detected modules without `--overlay`, `--backend alsa` reports
SKIP, because the ALSA backend validates base images; with `--overlay` it
fails.
Detection alone does not request package installation. An already provisioned
CQS/IQS overlay can use the normal capture command without `--overlay`:

```sh
./run.sh --source mic --config-name record_48KHz_1ch --record-seconds 10s
```

The runtime-selected modem is prepared before PipeWire readiness is checked.
Native systemd modem overlays wait up to 10 seconds per device for modem
passthrough and its heap and validate test-user access. When the DSP was already
running or has just been started, PipeWire responds in the test-user session, the requested capture route
exists and `pipewire.service` is active, the live setup is eligible for reuse.
Installed audio-unit aliases are discovered and deduplicated before reuse, then
every discovered service/socket must have no pending job or transitional state.
No setup marker is used. Active PipeWire is never stopped by preparation.
Allow up to `PIPEWIRE_READY_TIMEOUT` (default 120 seconds) for its route to
appear, with individually bounded client queries. If discovery still fails,
report FAIL without resetting the running services. If PipeWire is inactive or
failed, snapshot activity and perform one reset-and-start attempt using the
installed audio units. Recheck device access before starting PipeWire, with
mode/owner and service-user logging. No repeated recovery attempt is made.
A physical capture node
must be selected before recording. Missing devices, access failures, unavailable
PipeWire or missing required capture routes produce FAIL, not SKIP.
**Device permissions and ownership are never changed by this setup.**

Pending jobs, transitional states or incomplete unit queries prevent both reuse
and startup, with FAIL and no service mutation by this preparation. Wait for the
existing jobs to settle before retrying. Optional inactive services/sockets are
not required to be active. Pre-existing failed optional units remain visible in
the inventory, the requested live route and functional recording are still required.
`overlay-services/preflight-units` and its `.raw` file retain the canonical unit
set and refreshed states/jobs before the decision, also replayed to stdout.
`reuse-units` rechecks those states after route discovery. `reuse-route.log`
retains each reuse probe's return code, target and diagnostics. `route-check.log`
does the same after startup. Readiness failures capture `failure-server.log`
and `failure-nodes.log` before rollback, replaying service identity, recent
journal errors and node inventory to stdout. Missing diagnostic tools are
reported without replacing the original failure. A startup crash remains FAIL
even if rollback restores the initial activity.

After successful readiness, retain the prepared native overlay services for
subsequent tests and reruns. Do not stop recovered PipeWire just because it
was initially inactive or failed. Only incomplete setup rolls back activity,
and rollback failure makes the suite FAIL. Initial failures remain recorded.
Temporary recording-volume changes still restore their original values.
Desktop user sessions and non-modem
platforms keep their existing service behavior. Non-systemd images use already
provisioned running services. See `overlay-services/` for inventory, initial
activity and setup/restore output. Nonblocking service actions wait for final
activity and no pending job using `PIPEWIRE_SYSTEMCTL_TIMEOUT` (default 180
seconds). Command return codes, unit states, results, job IDs and configured
systemd timeouts are retained in `setup-*` and `restore-*` artifacts, with
progress on stdout. Timeout fails without cancelling systemd jobs. Cleanup
refuses conflicting restoration while audio jobs remain pending, inspect those
jobs before retrying. Every rerun rechecks live readiness without trusting a
persistent marker. Failed streams still fail, without retries or tearing down
a successfully prepared native overlay stack.
Terminal discovery failures retain kernel
evidence under `discovery-failure/`, except with `--no-dmesg`.

The modem path requires `/dev/aud_pasthru_modem` and
`/dev/dma_heap/qcom,audio`. Other overlays retain the system heap,
with `AUDIO_DMA_HEAP_NODE` still taking precedence. CQM overlay is not part of
this coverage. Ubuntu's explicit overlay SKIP and Debian/CentOS package
preparation policy remain unchanged. In base automatic discovery, absent
optional routes still SKIP. A discovered candidate that fails preparation or
all capture profiles makes exhausted discovery FAIL, while a working
alternative route remains eligible.

Use `AudioRecord.yaml` with `AUDIO_BACKEND=alsa` for base CI, or
`AudioRecord_Overlay.yaml` for overlay CI. Existing duration, WAV integrity,
format, and non-zero payload validation still determine the recording result.
ALSA card/PCM inventory and mixer contents supplement the managed-backend logs.

PipeWire recording resolves the requested source before every initial and retry
attempt, including after backend recovery. It reads the selected node's
`node.name` (or `object.serial` when no usable name exists) and passes that exact
identity to `pw-record --target`. The numeric `wpctl` node ID is not assumed to
be its object serial. Recording does not change the session's default source.
Missing or invalid target identity prevents recorder invocation and cannot fall
back to an unrelated ALSA source. No SoC-specific target is used.

The actual target, format and timeout are logged to stdout and the per-case
`.log`. The accompanying `.log.route` retains node inspection and route identity
for each attempt.
Before physical PipeWire capture, the shared helper snapshots the selected
source's volume, mute, channel volumes and any exposed soft-volume/mute controls.
It sets those capture controls to unmuted unity gain (100%), verifies readback,
then records. An already-normalized source is read and verified without writes.
The saved per-channel balance and mute state are restored after each attempt,
including recorder failures, timeouts and catchable interruption signals.
The node ID and object serial are checked before writes and restoration so a
replacement node is not modified after a server restart. SIGKILL or power loss
cannot run cleanup.

Preparation or restoration failure makes the invocation fail and cannot be
hidden by ALSA fallback or a successful later loop. Each new capture attempt
rediscovers the source and takes a new snapshot. PipeWire capture failures do not
restart services or retry the recording. Volume diagnostics and readback
are retained in `.log.volume` and replayed to stdout. Image-provided `pw-cli`
enables this preparation. If absent, the existing recording path continues with
an explicit warning and no volume changes, preserving minimal-image support.
No package is installed. Null-source tests, ALSA/PulseAudio execution, session
defaults, hardware ADC boost and PAL mixer routing are unchanged. Unity gain
does not repair a PAL graph-start failure or make all-zero samples valid.

Failed recordings also replay up to 40 lines of their client log to stdout,
with the full log retained in the result directory.

Both config-discovery and duration-matrix modes use this path:

```sh
./run.sh --backend pipewire --source mic --config-name "record_48KHz_2ch record_8KHz_1ch"
./run.sh --backend pipewire --source headset-mic --record-seconds auto --durations "short medium"
```

Reuse confirms control-plane readiness only. Failed optional units and DSP/APM
errors remain visible. A short or all-zero recording still fails, even when the
services are active and the capture node exists. PipeWire uses the sample-progress
monitor described below inside the volume-preparation session, without a second
outer watchdog. Final WAV validation and base ALSA/PulseAudio invocation policies
are retained.

- Supports **PipeWire**, **PulseAudio**, and direct **ALSA** backends
- **20-config table**: record_config1-20 (sample rates: 8KHz-384KHz, channels: 1ch-2ch, formats: S16_LE and S32_LE); a run without `--config-name` records configs 1-10
- **Flexible config selection**: 
  - Use generic config names (record_config1-record_config20) for easy selection
  - Use descriptive names (e.g., record_48KHz_2ch) for specific formats
  - Auto-discovery mode tests all available configs
- **Config filtering**: Filter tests by sample rate or channel configuration
- **CI/LAVA integration**: 
  - Unique result file suffixes prevent file collisions in parallel test runs
  - Unique testcase IDs prevent LAVA testcase ID collisions
  - Enables running multiple AudioRecord configurations simultaneously in CI
- Records audio with configurable duration and loop count
- Automatically detects and routes to the requested source (`mic`,
  `microphone`, `headset-mic`, or `null`)
- Validates recording using multiple evidence sources:
  - PipeWire/PulseAudio streaming state
  - ALSA and ASoC runtime status
  - Kernel logs (`dmesg`)
- Diagnostic logs: dmesg scan, mixer dumps, recording logs
- Evidence-based validation (user-space, ALSA, ASoC, dmesg)
- Generates `.res` result file and optional JUnit XML output

## Audio Record Configurations

`record_configN` selects one entry of the table below, and its descriptive
name selects the same entry. A run without `--config-name` and without
`--config-filter` records record_config1-record_config10, and `--config-filter`
matches only those ten. Select record_config11-record_config20 with
`--config-name`. The descriptive names `record_48KHz_6ch` and `record_96KHz_6ch`
are also accepted and record 6 channels. The Format column names the ALSA
sample format. With PipeWire, S16_LE is `s16`, the `pw-record` default, so
those configs pass no `--format`. record_config20 records S32_LE: with
`arecord -f S32_LE` on the ALSA backend and with `pw-record --format=s32` on
PipeWire; with PulseAudio it reports SKIP. With ALSA and PipeWire, WAV
validation also requires the bits per sample of the recorded format (16 for
S16_LE, 32 for S32_LE; `bits-per-sample-mismatch` otherwise). The S16_LE
capture fallback runs only for S16_LE configs, so record_config20 reports FAIL
when neither `hw:` nor `plughw:` records S32_LE. There is no S24_LE
configuration: arecord 1.2.16 writes the S24_LE WAV header with 32 bits per
sample but a block align of 3 bytes per sample, while the data holds 4 bytes
per sample, and the Python WAV validator (`audio_wav_validate.py`) rejects
such a file (`invalid-bits-per-sample`).

| Config   | Config Name      | Descriptive Name        | Sample Rate | Channels | Format |
|----------|------------------|-------------------------|-------------|----------|--------|
| Config01 | record_config1   | record_8KHz_1ch         | 8 KHz       | 1ch      | S16_LE |
| Config02 | record_config2   | record_16KHz_1ch        | 16 KHz      | 1ch      | S16_LE |
| Config03 | record_config3   | record_16KHz_2ch        | 16 KHz      | 2ch      | S16_LE |
| Config04 | record_config4   | record_24KHz_1ch        | 24 KHz      | 1ch      | S16_LE |
| Config05 | record_config5   | record_32KHz_2ch        | 32 KHz      | 2ch      | S16_LE |
| Config06 | record_config6   | record_44.1KHz_2ch      | 44.1 KHz    | 2ch      | S16_LE |
| Config07 | record_config7   | record_48KHz_2ch        | 48 KHz      | 2ch      | S16_LE |
| Config08 | record_config8   | record_48KHz_1ch        | 48 KHz      | 1ch      | S16_LE |
| Config09 | record_config9   | record_96KHz_2ch        | 96 KHz      | 2ch      | S16_LE |
| Config10 | record_config10  | record_96KHz_1ch        | 96 KHz      | 1ch      | S16_LE |
| Config11 | record_config11  | record_22.05KHz_2ch     | 22.05 KHz   | 2ch      | S16_LE |
| Config12 | record_config12  | record_32KHz_1ch        | 32 KHz      | 1ch      | S16_LE |
| Config13 | record_config13  | record_44.1KHz_1ch      | 44.1 KHz    | 1ch      | S16_LE |
| Config14 | record_config14  | record_88.2KHz_2ch      | 88.2 KHz    | 2ch      | S16_LE |
| Config15 | record_config15  | record_176.4KHz_2ch     | 176.4 KHz   | 2ch      | S16_LE |
| Config16 | record_config16  | record_192KHz_2ch       | 192 KHz     | 2ch      | S16_LE |
| Config17 | record_config17  | record_352.8KHz_1ch     | 352.8 KHz   | 1ch      | S16_LE |
| Config18 | record_config18  | record_384KHz_1ch       | 384 KHz     | 1ch      | S16_LE |
| Config19 | record_config19  | record_384KHz_2ch       | 384 KHz     | 2ch      | S16_LE |
| Config20 | record_config20  | record_48KHz_2ch_S32_LE | 48 KHz      | 2ch      | S32_LE |

**Coverage Summary:**
- record_config1-record_config10: 8, 16, 24, 32, 44.1, 48 and 96 KHz; 1ch (Mono) and 2ch (Stereo)
- record_config11-record_config19 add 22.05, 88.2, 176.4, 192, 352.8 and 384 KHz
- record_config20: 48 KHz 2ch in S32_LE (ALSA and PipeWire backends)

## ALSA test definitions

This folder holds one LAVA definition per ALSA record test, named
`AudioRecord_ALSA_<microphone>_<rate>kHz_<bits>bit_<channels>ch.yaml`: the
microphone is `Mic` (the handset microphone, `SOURCE_CHOICE` `mic`) or
`HeadsetMic` (the headset microphone, `headset-mic`), and the bits are those
of the sample format (16 for S16_LE, 32 for S32_LE). Each one records 10
seconds in the format of its config with one `--config-name record_configN`.
Its params `AUDIO_BACKEND` (`alsa`) and `SOURCE_CHOICE` are passed as
`--backend` and `--source`. `RES_SUFFIX` and `LAVA_TESTCASE_ID` repeat the
file name, so the result file `AudioRecord_<RES_SUFFIX>.res` and the LAVA
test case carry the name of the definition. The runner removes an earlier
result file before its first check, so a run that stops early leaves no
result file for `send-to-lava.sh` to publish.

| Definition | Config | Sample Rate | Channels | Format | Source |
|------------|--------|-------------|----------|--------|--------|
| `AudioRecord_ALSA_Mic_8kHz_16bit_1ch.yaml` | record_config1 | 8 KHz | 1ch | S16_LE | mic |
| `AudioRecord_ALSA_Mic_16kHz_16bit_1ch.yaml` | record_config2 | 16 KHz | 1ch | S16_LE | mic |
| `AudioRecord_ALSA_Mic_32kHz_16bit_2ch.yaml` | record_config5 | 32 KHz | 2ch | S16_LE | mic |
| `AudioRecord_ALSA_Mic_44.1kHz_16bit_1ch.yaml` | record_config13 | 44.1 KHz | 1ch | S16_LE | mic |
| `AudioRecord_ALSA_Mic_48kHz_16bit_2ch.yaml` | record_config7 | 48 KHz | 2ch | S16_LE | mic |
| `AudioRecord_ALSA_Mic_48kHz_32bit_2ch.yaml` | record_config20 | 48 KHz | 2ch | S32_LE | mic |
| `AudioRecord_ALSA_Mic_96kHz_16bit_2ch.yaml` | record_config9 | 96 KHz | 2ch | S16_LE | mic |
| `AudioRecord_ALSA_Mic_192kHz_16bit_2ch.yaml` | record_config16 | 192 KHz | 2ch | S16_LE | mic |
| `AudioRecord_ALSA_Mic_352.8kHz_16bit_1ch.yaml` | record_config17 | 352.8 KHz | 1ch | S16_LE | mic |
| `AudioRecord_ALSA_Mic_384kHz_16bit_2ch.yaml` | record_config19 | 384 KHz | 2ch | S16_LE | mic |
| `AudioRecord_ALSA_HeadsetMic_16kHz_16bit_2ch.yaml` | record_config3 | 16 KHz | 2ch | S16_LE | headset-mic |
| `AudioRecord_ALSA_HeadsetMic_22.05kHz_16bit_2ch.yaml` | record_config11 | 22.05 KHz | 2ch | S16_LE | headset-mic |
| `AudioRecord_ALSA_HeadsetMic_24kHz_16bit_1ch.yaml` | record_config4 | 24 KHz | 1ch | S16_LE | headset-mic |
| `AudioRecord_ALSA_HeadsetMic_32kHz_16bit_1ch.yaml` | record_config12 | 32 KHz | 1ch | S16_LE | headset-mic |
| `AudioRecord_ALSA_HeadsetMic_44.1kHz_16bit_2ch.yaml` | record_config6 | 44.1 KHz | 2ch | S16_LE | headset-mic |
| `AudioRecord_ALSA_HeadsetMic_48kHz_32bit_2ch.yaml` | record_config20 | 48 KHz | 2ch | S32_LE | headset-mic |
| `AudioRecord_ALSA_HeadsetMic_88.2kHz_16bit_2ch.yaml` | record_config14 | 88.2 KHz | 2ch | S16_LE | headset-mic |
| `AudioRecord_ALSA_HeadsetMic_96kHz_16bit_1ch.yaml` | record_config10 | 96 KHz | 1ch | S16_LE | headset-mic |
| `AudioRecord_ALSA_HeadsetMic_176.4kHz_16bit_2ch.yaml` | record_config15 | 176.4 KHz | 2ch | S16_LE | headset-mic |
| `AudioRecord_ALSA_HeadsetMic_384kHz_16bit_1ch.yaml` | record_config18 | 384 KHz | 1ch | S16_LE | headset-mic |

With the ALSA backend requested (`--backend alsa`, as in these definitions,
or `AUDIO_BACKEND=alsa`), a first `hw:` attempt that exits 0 but records a
different rate or channel count (the nearest the hardware supports) is
retried through `plughw:`, which converts to the request. Config mode also
adds two checks to every loop that the WAV validation passed:

- Capture format: a capture fallback that recorded a format, rate or channel
  count other than requested reports FAIL.
- Recorder output: error or XRUN text printed by the final `arecord` attempt
  reports FAIL: `ERROR`, `FAIL`, `NO SUCH`, `COMMAND NOT FOUND`, and the
  messages after which `arecord` recovers and exits 0 (`UNDERRUN`, `OVERRUN`,
  `ATTEMPTING RECOVER`, `TRYING RESUME`), any letter case. The capture path is
  removed before the scan. `arecord` runs with `LC_ALL=C`, so these messages
  are the untranslated ones. The FAIL line shows the matched text with `&`,
  `<` and `>` written as `&amp;`, `&lt;` and `&gt;`, so that LAVA cannot
  mistake it for a test result or another LAVA message; the loop log keeps
  the text as `arecord` printed it. The recorder log and the failure
  diagnostics that a failed loop replays on the console, and the ALSA
  capture probe lines, are escaped the same way; the files keep the text as
  printed.

Both checks log `AUDIO_VALIDATION scope=record policy=alsa-explicit
check=capture-format|recorder-output status=PASS|FAIL`; a failed check also
logs its reason. With `--source headset-mic`, once the headset-mic route is
found, a run also logs `AUDIO_HEADSET_STATE` with `connected`, `not-connected`
or `unknown`, read from the jack control that the UCM device declares; the
state never changes the result.

| Dependency | Result when it is missing |
|------------|---------------------------|
| Base image (no `audioreach` kernel module loaded) | SKIP: the ALSA backend applies to base images |
| Headset microphone: a UCM HiFi capture device for the headset-mic route | SKIP when `alsaucm` lists the HiFi devices of every card and none is a headset microphone device; FAIL when the UCM data cannot be read or a headset microphone device is listed but cannot be used |
| Microphone: a UCM HiFi capture device, else a capture device in the ALSA inventory | SKIP when `alsaucm` lists the HiFi devices of every card, none is a microphone device other than a headset microphone and the ALSA inventory has no capture device; FAIL when the UCM data cannot be read or a device is found but cannot be used |
| `alsaucm` | Headset-mic definitions FAIL (no UCM route); mic definitions use the ALSA inventory |
| `arecord` | FAIL |
| Capture in the config format (S16_LE or S32_LE) at the requested rate and channel count, directly or through the `plughw:` retry | FAIL (capture format check or WAV validation) |
| Headset plugged in (headset-mic definitions) | The test runs. A codec that then delivers only zero samples fails the WAV validation (`all-zero-audio-payload`; the shell fallback reports `pcm-signal-validation-failed`) |
| `amixer` (headset-mic definitions) | Headset state `unknown`; no effect on the result |
| Free space for one capture (largest 15 MB: 384 KHz, 2ch, 10 seconds) | FAIL: the capture cannot be written |
| A device tree that matches `EXPECTED_DT_COMPATIBLE`, when that parameter is set | FAIL: DT/FIT preflight |

## Prerequisites

Ensure the following components are present in the target Yocto build:

- PipeWire: `pw-record`, `wpctl`
- PulseAudio: `parecord`, `pactl`
- ALSA: `arecord`
- Common tools: `pgrep`, `timeout`, `grep`, `sed`, `awk`, `dd`, `od`, `stat`
- Daemon: `pipewire` or `pulseaudio` must be running

On Debian, Ubuntu, and CentOS, the selected backend controls client package
recovery. PipeWire ensures `pw-play`, `pw-record`, and `wpctl`; ALSA ensures
`aplay` and `arecord`; PulseAudio ensures `paplay`, `parecord`, and `pactl`.
Yocto continues to use image-provided clients.

When launched by root on Debian or CentOS, the suite discovers and prepares the
regular desktop audio user, then runs PipeWire, PulseAudio, UCM, mixer, and PCM
operations in that user's context. Yocto retains its native execution model.

## Backend and Route Selection

When no route is requested, `auto` discovers a built-in microphone first and then a headset microphone on the running target. A real PipeWire audio source uses `pw-record`, and a real PulseAudio source uses `parecord`. `mic` and `microphone` explicitly select the built-in microphone route. `headset-mic`, `headset_mic`, and quoted `headset mic` explicitly select the headset microphone route. `--source auto` restores automatic selection. Camera, dummy, null, monitor, and loopback PipeWire nodes are not accepted as physical microphone sources. The selected backend, request source, explicitness, requested alias, canonical route, runtime target, and UCM device are emitted to standard output in an `AUDIO_ROUTE` record.

If automatic selection finds no matching managed source, the suite probes direct ALSA mic and then headset-mic routes. UCM discovery retrieves `CapturePCM`, enables and verifies the exact HiFi device, and the suite functionally probes supported capture formats. An explicit semantic source is never replaced by another source. An explicit source that cannot be discovered and opened reports FAIL, while automatic discovery with no applicable physical input reports SKIP. The remaining UCM namespace, legacy microphone fallback, and audio-remoteproc applicability rules remain unchanged.

With the ALSA backend on a base image, an explicit source that the board does not have reports SKIP: `alsaucm` lists the HiFi devices of every card, none of them is a device of the route (a headset microphone does not count as `mic`) and, for `mic`, the ALSA inventory has no capture device. The SKIP reason names the UCM devices of each card. An explicit source whose UCM data cannot be read, or whose device is found but cannot be used, reports FAIL.

An explicit backend request is never replaced:

- `--backend pipewire` or `AUDIO_BACKEND=pipewire` runs `pw-record` only and fails if the requested physical microphone source is unavailable.
- `--backend pulseaudio` or `AUDIO_BACKEND=pulseaudio` runs `parecord` only and fails if the requested source is unavailable.
- `--backend alsa` or `AUDIO_BACKEND=alsa` runs `arecord` with the discovered ALSA route.

Existing Yocto/LAVA YAML definitions keep their `SOURCE_CHOICE=mic` contract,
which is treated as an explicit built-in microphone validation. Override that
parameter with `auto` when a job should choose mic or headset-mic from runtime
evidence.

## Audio Remoteproc Preflight

Before backend discovery, the suite identifies audio remoteprocs from runtime
inventory, including Shikra's modem-hosted audio path. A running instance is
reused without requiring its firmware file to remain accessible. An offline
instance is started only when its firmware is provisioned, using shared firmware
discovery. Preparation or startup failures on an applicable instance remain FAIL.
The suite never stops a remoteproc. Non-Shikra modems are not audio dependencies,
and targets with no applicable audio remoteproc continue normal backend discovery.

## Overlay Build Support

AudioReach is not enabled for Ubuntu. An explicit `./run.sh --overlay` request
reports SKIP before any AudioReach source refresh or package operation. Rerun
without `--overlay` to validate the Ubuntu base Audio stack.

On CentOS Stream 10, an explicit `./run.sh --overlay` request ensures EPEL and
the Qualcomm aarch64 and noarch RPM repositories, refreshes DNF metadata, and
installs `audioreach-dkms`, `audioreach-pal`, and
`audioreach-pipewire-plugin`. If the DKMS package changes, reboot before
rerunning validation. Yocto remains image-provided and non-installing.

Backend client checks run after recovery of the selected backend's complete
playback and recording client package set. Package recovery failure is reported
as FAIL. In automatic discovery, a client that remains unavailable after
successful recovery produces a clean SKIP for the unavailable recording path.
An explicit backend or source request instead reports FAIL because the requested
path cannot be validated.

PulseAudio discovery rejects null, dummy, monitor, loopback, and freewheel
sources. It uses the endpoint name, description, form factor, and active port
to distinguish a built-in microphone from a headset microphone while retaining
a generic physical source as the compatibility fallback for older releases.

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
            └── AudioRecord/
                ├── run.sh         
                ├── Read_me.md
                ├── AudioRecord.yaml
                ├── AudioRecord_ALSA_*.yaml
                ├── AudioRecord_Config01.yaml
                ├── AudioRecord_Config02.yaml
                ├── ...
                └── AudioRecord_Config10.yaml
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

# Run AudioRecord using PipeWire (auto-detects backend if not specified)
./run-test.sh AudioRecord

# Force PulseAudio backend
AUDIO_BACKEND=pulseaudio ./run-test.sh AudioRecord

# Custom options via environment variables
AUDIO_BACKEND=pipewire RECORD_SECONDS=10s LOOPS=2 ./run-test.sh AudioRecord


**Directly from Test Directory**
cd Runner/suites/Multimedia/Audio/AudioRecord

# Test all 10 configs (auto-discovery mode)
./run.sh

# Test specific configs using config naming (record_config1 to record_config20)
./run.sh --config-name "record_config1"
./run.sh --config-name "record_config1 record_config2 record_config3"

# Test specific configs using descriptive names
./run.sh --config-name "record_48KHz_2ch"
./run.sh --config-name "record_8KHz_1ch"
./run.sh --config-name "record_96KHz_6ch"

# Filter configs by sample rate
./run.sh --config-filter "48KHz"
./run.sh --config-filter "96KHz"

# Filter configs by channel configuration
./run.sh --config-filter "1ch"
./run.sh --config-filter "2ch"

# Combine filters (tests configs matching any pattern)
./run.sh --config-filter "48KHz 2ch"

# Show usage/help
./run.sh --help

# Run with PipeWire, 3 loops, 10s timeout, mic source
./run.sh --backend pipewire --source mic --loops 3 --timeout 10s

# Select a headset microphone from runtime PipeWire endpoint data
./run.sh --backend pipewire --source headset-mic --loops 1

# Select the headset CapturePCM dynamically from UCM
./run.sh --backend alsa --source headset-mic --loops 1

# Run with PulseAudio, null source, strict mode, verbose
./run.sh --backend pulseaudio --source null --strict --verbose

# Provide JUnit output and disable dmesg scan
./run.sh --junit results.xml --no-dmesg

# CI/LAVA workflow: Using pre-configured YAML files
# Each configuration has its own YAML file in the same directory as run.sh
# These can be run directly by LAVA as separate test cases

# Method 1: Using the pre-configured YAML files directly (recommended for LAVA)
# LAVA will execute these automatically based on the YAML definitions

# Method 2: Using run.sh with specific configurations
./run.sh --config-name "record_config1" --res-suffix "Config01" --record-seconds 10s
./run.sh --config-name "record_config7" --res-suffix "Config07" --record-seconds 10s
./run.sh --config-name "record_config10" --res-suffix "Config10" --record-seconds 10s
# This generates AudioRecord_Config01.res, AudioRecord_Config07.res, and AudioRecord_Config10.res (no overwriting)


Environment Variables:
Variable	      Description	                                                  Default
AUDIO_BACKEND	  Selects backend: pipewire, pulseaudio, or alsa	                      auto-detect
SOURCE_CHOICE	  Recording source: auto, mic, microphone, headset-mic, or null   auto
CONFIG_NAMES      Test specific configs (e.g., "record_config1 record_config2")   record_config1
CONFIG_FILTER     Filter configs by pattern (e.g., "48KHz" or "2ch")              unset
DURATIONS	      Recording durations: short, medium, long (legacy mode only)     ""
RECORD_SECONDS	  Number of seconds to record (e.g., 5s, 10s)                     30s
LOOPS	          Number of recording loops	                                      1
TIMEOUT	          Explicit timeout override (e.g., 15s, 0=automatic)              0
AUDIO_RECORD_START_GRACE Startup/progress headroom in seconds                  5
STRICT	          Strict mode (0=disabled, 1=enabled, fail on any error)	      0
DMESG_SCAN	      Scan dmesg for errors after recording	                          1
VERBOSE	          Enable verbose logging	                                      0
JUNIT_OUT	      Path to write JUnit XML output	                              unset
RES_SUFFIX        Suffix for unique result file and log directory                 unset
LAVA_TESTCASE_ID  Unique testcase ID written into the .res file for LAVA         AudioRecord


CLI Options:
Option	                      Description
--backend	                  Select backend: pipewire, pulseaudio, or alsa
--source	                  Recording source: auto, mic, microphone, headset-mic, or null
--config-name <names>         Test specific configs using record_config1-record_config20 or descriptive names (space-separated)
--config-filter <patterns>    Filter configs by sample rate or channels (space-separated patterns)
--record-seconds <duration>   Number of seconds to record (e.g., 5s, 10s)
--durations	                  Recording durations: short, medium, long (legacy mode only)
--loops	                      Number of recording loops
--timeout <duration>          Override the automatic duration-based watchdog
--start-grace <seconds>      Startup/progress headroom, default: 5
--strict [0|1]                Enable strict mode (0=disabled, 1=enabled)
--no-dmesg	                  Disable dmesg scan
--res-suffix <suffix>         Suffix for unique result file and log directory (e.g., "Config01" generates AudioRecord_Config01.res and results/AudioRecord_Config01/)
--lava-testcase-id <id>       Unique testcase ID written into the .res file for LAVA (e.g., "AudioRecord_Config01")
--junit <file.xml>            Write JUnit XML output
--verbose	                  Enable verbose logging
--help	                      Show usage instructions
```

### Recording watchdog and clock handling

PipeWire records directly from the discovered source using `pw-record --target`.
The selected `wpctl` global ID is resolved in the audio-user session to
`node.name`, or a positive `object.serial` when the name is unavailable.
Global IDs and serials are different identifiers. `AUDIO_RECORD_TARGET` logs
both the discovery ID and the actual recorder target. Failed inspection or
missing target properties produce FAIL rather than recording the default input.
It does not change the session's default microphone, restart the server after a
capture failure, or substitute an unrelated virtual ALSA input. Source discovery
before capture retains its existing automatic-backend policy.

With `TIMEOUT=0`, PipeWire allows requested duration plus
`AUDIO_RECORD_START_GRACE` (default five seconds) for the first WAV payload.
Once payload arrives, AudioRecord retains the original total budget of
`2 * (requested duration + start grace)` rather than shortening it to a separate
capture window. For `--record-seconds 5s --start-grace 5`, the first payload must
arrive within ten seconds and recording is bounded to twenty seconds total.
Recording stops as soon as five seconds of PCM are present. A fast startup leaves
more time for a buffered or converting stream to deliver those samples, without
increasing the existing absolute budget. A missing header or missing initial
payload still fails at the startup limit. No-progress stalls still fail after
`max(start grace, 3)` seconds. The budget never renews on each growth event.
These limits include file-buffering delays, and graceful finalization is allowed
up to three additional seconds.

This changes only AudioRecord automatic PipeWire capture, on both base and
overlay stacks. Shared-helper callers without the opt-in validation policy and
captures with a playback-completion marker retain their existing separate-window
behavior. AudioLoopback, ALSA and PulseAudio capture timing is unchanged.
Slow delivery remains visible in `AUDIO_CAPTURE` timing and byte-rate summaries.
Successful functional capture does not prove real-time throughput or calibration
health. Actual WAV duration, format, signal and recorder failures remain subject
to the existing validation policy.

An explicit `--timeout` / `TIMEOUT` replaces the total capture deadline, without
extra startup grace or retries. Startup and idle checks still apply. It does not
lower PipeWire's requested sample duration. Set it high enough for startup and
the requested capture. Termination allows up to three additional seconds to
finalize the WAV, then kills and reaps only the test-owned recorder. Forced kill,
early recorder exit, startup failure and stall are FAIL. If samples are still
arriving at the deadline and the recorder stops gracefully, the monitor returns
an expected watchdog status. Final WAV validation then decides the result using
the existing `AUDIO_RECORD_MIN_DURATION_RATIO` (default `0.70`), format and signal
checks. For a five-second request, a valid 3.5-second or longer WAV can pass after
this expected stop. A shorter WAV still fails. The full five seconds remains the
capture goal, and an explicit timeout does not lower the validation target. This
monitor uses image-provided shell tools and does not require Python or systemd.

ALSA and PulseAudio retain their existing capture, timeout and retry behavior.
Their automatic watchdog remains requested duration plus startup grace.

`AUDIO_CAPTURE` records the parsed WAV format, first-payload delay, byte progress
and termination reason in the per-case recorder log. On any failed loop, a
bounded head/tail of that log and, for PipeWire, bounded `wpctl status` and
selected-source inspection are saved to `<case>.log.diagnostics` and replayed to
stdout. The complete recorder log and WAV remain in the existing case directory.
Diagnostics never restart services or alter the verdict.

When the image provides `pw-link`, a read-only `pw-link -l -I` snapshot starts
at the first PCM payload while the recorder is alive. It is stopped within two
polling intervals or when capture ends, without extending the capture deadline.
The snapshot is retained as `<case>.wav.links`, including in desktop-user mode,
and replayed to stdout on failure (up to 160 lines). Missing tools, unsupported
options, and interrupted snapshots are recorded without changing PASS/FAIL.
If startup is still waiting for samples, two seconds before the earlier startup
or explicit capture deadline the monitor starts a `phase=startup-pending`
snapshot. For budgets of two seconds or less, it starts at the first poll.
`pw-link -l -I` saves live connections to `<case>.wav.links`, and optional
`pw-cli info all` saves graph objects, node/link states and properties to
`<case>.wav.graph`. Both run independently in the recorder's user session while
the recorder is alive. A hung diagnostic is killed and reaped within two polling
intervals or when recording stops, without adding time to the capture budget.
If samples subsequently arrive, the normal first-payload links replace the
startup links. The startup graph remains available.

Graph evidence is preserved in desktop-user mode and replayed on failure under
`AUDIO-RECORD-LIVE-GRAPH` (up to 240 lines). The full artifacts remain beside the
WAV. Missing tools, failed commands and truncated collection are diagnostic
limitations, not proof of missing links or a healthy server. No packages are
installed. A header-only recording remains FAIL. Live evidence helps distinguish
an unlinked recorder from graph startup failures without changing the requested
rate, channels, source, service state or validation policy.

For example, validate LeMans Config09 using runtime microphone discovery:

```sh
./run.sh --backend pipewire --source mic --config-name record_config9 --record-seconds 5s --loops 1
./run.sh --backend pipewire --source mic --config-name record_config9 --record-seconds 5s --start-grace 10 --timeout 25s --loops 1
```

Watchdog deadlines and elapsed-time reporting use monotonic uptime rather than
the system wall clock. RTC or NTP corrections during recording therefore do not
terminate the recorder early or produce an invalid elapsed time. When the wall
clock changes materially during a case, stdout includes a diagnostic such as:

```text
[WARN] ... [record_8KHz_1ch] [AUDIO-CLOCK] wall-clock correction detected step=4581451s, watchdog and elapsed accounting used monotonic time
```

The requested recording duration remains the WAV validation target. Startup
grace affects only when the recorder is stopped, so a valid recording may be
longer than the requested minimum.

Sample Output:

**Example 1: Testing specific config using config naming**
```
sh-5.3# ./run.sh --config-name "record_config1"
[INFO] 2026-01-02 12:00:46 - Base build detected (no audioreach modules), skipping overlay setup
[INFO] 2026-01-02 12:00:46 - ---------------- Starting AudioRecord ----------------
[INFO] 2026-01-02 12:00:46 - Platform Details: machine='Qualcomm Technologies, Inc. Robotics RB3gen2' target='Kodiak' kernel='6.18.0-00393-g27507852413b' arch='aarch64'
[INFO] 2026-01-02 12:00:46 - Args: backend=auto source=mic overlay=0 loops=1 durations='' record_seconds=30s timeout=0 start_grace=5 strict=0 signal_strict=0 dmesg=1 bootstrap=auto runtime_dir=auto
[INFO] 2026-01-02 12:00:46 - Backend fallback chain: pipewire pulseaudio alsa
[INFO] 2026-01-02 12:00:46 - Using backend: pipewire
[INFO] 2026-01-02 12:00:46 - Routing to source: id/name=45 label='Built-in Audio internal Mic' choice=mic
[INFO] 2026-01-02 12:00:46 - Watchdog/timeout: automatic per case, requested duration plus start_grace=5s
[INFO] 2026-01-02 12:00:46 - Using config discovery mode
[INFO] 2026-01-02 12:00:46 - Discovered 1 configs to test
[INFO] 2026-01-02 12:00:46 - [record_8KHz_1ch] Using config: record_config1 (rate=8000Hz channels=1)
[INFO] 2026-01-02 12:00:46 - [record_8KHz_1ch] loop 1/1 start=2026-01-02T12:00:46Z rate=8000Hz channels=1 backend=pipewire source=mic(45)
[INFO] 2026-01-02 12:00:46 - [record_8KHz_1ch] exec: pw-record -v --rate=8000 --channels=1 "results/AudioRecord/record_8KHz_1ch.wav"
[INFO] 2026-01-02 12:01:16 - Recorder ended through expected watchdog timeout rc=124, validated WAV payload is accepted
[INFO] 2026-01-02 12:01:16 - [record_8KHz_1ch] evidence: pw_streaming=1 pa_streaming=0 alsa_running=1 asoc_path_on=1 bytes=482634 pw_log=1
[PASS] 2026-01-02 12:01:16 - [record_8KHz_1ch] loop 1 OK (rc=0, 30s, bytes=482634)
[INFO] 2026-01-02 12:01:16 - No relevant, non-benign errors for modules [snd|asoc|audio|lpass|q6|codec|xrun|underrun|overrun|pipewire|pulseaudio] in recent dmesg.
[INFO] 2026-01-02 12:01:16 - Summary: total=1 pass=1 fail=0 skip=0
[PASS] 2026-01-02 12:01:16 - AudioRecord PASS
```

**Example 2: Testing multiple configs**
```
sh-5.3# ./run.sh --config-name "record_config1 record_config2"
[INFO] 2026-01-02 11:47:53 - Using config discovery mode
[INFO] 2026-01-02 11:47:53 - Discovered 2 configs to test
[INFO] 2026-01-02 11:47:53 - [record_8KHz_1ch] Using config: record_config1 (rate=8000Hz channels=1)
[PASS] 2026-01-02 11:48:23 - [record_8KHz_1ch] loop 1 OK (rc=0, 30s, bytes=482292)
[INFO] 2026-01-02 11:48:23 - [record_16KHz_1ch] Using config: record_config2 (rate=16000Hz channels=1)
[PASS] 2026-01-02 11:48:53 - [record_16KHz_1ch] loop 1 OK (rc=0, 30s, bytes=957768)
[INFO] 2026-01-02 11:48:53 - Summary: total=2 pass=2 fail=0 skip=0
[PASS] 2026-01-02 11:48:53 - AudioRecord PASS
```

**Example 3: Filtering configs by sample rate**
```
sh-5.3# ./run.sh --config-filter "48KHz"
[INFO] 2026-12-02 09:43:01 - Using config discovery mode
[INFO] 2026-12-02 09:43:01 - Discovered 2 configs to test
[INFO] 2026-12-02 09:43:01 - [record_48KHz_2ch] Using config: record_config7 (rate=48000Hz channels=2)
[PASS] 2026-12-02 09:43:54 - [record_48KHz_2ch] loop 1 OK (rc=0, 46s, bytes=5922860, WAV payload validated)
[INFO] 2026-12-02 09:43:54 - [record_48KHz_1ch] Using config: record_config8 (rate=48000Hz channels=1)
[PASS] 2026-12-02 09:44:45 - [record_48KHz_1ch] loop 1 OK (rc=0, 46s, bytes=2965548, WAV payload validated)
[INFO] 2026-12-02 09:44:47 - Summary: total=2 pass=2 fail=0 skip=0
[PASS] 2026-12-02 09:44:47 - AudioRecord PASS
```

**Example 4: Filtering configs by channel configuration**
```
sh-5.3# ./run.sh --config-filter "2ch"
[INFO] 2026-01-02 11:53:38 - Using config discovery mode
[INFO] 2026-01-02 11:53:38 - Discovered 5 configs to test
[INFO] 2026-01-02 11:53:38 - [record_16KHz_2ch] Using config: record_config3 (rate=16000Hz channels=2)
[PASS] 2026-01-02 11:54:08 - [record_16KHz_2ch] loop 1 OK (rc=0, 30s, bytes=1930512)
[INFO] 2026-01-02 11:54:08 - [record_32KHz_2ch] Using config: record_config5 (rate=32000Hz channels=2)
[PASS] 2026-01-02 11:54:38 - [record_32KHz_2ch] loop 1 OK (rc=0, 30s, bytes=3833788)
[INFO] 2026-01-02 11:54:38 - [record_44.1KHz_2ch] Using config: record_config6 (rate=44100Hz channels=2)
[PASS] 2026-01-02 11:55:08 - [record_44.1KHz_2ch] loop 1 OK (rc=0, 30s, bytes=5283464)
[INFO] 2026-01-02 11:55:08 - [record_48KHz_2ch] Using config: record_config7 (rate=48000Hz channels=2)
[PASS] 2026-01-02 11:55:38 - [record_48KHz_2ch] loop 1 OK (rc=0, 30s, bytes=5746732)
[INFO] 2026-01-02 11:55:38 - [record_96KHz_2ch] Using config: record_config9 (rate=96000Hz channels=2)
[PASS] 2026-01-02 11:56:09 - [record_96KHz_2ch] loop 1 OK (rc=0, 30s, bytes=11509556)
[INFO] 2026-01-02 11:56:09 - Summary: total=5 pass=5 fail=0 skip=0
[PASS] 2026-01-02 11:56:09 - AudioRecord PASS
```

**Example 5: Invalid config name (shows helpful error)**
```
sh-5.3# ./run.sh --config-name "record_config99"
[INFO] 2026-12-04 16:53:25 - Using config discovery mode
[ERROR] 2026-12-04 16:53:25 - Invalid record config name: record_config99
[ERROR] 2026-12-04 16:53:25 - Available configs: record_config1-record_config20, record_8KHz_1ch, record_16KHz_1ch, record_16KHz_2ch, record_22.05KHz_2ch, record_24KHz_1ch, record_32KHz_1ch, record_32KHz_2ch, record_44.1KHz_1ch, record_44.1KHz_2ch, record_48KHz_1ch, record_48KHz_2ch, record_48KHz_6ch, record_88.2KHz_2ch, record_96KHz_1ch, record_96KHz_2ch, record_96KHz_6ch, record_176.4KHz_2ch, record_192KHz_2ch, record_352.8KHz_1ch, record_384KHz_1ch, record_384KHz_2ch, record_48KHz_2ch_S32_LE
[SKIP] 2026-12-04 16:53:25 - AudioRecord SKIP - Invalid config name(s) provided
```

**Example 6: CI/LAVA workflow with unique result files**
```
sh-5.3# ./run.sh --config-name "record_config1" --res-suffix "Config01" --record-seconds 10s
[INFO] 2026-01-12 07:14:09 - Using unique result file: ./AudioRecord_Config01.res
[INFO] 2026-01-12 07:14:09 - ---------------- Starting AudioRecord ----------------
[INFO] 2026-01-12 07:14:09 - Using config discovery mode
[INFO] 2026-01-12 07:14:09 - Discovered 1 configs to test
[INFO] 2026-01-12 07:14:09 - [record_8KHz_1ch] Using config: record_config1 (rate=8000Hz channels=1)
[PASS] 2026-01-12 07:14:19 - [record_8KHz_1ch] loop 1 OK (rc=0, 10s, bytes=162462)
[PASS] 2026-01-12 07:14:19 - AudioRecord PASS

sh-5.3# cat AudioRecord_Config01.res
AudioRecord PASS

sh-5.3# ./run.sh --config-name "record_config7" --res-suffix "Config07" --record-seconds 10s
[INFO] 2026-01-12 07:16:01 - Using unique result file: ./AudioRecord_Config07.res
[PASS] 2026-01-12 07:16:11 - AudioRecord PASS

sh-5.3# cat AudioRecord_Config07.res
AudioRecord PASS

# Both result files exist without overwriting
sh-5.3# ls -1 AudioRecord*.res
AudioRecord_Config01.res
AudioRecord_Config07.res
```

**Example 7: CI/LAVA workflow with unique testcase IDs (prevents LAVA collisions)**
```
# Using --lava-testcase-id ensures unique testcase IDs in LAVA results
# This prevents testcase ID collisions when running multiple AudioRecord configs in parallel

sh-5.3# ./run.sh --config-name "record_config1" --res-suffix "Config01" --lava-testcase-id "AudioRecord_Config01" --record-seconds 10s
[INFO] 2026-01-12 07:20:15 - Using unique result file: ./AudioRecord_Config01.res
[PASS] 2026-01-12 07:20:25 - AudioRecord PASS

sh-5.3# cat AudioRecord_Config01.res
AudioRecord_Config01 PASS

sh-5.3# ./run.sh --config-name "record_config7" --res-suffix "Config07" --lava-testcase-id "AudioRecord_Config07" --record-seconds 10s
[INFO] 2026-01-12 07:21:30 - Using unique result file: ./AudioRecord_Config07.res
[PASS] 2026-01-12 07:21:40 - AudioRecord PASS

sh-5.3# cat AudioRecord_Config07.res
AudioRecord_Config07 PASS

# LAVA will receive unique testcase IDs:
# - AudioRecord_Config01 PASS
# - AudioRecord_Config07 PASS
# No testcase ID collisions!
```

**Example 8: Testing all 10 configs with short duration**
```
sh-5.3# ./run.sh --record-seconds 3s
[INFO] 2026-12-02 09:44:49 - Auto-detected config discovery mode (testing all 10 record configs)
[INFO] 2026-12-02 09:44:56 - Using config discovery mode
[INFO] 2026-12-02 09:44:56 - Discovered 10 configs to test
[INFO] 2026-12-02 09:44:56 - [record_8KHz_1ch] Using config: record_config1 (rate=8000Hz channels=1)
[PASS] 2026-12-02 09:45:16 - [record_8KHz_1ch] loop 1 OK (rc=0, 18s, bytes=63818, WAV payload validated)
[INFO] 2026-12-02 09:45:16 - [record_16KHz_1ch] Using config: record_config2 (rate=16000Hz channels=1)
[PASS] 2026-12-02 09:45:37 - [record_16KHz_1ch] loop 1 OK (rc=0, 18s, bytes=128330, WAV payload validated)
[INFO] 2026-12-02 09:45:37 - [record_16KHz_2ch] Using config: record_config3 (rate=16000Hz channels=2)
[PASS] 2026-12-02 09:45:57 - [record_16KHz_2ch] loop 1 OK (rc=0, 17s, bytes=193812, WAV payload validated)
[INFO] 2026-12-02 09:45:57 - [record_24KHz_1ch] Using config: record_config4 (rate=24000Hz channels=1)
[PASS] 2026-12-02 09:46:18 - [record_24KHz_1ch] loop 1 OK (rc=0, 19s, bytes=192502, WAV payload validated)
[INFO] 2026-12-02 09:46:18 - [record_32KHz_2ch] Using config: record_config5 (rate=32000Hz channels=2)
[PASS] 2026-12-02 09:46:39 - [record_32KHz_2ch] loop 1 OK (rc=0, 18s, bytes=387684, WAV payload validated)
[INFO] 2026-12-02 09:46:39 - [record_44.1KHz_2ch] Using config: record_config6 (rate=44100Hz channels=2)
[PASS] 2026-12-02 09:47:00 - [record_44.1KHz_2ch] loop 1 OK (rc=0, 19s, bytes=707412, WAV payload validated)
[INFO] 2026-12-02 09:47:00 - [record_48KHz_2ch] Using config: record_config7 (rate=48000Hz channels=2)
[PASS] 2026-12-02 09:47:21 - [record_48KHz_2ch] loop 1 OK (rc=0, 18s, bytes=581676, WAV payload validated)
[INFO] 2026-12-02 09:47:21 - [record_48KHz_1ch] Using config: record_config8 (rate=48000Hz channels=1)
[PASS] 2026-12-02 09:47:42 - [record_48KHz_1ch] loop 1 OK (rc=0, 19s, bytes=385068, WAV payload validated)
[INFO] 2026-12-02 09:47:42 - [record_96KHz_2ch] Using config: record_config9 (rate=96000Hz channels=2)
[PASS] 2026-12-02 09:48:03 - [record_96KHz_2ch] loop 1 OK (rc=0, 18s, bytes=1163092, WAV payload validated)
[INFO] 2026-12-02 09:48:03 - [record_96KHz_1ch] Using config: record_config10 (rate=96000Hz channels=1)
[PASS] 2026-12-02 09:48:25 - [record_96KHz_1ch] loop 1 OK (rc=0, 19s, bytes=769984, WAV payload validated)
[INFO] 2026-12-02 09:48:28 - Summary: total=10 pass=10 fail=0 skip=0
[PASS] 2026-12-02 09:48:28 - AudioRecord PASS
```

Results:
- Results are stored in a unique run directory below CWD/results/AudioRecord/ (or CWD/results/AudioRecord_<suffix>/ when using --res-suffix).
- Summary result file: AudioRecord.res (or AudioRecord_<suffix>.res when using --res-suffix)
- JUnit XML (if enabled): <your-path>.xml
- Diagnostic logs: dmesg snapshots, mixer dumps, record logs per test case
- **Note**: When using --res-suffix, both result files AND log directories are unique per invocation, preventing log collisions in CI/LAVA workflows


## Notes

- The script validates the presence of required tools before executing tests; missing tools result in SKIP.
- If any critical tool is missing, the script exits with an error message.
- Logs include dmesg snapshots, mixer dumps, and record logs.
- Evidence-based PASS/FAIL logic ensures reliability even if backend quirks occur.
- **Config discovery mode** is enabled by default, testing all 10 configurations automatically.
- Use `--config-name` to test specific configurations or `--config-filter` to filter by sample rate or channels.
- The `--durations` option is for legacy matrix mode only; use `--config-name` or `--config-filter` for config discovery mode (recommended).

## Working directory and reruns

Launch from a writable directory. Test-owned logs, scratch files and default
result files are stored under that invocation directory, even when using an
absolute path to `run.sh`. An inherited `TMPDIR=/data/local/tmp` is not used.
Source/config discovery still uses the installed test directory. Existing
explicit output-path options remain supported.

If a minimal image needs a test-started audio daemon, its private runtime
directory is a short `.ar.<id>` child of CWD. An excessively long CWD fails
with a request to use a shorter directory, rather than exceeding Linux's
Unix-socket path limit. Existing system-managed runtime directories are reused.

Each invocation retains a separate `results/AudioRecord[_suffix]/run-<timestamp>.<id>/` directory, including WAV files, route/volume sidecars and summaries. PipeWire captures also retain `.log.server-before` and `.log.server-after` with core identity, service PID/invocation/restart properties and up to 120 capture-window journal entries. These are replayed on failure. Missing diagnostic tools do not change the capture verdict. A healthy service setup is reused, but broken-pipe, short or silent recordings still fail without an automatic retry.

For example, use the suite directory on the DUT:

```sh
cd /var/qcom-linux-testkit/Runner/suites/Multimedia/Audio/AudioRecord
./run.sh
```

Keep the same working directory when publishing the `AudioRecord.res` file.
The LAVA definitions already launch from the suite directory. A CWD permission
or artifact-creation error must be corrected before rerunning, it is not proof
that audio hardware is absent.

## Capture deadline diagnostics

`AUDIO_CAPTURE` stdout diagnostics include the last observed payload duration,
requested duration, expected byte rate, observed byte rate including startup,
first payload time, last growth time, idle interval and effective deadline.
Completion-marker state is included when the recording path requires one.
The decision timestamp is separate from elapsed time spent stopping the recorder.
A still-progressing recording stopped at the deadline emits `status=STOPPED`,
not PASS. A stdout warning includes the collected duration and byte-rate summary,
and final WAV validation determines the result. Stalled or broken recordings
remain FAIL even when their partial WAV passes content checks. These diagnostics
do not extend capture deadlines. This expected-stop policy applies to AudioRecord
on both base and overlay PipeWire stacks, including Yocto, Debian, Ubuntu and
CentOS. AudioLoopback retains its full-duration and playback-completion checks.

For example, repeat the same runtime-selected microphone configuration:

```sh
./run.sh --backend pipewire --source mic --config-name record_config7 --record-seconds 5s --loops 2
```

Inspect the warning and final testcase result together. A WAV content PASS alone
does not override a recorder error, volume restoration failure or another suite
failure.

## Live PipeWire source format

Targeted PipeWire captures retain `<recording>.wav.source-format` beside the WAV.
At the first payload, the test queries the discovered source ID with
`pw-cli enum-params <id> Format` in the recorder's existing user session. The
read-only query runs alongside recording and is stopped within two polling
intervals or when recording ends. Missing `pw-cli` only limits diagnostics.

On failure, the source format and existing live links are printed to stdout.
Compare the source's negotiated rate/channels with the requested WAV format and
recorded byte rate to investigate slow delivery or conversion. An empty Format
response does not prove that a requested rate is unsupported. The test retains
the requested format and duration, and does not replace them with a known-working
configuration. Desktop-user artifacts are promoted with the WAV and stale
sidecars are cleared on rerun. ALSA and PulseAudio execution are unchanged.

## License

SPDX-License-Identifier: BSD-3-Clause(C) Qualcomm Technologies, Inc. and/or its subsidiaries.

## Repeated recording validation

`--loops N` (or `LOOPS=N`) runs N validations of each selected configuration or
legacy duration. Every loop must pass. A later successful recording cannot hide
an earlier recording failure. LAVA still receives one aggregate result per
invocation, and stdout reports `validated loops: passed/requested`.

With multiple loops, each attempt retains its own WAV, client log, volume/route
logs, server snapshots and available live PipeWire sidecars. For example,
`record_32KHz_2ch.loop-1.wav` and `record_32KHz_2ch.loop-1.log` belong to the first
attempt. The existing `record_32KHz_2ch.log` combines the attempt client logs for
case-level review. Single-loop artifact names are unchanged. Desktop-user WAVs
are promoted to the same per-loop final paths, and all paths stay under the
current invocation's results directory.

```sh
./run.sh --backend pipewire --source mic --config-name record_config5 --record-seconds 5s --loops 3
./run.sh --backend alsa --source mic --durations short --record-seconds 5s --loops 3
```

A sequence of PASS, FAIL, PASS produces an aggregate FAIL on every backend.
Successful repetition does not prove that prior-test state or intermittent
capture delays have been resolved.

## Capture summaries in full nightly runs

Every recording attempt writes `<client-log>.capture-summary` and prints it to
stdout, including successful attempts. It contains the final WAV validation,
available capture-progress measurements, and existing PipeWire service snapshots
before and after capture. Saved selected-source properties, live source format
and links are included when available, so requested WAV channels can be compared
with the actual source. It also retains a bounded selection and count of ACDB
calibration errors from the captured operation-window journal. Missing optional
server evidence remains a diagnostic limitation. No additional service query,
reset, package installation or sleep is introduced by the summary.

Signal warnings and observed calibration errors are explicitly logged as WARN.
A basic-integrity PASS establishes an acceptable WAV and recorder result, not
acoustic quality or a clean calibration database. The configured validation
policy still determines the result. No minimum-duration or signal threshold is
relaxed, and calibration messages alone do not establish a failed capture.

Use the existing full `Runner/plans/meta-qcom-nightly_config2.yaml` at the pinned
testkit revision to preserve nightly workload order. Compare per-attempt
summaries from that workload. For direct execution, for example:

```sh
./run.sh --backend pipewire --source mic --config-name record_config5 --record-seconds 5s --loops 3
```

ALSA and PulseAudio attempts print their WAV summary without assuming that
PipeWire services or journal tools exist. Existing detailed failure artifacts
remain available for failed attempts.
