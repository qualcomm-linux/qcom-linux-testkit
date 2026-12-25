# GLES_Feature_Readback_Concurrency

Starts `--concurrency` (default 4, 2 to 16) client processes together on the same GPU and `wait`s for each PID. Every process must run every scene, report no failed scene, pass the identity checks, and its per-scene verdicts must equal worker 1. Each worker records start and end stamps (nanoseconds when `date +%s%N` works, else seconds); the run FAILs unless the latest start precedes the earliest end, so a sequential run cannot PASS. Per-worker logs and verdict tables are kept in the run directory.

## Standalone usage

```
./run.sh --concurrency 4
cat GLES_Feature_Readback_Concurrency.res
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
