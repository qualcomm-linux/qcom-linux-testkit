# check_bluetooth_controller

Checks Bluetooth controller readiness on a DUT. Despite the original draft
name, this suite does not inspect firmware files or report a firmware version.

## Checks

- `bluetooth.service` is loaded and active/running.
- `bluetoothctl show` completes within 20 seconds and reports a controller
  with `Powered: yes`.

The result is written to `check_bluetooth_controller.res` in the invocation
directory. Command output is stored in a unique directory under
`results/check_bluetooth_controller/` and replayed to the test log.

The DUT must provide systemd, `bluetoothctl`, and an available, powered
Bluetooth controller.
