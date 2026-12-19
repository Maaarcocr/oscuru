#pragma once
#include <stddef.h>
#include <stdint.h>

// What Swift asks of the Android host, through JNI. Each is a no-op (or fails) off Android, where
// the command line and the checks run.

/// An answer to request `id` (a line of JSON), to Kotlin's `Oscuru.answered`.
void oscuru_host_answer(int32_t id, const char *json, size_t length);
/// The application changed (a screen's state, a picture drawn): Kotlin asks for the tree again.
void oscuru_host_changed(void);
/// A picture for request `id`, RGBA8 rows top first, to Kotlin's `Oscuru.pictured`; null when none.
void oscuru_host_picture(int32_t id, const uint8_t *rgba, int32_t width, int32_t height);
/// RGBA8 encoded as a JPEG by Android's own encoder (Bitmap.compress). Returns a malloc'd buffer
/// the caller frees, or null.
uint8_t *oscuru_host_jpeg(const uint8_t *rgba, int32_t width, int32_t height, int32_t quality, size_t *length);
/// A JPEG, HEIC, PNG or WebP picture decoded by Android (ImageDecoder), upright, in extended linear
/// sRGB as premultiplied RGBA half floats, top row first. Returns a malloc'd buffer the caller
/// frees, or null when Android cannot read it.
uint16_t *oscuru_host_decode(const char *path, int32_t *width, int32_t *height);
/// Adds a photo file to the person's gallery (MediaStore, Pictures/Oscuru). 1 when added.
int32_t oscuru_host_save(const char *path);
/// A call Swift waits on (HostCalls.swift): JSON naming it, and bytes beside it (an HTTP body), to
/// Kotlin's `Oscuru.call`. Kotlin replies with `Oscuru.reply` to the same id.
void oscuru_host_call(int32_t id, const char *json, size_t length, const uint8_t *body, size_t bodyLength);
/// A line in Android's log (logcat, tag "Oscuru").
void oscuru_host_log(const char *message);
