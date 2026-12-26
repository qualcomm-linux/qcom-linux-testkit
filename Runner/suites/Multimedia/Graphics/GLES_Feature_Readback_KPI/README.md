# GLES_Feature_Readback_KPI

After one warm-up pass the client times `--samples` (default 5) runs of every passing scene and prints median, min and max in ms plus runs per second. The table `results/GLES_Feature_Readback_KPI/kpi.tsv` and the console list renderer, GL version and workload (64x64 RGBA8 FBO). The suite PASSes when every passing scene was measured. A scene failing during measurement is FAIL. `--min-loop-fps` is an optional goal for `triangle_frame_loop` (frames/s, never defaulted).

## Standalone usage

```
./run.sh --samples 5 [--min-loop-fps 30]
cat GLES_Feature_Readback_KPI.res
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
