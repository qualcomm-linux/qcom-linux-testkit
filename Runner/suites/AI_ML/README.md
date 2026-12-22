# AI/ML Validation Suites

The benchmark coverage is split into focused suites so each command publishes
an independent result.

- Config 1/base supports only `TFLite_Benchmark_CPU`.
- Config 2/overlay supports `TFLite_Benchmark_CPU`, `TFLite_Benchmark_GPU`,
  `TFLite_Benchmark_QNNHTP` and `TFLite_Benchmark_QNNGPU`.
  `QNN_Net_Run_Version` separately validates QNN tool readiness.
- `TFLite_Benchmark_GPU` uses TFLite's built-in GPU delegate and is not
  reported as QNN coverage. `TFLite_Benchmark_QNNGPU` runs the QNN GPU backend
  through the QNN TFLite delegate.
- Model variant definitions reuse a runner with another graph and publish
  their own result name through `--result-name`, for example
  `AI_ML_Tflite_Benchmark_GPU_1_thread_googlenet_quantized.tflite` and
  `AI_ML_Tflite_Benchmark_QNNHTP_1_thread_fcn_resnet50_quantized.tflite`.

Models are external test assets. Provision the required `.tflite` file on the
device and pass its path through `--model` or `TFLITE_MODEL`. This is the
required Yocto workflow.

For LAVA, set `TFLITE_MODEL` in the selected definition's `params` to the
absolute path provisioned on the DUT during the same job. Put `params` beside
`path` and `repository`, not inside `repository` or at the job root. For example:

Under the job's existing `test.definitions` list, a CPU entry looks like this.
Replace the revision with the full PR head SHA and the model path with the
actual provisioned file:

```yaml
- repository: https://github.com/qualcomm-linux/qcom-linux-testkit.git
  from: git
  revision: REPLACE_WITH_FULL_PR_HEAD_SHA
  path: Runner/suites/AI_ML/TFLite_Benchmark_CPU/AI_ML_Tflite_Benchmark_CPU_3_thread_inception_v3_quant.tflite.yaml
  name: tflite-cpu-inception
  params:
    TFLITE_MODEL: /opt/test-models/inception_v3_quantized.tflite
    TFLITE_TIMEOUT: "180"
    TFLITE_CONFIGURATION: auto
```

The definitions forward timeout, configuration, model, executable and delegate
controls as CLI arguments. Null or empty optional overrides are omitted. The
legacy `TFLITE_FETCH_MODEL` switch remains supported without enabling downloads
by default.
Leaving the model empty still produces SKIP, installing the benchmark package
does not supply a model. GPU/HTP also require Config 2 runtime libraries,
selecting an overlay or supplying a model does not replace those prerequisites.

### Parameter mapping

Use definition parameter names in LAVA, not raw `benchmark_model` flags:

| Definition parameter | Runner argument | Benchmark effect |
| --- | --- | --- |
| `TFLITE_MODEL` | `--model PATH` | `--graph=PATH`, a readable DUT file |
| `TFLITE_BENCHMARK_BINARY` | `--benchmark PATH_OR_NAME` | Optional executable override, otherwise discover the installed tool |
| `TFLITE_TIMEOUT` | `--timeout SECONDS` | Runner wall-clock limit, default 120, maximum 600, not the benchmark's `--max_secs` |
| `TFLITE_CONFIGURATION` | `--configuration MODE` | `auto`, `config1`/`base`, or `config2`/`overlay` applicability policy |
| `TFLITE_DELEGATE_LIBRARY` | `--delegate PATH_OR_NAME` | HTP only, `--external_delegate_path`, otherwise discover the installed delegate |
| `TFLITE_DELEGATE_OPTIONS` | `--delegate-options OPTIONS` | HTP only, one `--external_delegate_options` argument |
| `QNN_NET_RUN_BINARY` | `--qnn-net-run PATH_OR_NAME` | QNN readiness only, executable override for `--version` |
| `QNN_VERSION_TIMEOUT` | `--timeout SECONDS` | QNN readiness only, default 10 |

The three benchmark definitions retain their fixed profiles: three CPU threads
or one GPU/HTP thread, 100 runs and operator profiling. Do not supply undeclared
`NUM_THREADS`, `NUM_RUNS` or `OPTIONS` parameters. A one-run smoke command is not
equivalent to these performance tests. Set the enclosing LAVA test timeout long
enough for prerequisite checks, the requested runner timeout and result upload.

