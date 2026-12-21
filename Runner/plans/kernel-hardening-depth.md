# Kernel hardening depth plan

`kernel-hardening-depth.yaml` runs the depth suites for the hardening
features whose behavior user space can drive and observe. It complements
[kernel-hardening.yaml](kernel-hardening.md), which checks that every feature
is built in and enabled.

| Suite | Level | Feature |
|---|---|---|
| `LSE_Atomics_Concurrency_Validation` | Concurrency | LSE `LDADDAL`/`CASAL`, LL/SC and kernel `FUTEX_WAKE_OP` increments from every CPU on one counter, exact totals, under load |
| `LSE_Atomics_Stability_Validation` | Stability | Repeated mixed rounds with secondary CPU hotplug, resource and kernel log checks |
| `LSE_Atomics_KPI` | KPI | ns per atomic increment per worker count, LSE against LL/SC |
| `PAuth_Concurrency_Validation` | Concurrency | User pointer authentication workers on every CPU under exec load, per-process keys, trapping forged pointers and corrupted returns |
| `PAuth_Stability_Validation` | Stability | Repeated worker rounds with secondary CPU hotplug |
| `PAuth_KPI` | KPI | `PACIA`+`AUTIA` and pac-ret call overhead per CPU cluster |
| `BTI_Concurrency_Validation` | Concurrency | BTI-guarded indirect branches on every CPU under load, trapping a branch to a non-landing pad |
| `BTI_Stability_Validation` | Stability | Repeated worker rounds with secondary CPU hotplug |
| `BTI_KPI` | KPI | Indirect call cost into a guarded page against an unguarded one per CPU cluster |

The stability suites run for 180 seconds each and take one secondary CPU
offline and back online every 5 iterations. The KPI suites record
measurements and only fail on a goal when one is passed explicitly. Without
the hardware feature (`atomics`, `paca` or `bti` hwcap) the PAuth and BTI
suites are skipped, and the LSE suites run the LL/SC and futex paths only.

No suite provokes a kernel fault: every trap is a user-space signal in a
child process. PAN, stack protector, shadow call stack and kCFI enforcement
can only be observed through LKDTM, which oopses the kernel; those exercises
stay in their own suites behind `--exercise 1`.
