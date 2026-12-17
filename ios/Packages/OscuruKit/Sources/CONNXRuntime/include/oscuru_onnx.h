#ifndef OSCURU_ONNX_H
#define OSCURU_ONNX_H

// A small door into ONNX Runtime's C API for Oscuru's models: load the library, open a model, run
// it on float or int64 tensors, read float tensors back. ONNX Runtime is loaded when first asked
// for (dlopen), so the package builds on every platform, with or without it; on iPhone, where an
// app may not load libraries of its own, it is linked in instead.

#include <stddef.h>
#include <stdint.h>

typedef struct OscuruONNXModel OscuruONNXModel;

typedef struct {
  const char *name;
  /// 1 float, 7 int64 (ONNX's element types).
  int type;
  const void *data;
  const int64_t *shape;
  int rank;
} OscuruONNXInput;

typedef struct {
  /// Allocated here; free it with oscuru_onnx_free.
  float *data;
  size_t count;
  int64_t shape[8];
  int rank;
} OscuruONNXOutput;

/// Loads ONNX Runtime from `library` (a path, or a name the system's loader finds; ignored on
/// iPhone). 0 when it is loaded (now or before); otherwise the reason is written into `error`.
int oscuru_onnx_load(const char *library, char *error, size_t error_size);

/// Opens the model at `path`, run with up to `threads` threads (0: ONNX Runtime's choice). NULL on
/// failure, with the reason in `error`.
OscuruONNXModel *oscuru_onnx_open(const char *path, int threads, char *error, size_t error_size);

/// As oscuru_onnx_open, with Core ML taking the parts it can when `core_ml` is 1 (Apple only).
OscuruONNXModel *oscuru_onnx_open_on(const char *path, int threads, int core_ml, char *error, size_t error_size);

void oscuru_onnx_close(OscuruONNXModel *model);

/// Runs the model on `inputs`, filling `outputs` with the outputs named. 0 on success.
int oscuru_onnx_run(OscuruONNXModel *model, const OscuruONNXInput *inputs, int input_count, const char *const *output_names,
                    OscuruONNXOutput *outputs, int output_count, char *error, size_t error_size);

void oscuru_onnx_free(void *pointer);

#endif
