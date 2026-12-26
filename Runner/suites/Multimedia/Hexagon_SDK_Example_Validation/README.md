# Hexagon_SDK_Example_Validation

Functional validation of the Hexagon SDK examples (benchmark, calculator_plus, corner_detect, image_dspq, qhl, qhl_hvx, ubwcdma, run_main_on_hexagon, version), one YAML per example. Each run uses a domain and PD from lib_fastrpc.sh discovery, must exit 0, print the success line, leave the domain remoteproc running and add no FastRPC/remoteproc/SMMU kernel fault or DSP crash line to the kernel log window of the run. The version example must print a non-empty DSP version string that is identical across repeats.

Build requirement: Config 2/overlay (FastRPC/DSP). Debug build not needed.

## Payload

The Hexagon SDK example binaries and their DSP skeletons (`lib*<example>*skel*.so`)
are not in the image. Provide them in `SDK_EXAMPLES_DIR` (default
`/opt/hexagon-sdk-examples`) or an archive in `SDK_EXAMPLES_URL`, fetched with
`extract_tar_from_url`. The skeleton directories are added to `DSP_LIBRARY_PATH`
and the per-domain variants as `fastrpc_test` does.

## Standalone usage

    ./run.sh --example calculator_plus --sdk-dir /opt/hexagon-sdk-examples --repeat 1

Common options: `--example --sdk-dir --sdk-url --args --success-regex --domain-name
--pd-mode --repeat --timeout --healthcheck-timeout`; see `./run.sh --help`. Each YAML
parameter maps to the option of the same name with the same default. `--args` is a
template (`-d @DOMAIN@ -U @PD@` by default) that is word-split, so it cannot contain
quoted spaces. The result is written to `Hexagon_SDK_Example_Validation_<example>.res`; evidence goes to
`results/Hexagon_SDK_Example_Validation_<example>/`.

Suite-specific parameters: REPEAT, HEALTHCHECK_TIMEOUT.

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
