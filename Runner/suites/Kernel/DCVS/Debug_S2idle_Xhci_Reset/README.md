# Debug_S2idle_Xhci_Reset

Temporary debug experiment, not a product test. PASS means the diagnosis was confirmed, not that the code under test passed.

It repeats the RTC-woken s2idle cycle of DCVS_Suspend_Resume_Restore_Validation with the console kept alive through the suspend (`console_suspend=N`, loglevel 8, `pm_debug_messages`, optional `pm_print_times`). `--arm no-usb2` first unbinds the host-only USB 2.0 controller `a400000.usb`.

    ./run.sh --arm observe|no-usb2 [--cycles 4] [--sleep 10] [--print-times 0|1]
