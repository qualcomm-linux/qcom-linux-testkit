# GLES_Feature_Readback_Stability

Runs the whole matrix `--iterations` times (default 5) inside one client process. Every scene must PASS in every pass. The open descriptor count after each pass must not exceed the count after the first pass, which is the baseline. RSS is informational only: it is logged per pass and gated only when `--max-rss-growth-kb` is supplied. KGSL memory counters are not read (open gap). Needs the client to complete all iterations within `--timeout`.

## Standalone usage

```
./run.sh --iterations 5 [--max-rss-growth-kb 20000]
cat GLES_Feature_Readback_Stability.res
```

Requires python3, the bundled `Runner/utils/gles_feature_scenes.py` client
(scene list and checks in `GLES_Feature_Readback_Validation/README.md`) and the
image's libgbm, libEGL and libGLESv2. Device selection and SKIP rules are
those of `GLES_Feature_Readback_Validation`: msm render node on the base image,
msm-kms card node with `/dev/kgsl-3d0` and an Adreno renderer on the overlay
image. SKIP when neither a msm render node nor `/dev/kgsl-3d0` exists or the
client prerequisites are missing. A software renderer, wrong GPU identity or
msm/KGSL kernel fault in the run window FAILs.

Common options: `--expected-node`, `--timeout` (seconds per client process,
default 300), `--scenes` (comma separated subset), `--loop-frames` (default 300).
Run `./run.sh --help` for the full list.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