The default HTP options are `backend_type:htp;`. If the installed QNN runtime
needs explicit backend or DSP skeleton paths, override the entire string,
retaining `backend_type:htp`. Use paths from that image's runtime package,
not another board's layout. For example, in the HTP definition's `params`:

```yaml
TFLITE_MODEL: /opt/test-models/yolov8_det_w8a8.tflite
TFLITE_CONFIGURATION: config2
TFLITE_DELEGATE_LIBRARY: null
TFLITE_DELEGATE_OPTIONS: 'backend_type:htp;library_path:/PATH/TO/libQnnHtp.so;skel_library_dir:/PATH/TO/SKELETON_DIRECTORY'
```

Replace the placeholder paths before submission, or leave the optional override
null to keep the existing default. Options are semicolon-separated `key:value`
pairs, not a shell command or comma-separated list. The YAML passes the complete
value as one quoted argument, including spaces in paths. TensorFlow's external
delegate provider parses these pairs and passes them to the installed delegate.
Library and skeleton options depend on that delegate's supported interface.

## Supply models for LAVA

The Hugging Face model cards are the starting point, not DUT model paths:

| Definition | Required asset | Source |
| --- | --- | --- |
| CPU, three threads | Inception V3 quantized TFLite graph | [Qualcomm Inception-v3 model card](https://huggingface.co/qualcomm/Inception-v3), select TFLITE, w8a8 |
| GPU, one thread | The same Inception V3 quantized TFLite graph | Same source, full GPU delegation must still pass on the installed runtime |
| QNN HTP, one thread | Exported YOLOv8 detection quantized TFLite graph | [Qualcomm YOLOv8-Detection model card](https://huggingface.co/qualcomm/YOLOv8-Detection), follow its export instructions |
| QNN version | No model | Image-provided `qnn-net-run` |

The YOLOv8 card explicitly says pre-exported assets cannot be distributed.
Obtain an authorized export, selecting the TFLite runtime and the required
quantization. A PyTorch checkpoint, ONNX model, QNN DLC or model-card URL is
not a substitute for a `.tflite` graph. Do not silently replace YOLOv8 with
another model under the YOLOv8-named result.

Download/extract models on the provisioning host, not from the Yocto test
runner. For the existing Inception release used by these suites:

```sh
mkdir -p test-models/inception-v3
curl --fail --location --connect-timeout 30 --max-time 300 \
    --output test-models/inception-v3.zip \
    https://qaihub-public-assets.s3.us-west-2.amazonaws.com/qai-hub-models/models/inception_v3/releases/v0.63.0/inception_v3-tflite-w8a8.zip
unzip -n test-models/inception-v3.zip -d test-models/inception-v3
find test-models/inception-v3 -type f -name '*.tflite' -print
```

Select the actual extracted file, record its SHA256 with `sha256sum`, and
retain the source release, precision and export/runtime details. Newer exports
are not automatically compatible with an older image runtime. Upload the
selected raw `.tflite` files to a lab-accessible artifact store. Authenticate
with a LAVA remote-artifact token owned by the job submitter, referenced by name
in the overlay `headers`. Keep the token value out of repository YAML. Never use
a pre-signed S3 or CDN URL, the job must fetch through the token-authenticated
object URL.

In a custom LAVA job, inject the files into the rootfs that the job will flash,
then point each benchmark definition at its destination. For a QDL job with
`rootfs_image` on a dispatcher supporting `qcomflash.overlays` (the extension
used by this workflow's media staging), merge this fragment into its existing
`deploy.qcomflash` block,
preserving the build URL, authentication and other deployment settings. Replace
all placeholders. Convert an existing `apply-overlay: true` to `overlays.lava:
true`, retaining any other overlays:

```yaml
format: ext4
overlays:
  lava: true
  inception-model:
    url: https://ARTIFACT_HOST/PATH/inception_v3_quantized.tflite
    sha256sum: REPLACE_WITH_RAW_MODEL_SHA256
    headers:
      QLIAuthorization: REPLACE_WITH_LAVA_ARTIFACT_TOKEN_NAME
    format: file
    path: /opt/test-models/inception_v3_quantized.tflite
  yolov8-model:
    url: https://ARTIFACT_HOST/PATH/yolov8_det_w8a8.tflite
    sha256sum: REPLACE_WITH_RAW_MODEL_SHA256
    headers:
      QLIAuthorization: REPLACE_WITH_LAVA_ARTIFACT_TOKEN_NAME
    format: file
    path: /opt/test-models/yolov8_det_w8a8.tflite
```

This fragment assumes the flashed filesystem is the booted root. OSTree and
other immutable layouts need a writable destination visible from the booted
deployment, plus the corresponding mount/handoff in the same job. Do not reuse
files left on a device by an earlier job, flashing can erase them and the
scheduler may assign a different device. Validate the complete job before
submitting it. This is not a portable fragment for every upstream LAVA version.
If the dispatcher does not support it, provision the models through the image
build or the lab's supported deployment method instead. No DUT download utility
is needed for dispatcher-side injection.

### PR validation workflow

The LAVA PR validation workflow stages the published AI/ML model bundle,
`test/AI_ML/classification.tar.gz` in the QLI test artifact bucket, the same way
it stages the audio and video media. The bundle is extracted to
`/home/testkit-media/aiml` in the flashed rootfs. Both the workflow and the
LAVA dispatcher fetch it with the `QLIAuthorization` artifact token, not a
pre-signed URL. Each benchmark definition
names its graph by file name in `TFLITE_MODEL_ASSET`. When `TFLITE_MODEL` is
empty, the workflow sets it to the staged file:

| Definition | `TFLITE_MODEL_ASSET` |
| --- | --- |
| CPU, three threads | `inception-v3-w8a8.tflite` |
| GPU, one thread | `inception-v3-w8a8.tflite` |
| QNN HTP, one thread | `yolov8_det_w8a8.tflite` |
| GPU, one thread, GoogLeNet | `googlenet-w8a8.tflite` |
| QNN HTP, one thread, FCN-ResNet50 | `fcn-resnet50-w8a8.tflite` |
| QNN GPU, one thread | `yolov8_det_float.tflite` |

An explicit `TFLITE_MODEL` is kept and nothing is staged for that definition.
A file name that is not in the bundle is logged with the available graphs and
the suite reports SKIP. A null asset disables staging.

To run only these suites, leave `test_names` empty, select `image_type:
overlay` and `include_meta_qcom: false`, and supply explicit `selections`:

```json
{
  "Runner/suites/AI_ML/TFLite_Benchmark_CPU": {
    "path": "Runner/suites/AI_ML/TFLite_Benchmark_CPU/AI_ML_Tflite_Benchmark_CPU_3_thread_inception_v3_quant.tflite.yaml",
    "group": "pre-merge-basic",
    "params": {"TFLITE_CONFIGURATION": "config2"}
  },
  "Runner/suites/AI_ML/TFLite_Benchmark_GPU": {
    "path": "Runner/suites/AI_ML/TFLite_Benchmark_GPU/AI_ML_Tflite_Benchmark_GPU_1_thread_inception_v3_quant.tflite.yaml",
    "group": "pre-merge-basic",
    "params": {"TFLITE_CONFIGURATION": "config2"}
  },
  "Runner/suites/AI_ML/QNN_Net_Run_Version": {
    "path": "Runner/suites/AI_ML/QNN_Net_Run_Version/AI_ML_QNN_Net_Run_Version.yaml",
    "group": "pre-merge-basic",
    "params": {}
  }
}
```

For base validation select only CPU with `TFLITE_CONFIGURATION: config1`. Keep
the existing names/result IDs for plan compatibility and supply the named
models for the named validation.

On supported desktop distributions, the Inception CPU and GPU suites can
explicitly download the official Qualcomm AI Hub Models TFLite `w8a8` asset
with `--fetch-model`. The default release is `0.63.0`, the latest public tag
reviewed when this code was written. The test uses only preinstalled download
tools and never installs packages. YOLOv8 remains side-loaded because that
release does not publish a directly fetchable asset due to upstream licensing.

The primary executable package is `tensorflow-lite-qcom-apps`. QNN coverage
also needs the image-provided QNN delegate and backend runtime. GStreamer
packages are not required by these `benchmark_model` suites and remain the
responsibility of the separate GStreamer AI/ML coverage.

Debian and Ubuntu package mappings are defined as:

- `ai-ml-tflite`: `tensorflow-lite-qcom-apps`
- `ai-ml-qnn`: `tensorflow-lite-qcom-apps libqnn-dev qnn-tools`
- `benchmark_model`: `tensorflow-lite-qcom-apps`
- `qnn-net-run`: `qnn-tools`

The mappings are used for dependency reporting only. The suites never install
packages at runtime. CentOS mappings remain intentionally undefined until its
exact RPM package names are confirmed.

The benchmark runners accept `--config1`/`--base`, `--config2`/`--overlay`, or
`--auto`. Auto mode identifies Config 2 when both `libQnnTFLiteDelegate.so` and
`libQnnHtp.so` are installed; otherwise it selects Config 1. GPU and HTP suites
skip before model execution when Config 1 is active. CPU remains valid on both
configurations. Explicit configuration selection is useful when CI already
knows which image configuration was deployed. An explicit selection that does
not match the installed runtime evidence produces SKIP because the requested
test environment is unavailable on that image.

Each benchmark publishes the end-to-end `Inference (avg)` value in microseconds
and milliseconds. Older benchmark builds that expose only a
`Timings (microseconds)` summary remain supported. A run cannot pass when the
average timing value is absent, malformed, or zero. GPU and QNN HTP runs must
also confirm complete accelerator delegation and fail if CPU fallback occurs.

## Yocto validation

Yocto requires models to be side-loaded by the user. For example:

```sh
ls -lh \
    /tmp/inception_v3_quantized.tflite \
    /tmp/yolov8_det_w8a8.tflite \
    /tmp/yolox.tflite
```

Run all four focused tests from the repository root:

```sh
# Config 2 QNN tool readiness
cd Runner/suites/AI_ML/QNN_Net_Run_Version
./run.sh

# Config 1 or Config 2 CPU inference
cd ../TFLite_Benchmark_CPU
./run.sh --auto --model /tmp/inception_v3_quantized.tflite

# Config 2 GPU inference
cd ../TFLite_Benchmark_GPU
./run.sh --auto --model /tmp/inception_v3_quantized.tflite

# Config 2 QNN HTP inference
cd ../TFLite_Benchmark_QNNHTP
./run.sh --auto --model /tmp/yolov8_det_w8a8.tflite
```

Additional model coverage can be run by replacing `--model` with any readable
`.tflite` graph. For example:

```sh
./run.sh --auto --model /tmp/yolov8_det_w8a8.tflite
./run.sh --auto --model /tmp/yolox.tflite
```

Use `--config1` or `--config2` when the expected image configuration is known.
The explicit value is checked against the installed QNN runtime evidence:

```sh
./run.sh --config1 --model /tmp/inception_v3_quantized.tflite
./run.sh --config2 --model /tmp/inception_v3_quantized.tflite
```

Expected configuration behavior:

| Suite | Config 1/base | Config 2/overlay |
| --- | --- | --- |
| `QNN_Net_Run_Version` | Not applicable | Supported |
| `TFLite_Benchmark_CPU` | Supported | Supported |
| `TFLite_Benchmark_GPU` | SKIP | Supported, CPU fallback is FAIL |
| `TFLite_Benchmark_QNNHTP` | SKIP | Supported, complete QNN delegation required |

Useful negative checks:

```sh
# No model: SKIP
./run.sh --auto

# Invalid explicit model: FAIL
./run.sh --auto --model /tmp/missing-model.tflite

# Invalid explicit benchmark executable: FAIL
./run.sh --benchmark /tmp/missing-benchmark \
    --model /tmp/inception_v3_quantized.tflite

# Invalid configuration value: FAIL
./run.sh --configuration invalid \
    --model /tmp/inception_v3_quantized.tflite
```

Requesting a valid but unavailable configuration produces SKIP:

```sh
# Config 1 request on a Config 2 image, or the reverse
./run.sh --config1 --model /tmp/inception_v3_quantized.tflite
./run.sh --config2 --model /tmp/inception_v3_quantized.tflite
```

Inspect the final metric and retained evidence after each benchmark:

```sh
find results -name performance.tsv -type f -print -exec cat {} \;
find results -name benchmark.log -type f -print
```
