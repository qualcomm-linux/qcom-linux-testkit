# Hexagon_SDK_Example_Stability

Repeats the example for ITERATIONS (or DURATION seconds) over the domain/PD matrix. Every iteration must succeed, leave no example process, keep the fd and thread count of the FastRPC DSP daemons (adsprpcd, cdsprpcd, ... baseline taken after the first iteration, +2 allowed; not applicable and logged when no daemon runs) and the remoteproc running, and add no kernel fault. MemAvailable is printed but not gated (system-wide). The first failing iteration is reported.

Build requirement: Config 2/overlay (FastRPC/DSP). Debug build not needed.

## Payload

The Hexagon SDK example binaries and their DSP skeletons (`lib*<example>*skel*.so`)
are not in the image. Provide them in `SDK_EXAMPLES_DIR` (default
`/opt/hexagon-sdk-examples`) or an archive in `SDK_EXAMPLES_URL`, fetched with
`extract_tar_from_url`. The skeleton directories are added to `DSP_LIBRARY_PATH`
and the per-domain variants as `fastrpc_test` does.

## Standalone usage

    ./run.sh --example calculator_plus --sdk-dir /opt/hexagon-sdk-examples

Common options: `--example --sdk-dir --sdk-url --args --success-regex --domain-name
--pd-mode --repeat --timeout --healthcheck-timeout`; see `./run.sh --help`. Each YAML
parameter maps to the option of the same name with the same default. `--args` is a
template (`-d @DOMAIN@ -U @PD@` by default) that is word-split, so it cannot contain
quoted spaces. The result is written to `Hexagon_SDK_Example_Stability_<example>.res`; evidence goes to
`results/Hexagon_SDK_Example_Stability_<example>/`.

Suite-specific parameters: ITERATIONS, DURATION, HEALTHCHECK_TIMEOUT.

## Verdicts

PASS: every selected domain x PD run succeeded with a clean kernel log.
FAIL: non-zero exit, missing success line, timeout, FastRPC/remoteproc/SMMU fault
block or DSP crash line in the run window, remoteproc not running afterwards, or an
invalid option.
SKIP (with the exact item named): not root, `<dir>/<example>` or its skeleton absent
(payload not in image), no discovered runnable domain, no domain supporting the
requested PD mode. Until the payload is staged these suites SKIP on every board.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
