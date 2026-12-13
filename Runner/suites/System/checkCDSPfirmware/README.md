# checkCDSPfirmware

This focused LAVA definition reuses the shared cdsp_remoteproc runner. It passes --boot-to to set the passive readiness deadline and checks that every discovered CDSP instance reports a firmware name containing cdsp.

The runner and result file are in Runner/suites/Kernel/Baseport/cdsp_remoteproc. LAVA reports testcase ID cdsp_remoteproc.
