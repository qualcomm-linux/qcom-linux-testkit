# kvm_device_check

Checks whether the KVM device node is exposed on the DUT. The test runs locally on the DUT.

## What this test checks

The test verifies that:

- `/dev/kvm` exists.
- `/dev/kvm` is a character device.

## Scope

This test checks KVM device-node presence only. It does not change the
hypervisor mode, reboot the DUT, or start a virtual machine. A PASS therefore
confirms that `/dev/kvm` is exposed; it does not by itself prove that a guest
VM can be launched.

## Requirements

- The DUT must boot to a Linux shell.
- `/dev` must be mounted and expose device nodes.
- The testkit `Runner` directory, including `init_env` and shared utilities,
  must be kept together.
- The invocation directory must be writable for the result file and diagnostics.

## Result semantics

- **PASS** when `/dev/kvm` exists and is a character device.
- **SKIP** when `/dev/kvm` is missing and KVM is optional (`REQUIRE_KVM=false`).
- **FAIL** when `/dev/kvm` is missing and KVM is required (`REQUIRE_KVM=true`),
  or when the path exists but is not a character device.

The `--require-kvm true|false` command-line option defaults to `false`. The
LAVA parameter `REQUIRE_KVM` is passed to this option. Set it to `true` on DUTs
where KVM must be available. The shared presence/type check does not require
the node to be readable or writable.

## Output

The test writes its result in the invocation directory and creates a unique
diagnostics directory under `results/kvm_device_check/`:

```text
kvm_device_check.res
```

Expected result format:

```text
kvm_device_check PASS
kvm_device_check FAIL
```
