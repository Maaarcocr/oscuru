#pragma once
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// Only the active sites, in sensor order. Bayer uses cfa[0] and black[0] at (0,0).
typedef struct {
    uint32_t width, height, orientation, white;
    // Recommended image within the active sites, before EXIF orientation.
    int32_t cropX, cropY, cropWidth, cropHeight;
    // Optional in-camera framing, also in active-site coordinates.
    int32_t frameX, frameY, frameWidth, frameHeight;
    // Older NEFs can omit the inset but record the output size in the preview header.
    uint16_t nikonPreviewWidth, nikonPreviewHeight, leftMargin;
    int32_t canonHighlightTonePriority;
    uint32_t cfa[4], black[4];
    // For X-Trans, black is per colour and the active tile has 36 sites.
    uint8_t xtrans[36];
    bool isXTrans;
    uint16_t fujiDynamicRange;
    uint8_t distortionLength, illuminationLength;
    double rafDistortion[23], rafIllumination[23];
    double whiteBalance[3], xyzToCamera[9];
    double iso, seconds, aperture, focalLength, focalLength35mm;
    char make[64], model[64];
} OscuruSensor;

// Returns null for a format or camera we cannot faithfully develop. On success
// the caller owns width * height samples and releases them with oscuru_release.
uint16_t *oscuru_unpack(const void *bytes, size_t count, OscuruSensor *sensor);
void oscuru_release(uint16_t *samples);

bool oscuru_is_xtrans(const uint8_t *pattern);
bool oscuru_demosaic_xtrans(const OscuruSensor *sensor, const uint16_t *raw, size_t count,
                             uint16_t *rgb, size_t capacity);

// Repair isolated missing codes in the active mosaic before black subtraction.
void oscuru_repair_lx7(const OscuruSensor *sensor, uint16_t *samples, size_t count);

// Resample the unpacker's expanded Nikon type 2 curve in place. The number
// of entries is the complete code space, either 4096 or 16384.
void oscuru_nikon_curve(uint16_t *curve, size_t count);

#ifdef __cplusplus
}
#endif
