# Debug_UFS_Probe_Race

This is a temporary debug experiment, not a product suite. It will be removed.

It measures, over repeated cold boots, whether a silent initramfs boot stall
on UFS boards depends on the probe order of the UFS host driver (`ufs_qcom`)
and its PHY driver (`phy_qcom_qmp_ufs`) when both are modules.

- `ARM=control`: rebuild the initramfs of the running kernel with `dracut -f`.
- `ARM=phy_first`: the same rebuild, plus `force_drivers+=" phy_qcom_qmp_ufs "`,
  so the PHY module is loaded (`rd.driver.pre`) before udev coldplug.

LAVA then power-cycles the board `CYCLES` times. Each boot prints the UFS
probe attempts (`ufshcd_populate_vreg ... vdd-hba-supply` lines), module
state, deferred devices and the UFS supply state, plus a
`DEBUG_UFS_RESULT` line. A boot that never reaches login ends the job.

Standalone: `./run.sh --phase arm --arm phy_first`, power-cycle the board,
then `./run.sh --phase verify --arm phy_first` after each boot.
