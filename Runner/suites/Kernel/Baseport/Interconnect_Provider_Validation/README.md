# Qualcomm interconnect provider validation

`Interconnect_Provider_Validation` verifies that enabled Qualcomm Linux
interconnect providers described by the runtime device tree have corresponding
platform devices, bind to a driver, and reach synchronized state when the
kernel exposes `state_synced`.

The test discovers providers dynamically through `#interconnect-cells`. It
does not assume a SoC name, provider address, driver name, or node count.

## Result policy

- `PASS`: every discovered provider has a bound driver and every exposed
  `state_synced` attribute contains `1`.
- `FAIL`: an enabled provider is missing, unbound, unsynchronized, or has a
  persistent ICC or NoC kernel error.
- `SKIP`: no applicable Qualcomm ICC provider exists. An individual
  `state_synced` check is also skipped when that optional ABI is unavailable,
  or when the provider waits only for consumers this image has no driver for
  (see below).

A provider calls `sync_state()`, and `state_synced` becomes `1`, only after
every consumer linked to it by fw_devlink has bound. For an unsynchronized
provider the console log names each consumer whose device link is not
`active`, with its link status and driver (`none` when it never bound), and
the kernel's `sync_state() pending due to` lines. For a consumer that never
bound it also logs the consumer's last probe failure from the kernel log and
its `devices_deferred` entry, so the consumer to fix, and why it did not
bind, are in the log without the evidence files.

A provider that did not synchronize FAILs whatever keeps it waiting: until
every provider has synced, `icc_sync_state` never runs and the framework
keeps every interconnect node of the SoC at its boot floor bandwidth. The
FAIL names the first unbound consumer and its class
(`device_unbound_reason`):

- **probe deferred** or **probe failed**, from `devices_deferred` or the
  kernel log.
- **driver in the image but not bound**: its modalias resolves to a built-in
  or module driver (`modprobe -R`) but nothing was logged.
- **no driver in this image**: no probe was attempted and its modalias
  matches no built-in or module alias, while the provider's own modalias
  resolves and built-in aliases are proven to resolve (the provider's driver
  is built-in, or `modules.builtin.modinfo` lists aliases that depmod has
  indexed). The DT enables hardware the image cannot drive, for example the
  CAMX camera DT overlay (`qcom,cam-cpas`) selected by a board whose UEFI
  `VendorDtbOverlays` variable still names `camx` while it boots a base
  image without the CAMX driver. The FAIL then says so: the fix is the
  board's overlay selection or the image, not the provider.
- **unresolved**: the alias database cannot be queried, or built-in aliases
  are not proven to resolve.

Early `-EPROBE_DEFER` (`-517`) messages are not failures by themselves. Final
runtime binding is used to determine whether dependency resolution completed.

The suite is read-only. It never writes `state_synced`, because writing that
attribute forcibly invokes the provider callback independently of consumer
state.
