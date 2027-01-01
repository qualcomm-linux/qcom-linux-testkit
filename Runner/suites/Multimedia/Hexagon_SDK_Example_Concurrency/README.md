# Hexagon_SDK_Example_Concurrency

Starts CLIENTS instances of the example at once per domain/PD, waits for each PID and requires every client to succeed, remoteproc to stay running and the kernel log window of the round to be clean. CLIENTS defaults to `auto`: per domain, the FastRPC sessions it offers (its devicetree compute-cb nodes) minus the one its daemon holds, so the clients use the domain up to its capacity; 2 when the devicetree describes no fastrpc node for the domain, and a SKIP for that domain when fewer than two sessions are left. A number is capped at the same count. The count, and 4 x nproc as a generic bound, are logged. The _Load YAML adds BG_LOAD CPU busy loops.

Build requirement: Config 2/overlay (FastRPC/DSP). Debug build not needed.

## Payload

No image ships the Hexagon SDK examples. The suite uses, in this order:

1. `--sdk-dir <dir>` (YAML `SDK_DIR`): an example tree you pushed to the target;
2. `--app-dir <dir>` (YAML `APP_FALLBACK_DIR`): the top directory of the
   `hexagon-sdk-examples.tar.gz` payload the CI controller staged.

Nothing is downloaded on the target. Layout below the top directory, per example:

    <example>/<example>                       HLOS application (ARM64)
    <example>/lib<example>.so                 its FastRPC stub
    <example>/lib<example>_skel.so            DSP skeleton, one architecture
    <example>/hexagon_v<NN>/lib<example>_skel.so   or one per Hexagon architecture

For each DSP domain the skeleton directory is chosen from the Hexagon architecture
the DSP runs, read from the ELF header of the firmware file its remoteproc names
(else of its FastRPC shell), never from the board name. It is put first on
`DSP_LIBRARY_PATH` and `ADSP_LIBRARY_PATH` (and the per-DSP variants), and the
example directory on `LD_LIBRARY_PATH`, for that domain's runs only. No payload:
SKIP naming both options. A given path that does not hold the example, a
non-executable binary, or a payload without a skeleton for any runnable domain: FAIL.

Signed-PD runs (`--pd-mode both` or `signed-only`) need skeletons the DSP accepts
in a signed PD (signed, or test-signed on a debug device). With unsigned
skeletons pass `--pd-mode unsigned-only` (YAML `PD_MODE`); otherwise each
signed-PD run FAILs with the loader error in its log. Every example runs as
`<example> -d <domain> -U <pd>` unless `--args` (YAML `EXAMPLE_ARGS`) gives its own
template, so an example built with another command line needs that parameter.

## Standalone usage

    ./run.sh --example calculator_plus --sdk-dir /path/to/hexagon-sdk-examples

Common options: `--example --sdk-dir --app-dir --args --success-regex --domain-name
--pd-mode --timeout --healthcheck-timeout`; see `./run.sh --help`. Each YAML
parameter maps to the option of the same name with the same default. `--args` is a
template (`-d @DOMAIN@ -U @PD@` by default) that is word-split, so it cannot contain
quoted spaces. The result is written to `Hexagon_SDK_Example_Concurrency_<example>.res`; evidence goes to
`results/Hexagon_SDK_Example_Concurrency_<example>/`.

Suite-specific parameters: CLIENTS, ROUNDS, BG_LOAD, HEALTHCHECK_TIMEOUT.

## Verdicts

PASS: every selected domain x PD run succeeded with a clean kernel log.
FAIL: non-zero exit, missing success line, timeout, FastRPC/remoteproc fault
block or DSP crash line in the run window, remoteproc not running afterwards, or an
invalid option, a given payload path that does not hold the example, or a payload
without a skeleton for any runnable domain.
SKIP (with the exact item named): not root, no payload given through `--sdk-dir` or
`--app-dir`, no discovered runnable domain, no domain supporting the requested PD
mode. Until the CI controller stages `hexagon-sdk-examples.tar.gz` these suites SKIP
on every board in CI.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
