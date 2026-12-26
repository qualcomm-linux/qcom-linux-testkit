# Hexagon_SDK_QPrintf_Validation

Functional check of the Hexagon SDK qprintf example over FastRPC (PR54670).
Config 2/overlay build required; the SDK example payload is not part of the
image yet.

Runs the example on every runnable domain (lib_fastrpc.sh discovery) in the
signed and, where supported, unsigned PD with runtime FARF logging enabled
(`<example>.farf` mask file next to the skel, removed on exit). PASS needs exit
0, the success line and at least `--min-lines` DSP-side qprintf lines (scalar
and HVX register dumps) in client output or the daemon journal.

## Standalone usage

    ./run.sh [--examples-dir DIR] [--examples-url URL] [--example NAME]
             [--example-args 'STR'] [--skel NAME] [--domain-name NAME]
             [--pd-mode both|signed-only|unsigned-only] [--farf-mask MASK]
             [--success-pattern RE] [--qprintf-pattern RE] [--min-lines N]
             [--timeout SEC]

Defaults match the YAML params (SDK_EXAMPLES_DIR=/opt/hexagon-sdk-examples).
Example arguments default to `-d @DOMAIN@ -U @PD@`.

## SKIP reasons
not root; `<dir>/<example>` or the `lib<example>_skel.so` missing (payload not
in image); no runnable domain; domain lacks the requested PD. Run failure or
missing qprintf lines FAIL. Evidence: results/Hexagon_SDK_QPrintf_Validation/.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Open gaps: a KPI suite and further functional areas (negative FARF mask, mask off, repeated sessions) are not part of this series. The default qprintf pattern matches DSP dump lines (`qprintf`, `HVX`, or `V<n>`/`v<n>` followed by `=` or `:`) in client output or FastRPC daemon journal lines after the run's cursor; override with `--qprintf-pattern`.
