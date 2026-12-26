# Force_Reboot_Stability

Stability level of the forced reboot check: `ITERATIONS` (default 3) cycles of
`reboot -f`, each verified with the same per-boot checks as
[Force_Reboot_Validation](../Force_Reboot_Validation/README.md) (new and unique
boot id, intact synced payload, writable root, no filesystem error, no new
pstore crash record, previous boot log without orderly stop or oops, or those
checks named as unproven when no previous-boot log was kept). The first
failing cycle stops the run with FAIL and names its number. Destructive, base
image, lemans-evk `fresh_boot` only.

It runs the Validation runner under the result names `Force_Reboot_Stability`
(verify) and `Force_Reboot_Stability_Arm` (arm); the options, SKIP reasons and
LAVA job order are those of the Validation README.

## Standalone usage

    ./run.sh --phase arm                 # resets after 5 s
    ./run.sh --phase verify              # after boot, arms the next cycle
    ./run.sh --phase verify              # repeat until all cycles are verified

Options: `--iterations` (default 3), `--state-dir`, `--delay`,
`--boot-timeout`, `--trigger`, `--require-prev-log`, `--payload-kib`,
`--fallback-reboot`.
