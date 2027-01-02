# Kernel hardening plan

`kernel-hardening.yaml` runs the kernel security feature suites in one job:

| Suite | Feature |
|---|---|
| `PAN_Validation` | Privileged Access Never (hardware PAN or `CONFIG_ARM64_SW_TTBR0_PAN`) |
| `Stack_Protector_Validation` | `CONFIG_STACKPROTECTOR_STRONG` and per-task canaries |
| `Shadow_Call_Stack_Validation` | `CONFIG_SHADOW_CALL_STACK` and allocated shadow stacks |
| `Kernel_CFI_Validation` | kCFI built in and enforcing for the kernel and modules |
| `Kernel_PAuth_Validation` | Kernel return address signing (`CONFIG_ARM64_PTR_AUTH_KERNEL`) |
| `BTI_Validation` | `CONFIG_ARM64_BTI_KERNEL` and BTI-guarded user mappings |
| `Module_Signature_Enforcement_Validation` | module signature enforcement, unsigned-module taint and rejection of unsigned or damaged module copies (may taint the kernel when enforcement is off) |
| `LSE_Atomics_Validation` | LSE atomics on every CPU and a verified atomic workload |

The plan does not pass `--exercise 1`, so no LKDTM oops is provoked and the
board stays usable for the next suite. `Stack_Protector_Validation` still runs
the non-destructive LKDTM `REPORT_STACK_CANARY` check when LKDTM is present.
To exercise the protections, run the individual suite definitions with
`EXERCISE: "1"` on a kernel with `CONFIG_LKDTM`, `kernel.panic_on_oops=0` and
`kernel.panic_on_warn=0`.

Missing hardware SKIPs. A protection the kernel leaves disabled FAILs and names
the configuration option and the fragment that sets it:
`kernel/configs/hardening.config` (stack protector, CFI) or
`arch/arm64/configs/hardening.config` (shadow call stack, pointer
authentication, BTI, SW_TTBR0_PAN). kCFI and kernel BTI also depend on the
compiler: kCFI needs `-fsanitize=kcfi` (such as Clang), and kernel BTI is
excluded for GCC and Clang 21 or later. When Kconfig hides them for that
reason, those checks SKIP and name the compiler. Module signature enforcement
has no upstream hardening fragment: its FAIL names `CONFIG_MODULE_SIG`, which
the image kernel configuration has to set, and `CONFIG_MODULE_SIG_FORCE=y` in
that configuration or `module.sig_enforce=1` on the kernel command line. On a
kernel that verifies signatures without enforcing them, the plan's default
`--allow-taint 1` loads one unsigned module and leaves the E taint set until
reboot.
