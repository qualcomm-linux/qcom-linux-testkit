# EUD_Validation

Validates the Qualcomm Embedded USB Debugger (EUD) driver, `qcom_eud`
(`drivers/usb/misc/qcom_eud.c`, `CONFIG_USB_QCOM_EUD`). EUD is described by
a `qcom,eud` device-tree node, for example `eud@88e0000` on QCS6490 and
`eud@88e1000` on QCS9100 boards.

## What is checked

- An enabled `qcom,eud` node exists, has a platform device, and the device
  is bound to `qcom_eud`. A modular driver is loaded for the test when it is
  not bound yet and unloaded again afterwards.
- The driver interrupt is registered under the device name in
  `/proc/interrupts`.
- `enable` reads 0 or 1. `port`, present on kernels with EUD port
  selection, reads 0 or 1.
- As root, `enable` rejects a non-boolean value and `port` rejects port 2.
  Without a `port@2` link to an enabled secondary USB controller, `port`
  must also reject port 1, which has no PHY. The driver rejects these
  before it touches the hardware, and the test verifies that no value
  changed.
- With `--exercise 1`, EUD is enabled and disabled, or disabled and
  re-enabled when it was already on, and each write is read back. While EUD
  is enabled, changing `port` must be refused. The original `enable` value
  is restored and checked on exit. If the USB port entered host mode during
  the test, the driver refuses to re-enable EUD; this is logged as a warning
  and EUD must be re-enabled after the port leaves host mode.
- No new `qcom_eud` errors or faults are logged during the test. Kernel
  faults outside the EUD driver are printed as a warning and saved in
  `kernel-other-faults.log`, but do not fail the test. On a board
  whose EUD graph has no `port@2` link to an enabled secondary USB
  controller, the probe message `failed to get controller node for port 1`
  is expected: the driver parses that optional port and ignores the result.

## Results

- PASS: every applicable check passed.
- FAIL: the node has no platform device, the driver failed to probe or is
  a different driver, the interrupt is missing, a control reports an invalid
  value or accepts invalid input, an enable change does not take effect or
  cannot be restored, or the kernel logged `qcom_eud` errors.
- SKIP: no enabled `qcom,eud` node, `CONFIG_USB_QCOM_EUD` is disabled, or the
  image has no `qcom_eud` module. `--required 1` reports these as FAIL. The
  write checks are skipped without root. The exercise is skipped when the
  driver refuses to enable EUD because its USB port is in host mode: the
  write fails with EBUSY and a USB role switch reports `host`, or the kernel
  logs the refusal. It is also skipped when EUD is already enabled and a USB
  role switch is in host mode, because disabling it could not be undone.

## Usage

```sh
./run.sh
./run.sh --required 1
./run.sh --exercise 1
```

`--exercise 1` routes the USB PHY through the EUD hub while EUD is enabled,
which can drop the board's USB device link to the host for about a second.
Use it only when the test does not depend on that link. The LAVA YAML runs
with `EXERCISE: "0"`, so a CI PASS does not cover the enable exercise. Evidence, including
the device-tree node, the initial and read-back sysfs values, the USB role
states and the kernel log window, is stored under
`./results/EUD_Validation/run-*`.
