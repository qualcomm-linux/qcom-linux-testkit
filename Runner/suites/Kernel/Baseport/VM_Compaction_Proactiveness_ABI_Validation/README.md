# VM_Compaction_Proactiveness_ABI_Validation

Sysctl ABI check for `vm.compaction_proactiveness` (range 0..100, enforced by
`proc_dointvec_minmax` in `mm/compaction.c`). Base image.

## Standalone usage

```
./run.sh
```

No parameters. Run as root. The original value is restored on exit.

* PASS: 0, 20 and 100 accepted with readback; 101, -1, abc and 1000 rejected
  with the value unchanged.
* FAIL: an accepted value does not read back, or an invalid write is accepted.
* SKIP: sysctl absent (no CONFIG_COMPACTION) or not writable.
