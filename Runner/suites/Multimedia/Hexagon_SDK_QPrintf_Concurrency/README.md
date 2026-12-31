# Hexagon_SDK_QPrintf_Concurrency

Concurrency of the Hexagon SDK qprintf example: `--clients` overlapping clients
on each runnable FastRPC domain and PD in turn, each judged like a
Hexagon_SDK_QPrintf_Validation run on its own output, its own journal lines and
its own kernel log window. With `--clients auto` (the default) the count is the
FastRPC sessions the domain offers (its devicetree compute-cb nodes) minus the
one its daemon holds, at least 2; when the devicetree does not give the count,
2 clients run (the generic minimum for an overlap). An explicit `--clients N`
is capped at the same detected capacity. The count and how it was chosen are
logged. Overlay build required (PR54670). Shares
Runner/utils/lib_hexagon_qprintf.sh with Hexagon_SDK_QPrintf_Validation, its
functional partner.

For each run, PASS needs exit 0, the success line, at least `--min-lines`
lines the DSP relayed through libadsprpc that match `--qprintf-pattern`
(default: any), no FastRPC/remoteproc fault block and no crash or recovery of
that DSP in the run's kernel log window, and its remoteproc still running.
Relayed lines are the `adsprpc:` lines adspmsgd writes, on the client's own
output or in the journal under the client's own PID; libadsprpc's HLOS lines
(`ADSPRPC: ...`, `adsprpc:apps:...`) and any other client text do not count,
and overlapping clients never credit each other's lines. Without journalctl
and with nothing relayed on the client output the relay cannot be observed and
the run SKIPs saying so.

## Payload

No image ships the Hexagon SDK examples. The suite uses `--sdk-dir DIR` (YAML
`SDK_DIR`, an example tree you pushed to the target), else `--app-dir DIR` (YAML
`APP_FALLBACK_DIR`, the top directory of the `hexagon-sdk-examples.tar.gz` payload the
CI controller staged). Nothing is downloaded on the target. Layout per example:
`<example>/<example>`, `<example>/lib<example>.so` and `<example>/lib<example>_skel.so`,
or `<example>/hexagon_v<NN>/lib<example>_skel.so` per Hexagon architecture; the
directory matching the architecture each DSP runs (read from the ELF header of the
firmware file its remoteproc names, else of its FastRPC shell) is put first on `DSP_LIBRARY_PATH` and
`ADSP_LIBRARY_PATH` for that domain's runs. No payload: SKIP naming both options. A
given path without the example, or a payload without a skeleton for any runnable
domain: FAIL.

## Standalone usage

    ./run.sh [--sdk-dir DIR] [--app-dir DIR] [--example NAME]
             [--domain-name NAME] [--pd-mode both|signed-only|unsigned-only]
             [--farf-mask MASK] [--timeout SEC] [--clients N|auto]

Defaults match the YAML params. One domain and PD is enough: the clients
overlap on it. SKIP: not root, no payload given through `--sdk-dir` or
`--app-dir`, no runnable domain, the DSP log relay cannot be observed. Failures
print the example output head per failing client. Evidence:
results/Hexagon_SDK_QPrintf_Concurrency/.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
