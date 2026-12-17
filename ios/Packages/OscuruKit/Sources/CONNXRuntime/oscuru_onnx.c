#include "oscuru_onnx.h"

#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "onnxruntime/onnxruntime_c_api.h"

#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif
// On iPhone ONNX Runtime is linked in (apps may not load libraries of their own); elsewhere it is
// loaded from a file when first asked for.
#if defined(__APPLE__) && TARGET_OS_IPHONE
#define OSCURU_ONNX_LINKED 1
#endif

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static const OrtApi *api = NULL;
static OrtEnv *env = NULL;

struct OscuruONNXModel {
  OrtSession *session;
};

static void say(char *error, size_t size, const char *what, const char *detail) {
  if (error && size) snprintf(error, size, "%s%s%s", what, detail ? ": " : "", detail ? detail : "");
}

/// Writes a failed status's message into `error` and releases it; 1 when there was one.
static int failed(OrtStatus *status, char *error, size_t size, const char *what) {
  if (!status) return 0;
  say(error, size, what, api->GetErrorMessage(status));
  api->ReleaseStatus(status);
  return 1;
}

int oscuru_onnx_load(const char *library, char *error, size_t error_size) {
  pthread_mutex_lock(&lock);
  int result = 0;
  if (!api) {
#ifdef OSCURU_ONNX_LINKED
    (void)library;
    void *handle = (void *)1;
    const OrtApi *found = OrtGetApiBase()->GetApi(ORT_API_VERSION);
#else
    void *handle = dlopen(library, RTLD_NOW | RTLD_LOCAL);
    typedef const OrtApiBase *(*GetBase)(void);
    GetBase get = handle ? (GetBase)dlsym(handle, "OrtGetApiBase") : NULL;
    const OrtApi *found = get ? get()->GetApi(ORT_API_VERSION) : NULL;
#endif
    if (!handle) {
      say(error, error_size, "ONNX Runtime could not be loaded", dlerror());
      result = 1;
    } else if (!found) {
      say(error, error_size, "this ONNX Runtime does not offer the C API Oscuru was built with", NULL);
      result = 1;
    } else {
      api = found;
      if (failed(api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "oscuru", &env), error, error_size, "ONNX Runtime could not start")) {
        api = NULL;
        result = 1;
      }
    }
  }
  pthread_mutex_unlock(&lock);
  return result;
}

OscuruONNXModel *oscuru_onnx_open(const char *path, int threads, char *error, size_t error_size) {
  return oscuru_onnx_open_on(path, threads, 0, error, error_size);
}

OscuruONNXModel *oscuru_onnx_open_on(const char *path, int threads, int core_ml, char *error, size_t error_size) {
  if (!api) {
    say(error, error_size, "ONNX Runtime is not loaded", NULL);
    return NULL;
  }
  OrtSessionOptions *options = NULL;
  if (failed(api->CreateSessionOptions(&options), error, error_size, "no session options")) return NULL;
  if (threads > 0) api->SetIntraOpNumThreads(options, threads);
  api->SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL);
  if (core_ml) {
    // Core ML takes what it can (the Neural Engine and graphics processor included); the rest
    // stays on the processor.
    const char *keys[] = {"ModelFormat", "MLComputeUnits"};
    const char *values[] = {"MLProgram", "ALL"};
    if (failed(api->SessionOptionsAppendExecutionProvider(options, "CoreML", keys, values, 2), error, error_size, "Core ML is not available")) {
      api->ReleaseSessionOptions(options);
      return NULL;
    }
  }
  OrtSession *session = NULL;
  OrtStatus *status = api->CreateSession(env, path, options, &session);
  api->ReleaseSessionOptions(options);
  if (failed(status, error, error_size, "the model could not be opened")) return NULL;
  OscuruONNXModel *model = calloc(1, sizeof(OscuruONNXModel));
  model->session = session;
  return model;
}

void oscuru_onnx_close(OscuruONNXModel *model) {
  if (!model) return;
  api->ReleaseSession(model->session);
  free(model);
}

int oscuru_onnx_run(OscuruONNXModel *model, const OscuruONNXInput *inputs, int input_count, const char *const *output_names,
                    OscuruONNXOutput *outputs, int output_count, char *error, size_t error_size) {
  OrtMemoryInfo *memory = NULL;
  if (failed(api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &memory), error, error_size, "no memory info")) return 1;
  OrtValue **values = calloc((size_t)input_count, sizeof(OrtValue *));
  const char **names = calloc((size_t)input_count, sizeof(char *));
  OrtValue **results = calloc((size_t)output_count, sizeof(OrtValue *));
  int result = 0;
  for (int i = 0; i < input_count && !result; i++) {
    size_t count = 1;
    for (int d = 0; d < inputs[i].rank; d++) count *= (size_t)inputs[i].shape[d];
    size_t element = inputs[i].type == 7 ? sizeof(int64_t) : sizeof(float);
    ONNXTensorElementDataType type = inputs[i].type == 7 ? ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64 : ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT;
    // A tensor with no elements still needs somewhere to point.
    static int64_t nothing = 0;
    void *data = count ? (void *)inputs[i].data : (void *)&nothing;
    names[i] = inputs[i].name;
    result = failed(api->CreateTensorWithDataAsOrtValue(memory, data, count * element, inputs[i].shape, (size_t)inputs[i].rank, type, &values[i]),
                    error, error_size, "an input could not be made");
  }
  if (!result) {
    result = failed(api->Run(model->session, NULL, names, (const OrtValue *const *)values, (size_t)input_count, output_names, (size_t)output_count, results),
                    error, error_size, "the model could not run");
  }
  for (int o = 0; o < output_count && !result; o++) {
    OrtTensorTypeAndShapeInfo *info = NULL;
    if ((result = failed(api->GetTensorTypeAndShape(results[o], &info), error, error_size, "an output has no shape"))) break;
    size_t rank = 0, count = 0;
    api->GetDimensionsCount(info, &rank);
    api->GetTensorShapeElementCount(info, &count);
    ONNXTensorElementDataType type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
    api->GetTensorElementType(info, &type);
    if (rank > 8) rank = 8;
    api->GetDimensions(info, outputs[o].shape, rank);
    api->ReleaseTensorTypeAndShapeInfo(info);
    if (type != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT) {
      say(error, error_size, "an output is not made of floats", output_names[o]);
      result = 1;
      break;
    }
    void *data = NULL;
    if ((result = failed(api->GetTensorMutableData(results[o], &data), error, error_size, "an output could not be read"))) break;
    outputs[o].rank = (int)rank;
    outputs[o].count = count;
    outputs[o].data = malloc(count ? count * sizeof(float) : 1);
    memcpy(outputs[o].data, data, count * sizeof(float));
  }
  for (int i = 0; i < input_count; i++) if (values[i]) api->ReleaseValue(values[i]);
  for (int o = 0; o < output_count; o++) if (results[o]) api->ReleaseValue(results[o]);
  if (result) for (int o = 0; o < output_count; o++) { free(outputs[o].data); outputs[o].data = NULL; }
  api->ReleaseMemoryInfo(memory);
  free(values);
  free(names);
  free(results);
  return result;
}

void oscuru_onnx_free(void *pointer) { free(pointer); }
