# WiFi On/Off

## Overview

`WiFi_OnOff` validates WiFi runtime readiness and verifies that the detected WiFi interface can be toggled down and back up.

The test performs kernel configuration checks, device tree visibility checks, module visibility logging, probe/runtime failure checks, interface detection, and interface up/down validation.

## What the test validates

- Required tools are present.
- Mandatory WiFi kernel configs are enabled.
- Optional WiFi configs are reported when visible.
- WiFi or combined WCN device tree entries are visible based on configured patterns.
- WiFi driver module visibility is logged.
- Target-specific WiFi driver kernel configs can be inferred and validated.
- Kernel logs do not show WiFi probe/runtime failures.
- A usable WiFi interface appears within the configured wait window.
- The WiFi interface can be brought down and back up.

## Dependencies

The target should provide:

- `ip`
- `iw`

The script sources the common test environment through `init_env`, then uses helpers from:

- `functestlib.sh`
- `lib_connectivity.sh`

## Usage

Run from the test directory:

```sh
./run.sh
```

Run with common overrides:

```sh
WIFI_WAIT_SECS=90 WIFI_WAIT_STEP_SECS=3 WIFI_RECOVERY_RELOAD=1 ./run.sh
```

Run with a preferred interface override:

```sh
WIFI_IFACE=wlan0 ./run.sh
```

## Configuration

| Variable | Default | Description |
|---|---|---|
| `WIFI_WAIT_SECS` | `60` | Maximum time to wait for a WiFi interface |
| `WIFI_WAIT_STEP_SECS` | `2` | Poll interval while waiting for the interface |
| `WIFI_RECOVERY_RELOAD` | `1` | Enable best-effort recovery reload behavior |
| `WIFI_RECOVERY_RELOAD_AFTER_S` | empty / auto | Time before recovery reload is attempted |
| `WIFI_PROBE_LOG_DIR` | `results/WiFi_OnOff/run-*/initial` | Directory used for WiFi probe/runtime log evidence |
| `WIFI_PROBE_LOG_TAG` | `WiFi_OnOff/probe` | Log tag used when reporting probe checks |
| `WIFI_IFACE` | empty | Optional interface override |
| `WIFI_DT_PATTERNS` | empty | Newline-separated DT compatible/name patterns |
| `WIFI_DRIVER_MODULES` | empty | Newline-separated driver module names to log/check |

Runtime drivers, modaliases and registered PHY ownership determine applicability. Caller-supplied DT patterns provide supplemental diagnostics.

Caller-supplied module names remain available for supplemental visibility logging.

## LAVA usage

The YAML exposes these parameters:

```yaml
params:
  WIFI_WAIT_SECS: "60"
  WIFI_WAIT_STEP_SECS: "2"
  WIFI_RECOVERY_RELOAD: "1"
  WIFI_RECOVERY_RELOAD_AFTER_S: ""
```

The LAVA step runs:

```sh
WIFI_WAIT_SECS="${WIFI_WAIT_SECS}" WIFI_WAIT_STEP_SECS="${WIFI_WAIT_STEP_SECS}" WIFI_RECOVERY_RELOAD="${WIFI_RECOVERY_RELOAD}" WIFI_RECOVERY_RELOAD_AFTER_S="${WIFI_RECOVERY_RELOAD_AFTER_S}" ./run.sh || true
```

The final test result is emitted through:

```sh
$REPO_PATH/Runner/utils/send-to-lava.sh WiFi_OnOff.res
```

## Output files

The test writes standard test result output through the common result helper. Probe/runtime diagnostics may be collected under:

```text
results/WiFi_OnOff/run-*/initial/
results/WiFi_OnOff/run-*/final/
results/WiFi_OnOff/run-*/runtime/
```

The directory can be changed with `WIFI_PROBE_LOG_DIR`.

## PASS criteria

The test passes when:

1. Mandatory WiFi kernel configs are enabled.
2. No WiFi probe/runtime failures are detected.
3. A WiFi interface is detected.
4. The interface can be brought down.
5. The interface can be brought back up.

## SKIP criteria

The test skips when no usable WiFi interface or runtime WiFi object is found and no probe/runtime failure is detected.
Missing required kernel or regulatory health evidence also causes SKIP,
even if down/up succeeds.

## FAIL criteria

The test fails when:

- Mandatory WiFi kernel configs are missing.
- Target-specific WiFi driver kernel configs are missing.
- WiFi probe/runtime failures are detected.
- The WiFi runtime stack is present but no usable interface appears.
- The interface cannot be brought down.
- The interface cannot be brought back up.

## Notes

- This test does not connect to an access point.
- Use `WiFi_Dynamic_IP` or `WiFi_Manual_IP` to validate association, DHCP, and external connectivity.
- The test logs extra diagnostics when no interface appears or an interface toggle operation fails.

Kernel premerge uses image-only dependency checks. Wi-Fi driver config checks
follow runtime-bound/aliased families, not sibling modules or old log names.

The selected interface's original administrative state and recorded WLAN
rfkill soft states are restored on completion or interruption. Other radio
types are untouched. A one-attempt leaf-driver recovery retains original loaded
module ownership, failed recovery or restoration remains FAIL. Confirmed kernel
fault blocks fail even when the interface is subsequently ready. Unavailable
kernel logs are reported as unverified health, never as a clean scan.
Confirmed disabled kernel configuration fails applicable hardware, unavailable
configuration is supplementary evidence rather than a substitute for runtime.
Configuration values are parsed from the shared helper's `CONFIG_NAME=value`
output. A confirmed disabled setting fails, unavailable configuration does not
replace runtime validation.

Global `regulatory.db` lookup failures are retained as regulatory diagnostics
instead of stopping the interface toggle. Inspect `wifi_regulatory_warnings.log`
under the initial and final capture directories. The selected interface must
still complete down/up and restoration successfully. A rejected global database
is WARN only after every discovered PHY proves usable self-managed regulatory
rules. Missing query evidence is SKIP. Unusable regulatory state, device firmware
failures and captured driver crashes remain FAIL.

Country-setting and random-MAC fallbacks require a usable matching radio,
a valid MAC and, for country rejection, usable regulatory channels. PASS also
requires confirmed down/up state changes and restoration. The test does not
change the country. Confirmed driver crashes remain FAIL even after recovery.
