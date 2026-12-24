# TFLite QNN GPU Benchmark

Runs a provisioned TFLite graph through `libQnnTFLiteDelegate.so` with
`backend_type:gpu;`, one thread, operator profiling, and 100 measured runs.
This is QNN GPU backend coverage, separate from `TFLite_Benchmark_GPU`, which
uses TFLite's built-in GPU delegate. It is supported only on Config 2/overlay.

The target image must provide the QNN TFLite delegate and `libQnnGpu.so` from
the QAIRT runtime, plus the Adreno OpenCL library. The suite does not install
packages or download models. Provision `yolov8_det_float.tflite` and pass its
path with `--model` or `TFLITE_MODEL`. The LAVA PR workflow stages it from the
AI/ML model bundle, see `../README.md`.

When `OCL_ICD_FILENAMES` is unset and `libOpenCL_adreno.so.1` is installed, the
suite sets `OCL_ICD_FILENAMES` to that library for the benchmark process only,
so the ICD loader selects the Adreno OpenCL driver. A caller-provided
`OCL_ICD_FILENAMES` is kept. The selection is logged as `[TFLITE-OPENCL]`.

```sh
# Automatic detection, Config 2 is required
./run.sh --auto --model /opt/yolov8_det_float.tflite

# Assert Config 2 and use an explicit delegate path
./run.sh --config2 --model /opt/yolov8_det_float.tflite \
    --delegate /usr/lib/libQnnTFLiteDelegate.so
```

With `--auto`, Config 2 is detected from the QNN TFLite delegate and HTP
backend libraries, as for the other QNN suites. A missing QNN delegate or
`libQnnGpu.so` produces SKIP that names the missing library.

PASS requires creation of the QNN external delegate, confirmation that the
complete graph executes through the delegate, `TfLiteQnnDelegate` profiling
evidence, at least 100 timing samples, and a positive end-to-end average
inference time, retained in `performance.tsv`. An omitted model produces SKIP.
CPU fallback, an invalid supplied path or failed execution produces FAIL.
