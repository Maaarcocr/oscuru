#include "CUnpack.h"
#include <libraw/libraw.h>
#include <cmath>
#include <cstring>
#include <cstdlib>
#include <memory>

// These type 2 NEFs store 257 knots. LibRaw expands them at a power-of-two
// spacing and truncates. Interpolate the 256 useful knots across the inclusive
// code range and round once. Work on the small table before unpack.
void oscuru_nikon_curve(uint16_t *curve, size_t count) {
    if (!curve || (count != 4096 && count != 16384) || curve[0] != 0) return;
    const unsigned last = unsigned(count - 1);
    const unsigned step = unsigned(count / 256);
    // The padding interval can repeat the plateau or rise to a full-scale
    // sentinel. Check it separately so the ramp cannot hide the plateau.
    const unsigned end = 255 * step;
    const bool sentinel = curve[last] != curve[end];
    if (curve[end] > last) return;
    for (unsigned j = 1; j < step; ++j) {
        const unsigned expected = sentinel ? (last - curve[end]) * j / step : 0;
        if (curve[end + j] != curve[end] + expected) return;
    }
    unsigned top = end;
    while (top > 0 && curve[top - 1] == curve[top]) --top;
    if (top == 0 || top == end || top % step) return;
    for (unsigned i = 1; i <= top; ++i)
        if (curve[i] <= curve[i - 1]) return;

    uint16_t knots[256];
    for (unsigned i = 0; i < 256; ++i) knots[i] = curve[i * step];
    auto sample = [&](unsigned i) {
        const unsigned q = i * 255 / last, r = i * 255 % last;
        return ((last - r) * knots[q] + r * knots[q + 1] + last / 2) / last;
    };
    if (sample(top) == sample(top - 1)) return;
    for (unsigned i = 1; i <= top; ++i) curve[i] = uint16_t(sample(i));
    // Preserve the final run of equal codes that bounds LibRaw's predictors.
    for (unsigned i = top + 1; i <= (sentinel ? end : last); ++i) curve[i] = curve[top];
}

static void prepareNikonCurve(LibRaw &reader, const void *bytes, size_t count) {
    const auto &u = reader.get_internal_data_pointer()->unpacker_data;
    const char *decoder = reader.unpack_function_name();
    constexpr size_t length = 12 + 257 * 2;
    if (reader.imgdata.makernotes.nikon.NEFCompression != 4 ||
        (u.tiff_bps != 12 && u.tiff_bps != 14) ||
        u.meta_offset <= 0 || count < length || uint64_t(u.meta_offset) > count - length ||
        !decoder || std::strcmp(decoder, "nikon_load_raw()") != 0) return;
    // Check the version and knot count at the codec's own metadata offset.
    // The count 0x0101 reads the same in either byte order.
    const auto *p = static_cast<const uint8_t *>(bytes) + u.meta_offset;
    if (p[0] == 0x44 && p[1] == 0x20 && p[10] == 1 && p[11] == 1)
        oscuru_nikon_curve(reader.imgdata.color.curve, 1u << u.tiff_bps);
}

// ARW2 expands 11-bit codes through even entries of the camera curve.
// Its last segment can overshoot the 14-bit sensor range. Lightroom clips
// those codes to 16383, independently of the camera's reference white.
static void prepareSonyCurve(LibRaw &reader) {
    const auto &u = reader.get_internal_data_pointer()->unpacker_data;
    libraw_decoder_info_t info{};
    if (u.tiff_bps != 14 || reader.get_decoder_info(&info) != LIBRAW_SUCCESS ||
        !(info.decoder_flags & LIBRAW_DECODER_SONYARW2)) return;
    auto &curve = reader.imgdata.color.curve;
    for (unsigned i = 0; i < 4096; i += 2)
        if (curve[i] > 16383) curve[i] = 16383;
}

// On the LX7 a zero below the pedestal marks a missing reading. Use only
// the four nearest sites of the same colour. A pair of missing neighbours
// rejects each other, so an interpolated value never feeds another repair.
void oscuru_repair_lx7(const OscuruSensor *sensor, uint16_t *samples, size_t count) {
    if (!sensor || !samples || sensor->white != 4095 ||
        std::strncmp(sensor->make, "Panasonic", sizeof(sensor->make)) ||
        std::strncmp(sensor->model, "DMC-LX7", sizeof(sensor->model))) return;
    for (auto black : sensor->black) if (!black) return;
    const size_t w = sensor->width, h = sensor->height;
    if (w < 5 || h < 5 || count / w < h) return;
    for (size_t y = 2; y < h - 2; ++y) {
        for (size_t x = 2; x < w - 2; ++x) {
            const size_t i = y * w + x;
            if (samples[i]) continue;
            const bool green = sensor->cfa[(y % 2) * 2 + x % 2] == 1;
            const size_t u = green ? w - 1 : 2;
            const size_t v = green ? w + 1 : 2 * w;
            const unsigned a = samples[i - u], b = samples[i + u];
            const unsigned c = samples[i - v], d = samples[i + v];
            if (a && b && c && d) samples[i] = uint16_t((a + b + c + d + 2) / 4);
        }
    }
}

namespace {
// LibRaw rounds the X-Trans inset origin up to a six-site boundary,
// discarding up to five rows or columns. We need only the active sensor
// aligned. Keep the requested crop for use *after* interpolation.
class CameraReader final : public LibRaw {
public:
    libraw_raw_inset_crop_t requested[2] = {};
    void readOptics(OscuruSensor *sensor) {
        set_exifparser_handler([](void *context, int tag, int type, int length, unsigned, void *, INT64) {
            auto &reader = *static_cast<CameraReader *>(context);
            tag &= 0xffff;
            if ((tag != 0xf00b && tag != 0xf010) || type != 10 || (length != 19 && length != 23)) return;
            double values[23] = {};
            for (int i = 0; i < length; ++i) {
                const auto a = int32_t(reader.get4());
                const auto b = int32_t(reader.get4());
                if (b <= 0) return;
                values[i] = double(a) / b;
            }
            auto *target = tag == 0xf00b ? reader.optics->rafDistortion : reader.optics->rafIllumination;
            std::memcpy(target, values, sizeof values);
            (tag == 0xf00b ? reader.optics->distortionLength : reader.optics->illuminationLength) = uint8_t(length);
        }, this);
        optics = sensor;
    }
    OscuruSensor *optics = nullptr;

    CameraReader() {
        callbacks.post_identify_cb = [](void *context) {
            auto &reader = *static_cast<CameraReader *>(static_cast<LibRaw *>(context));
            for (int i = 0; i < 2; ++i)
                reader.requested[i] = reader.imgdata.sizes.raw_inset_crops[i];
        };
    }
};
}

// The native codec ends at unpack(). All development, including black subtraction,
// white balance, colour and demosaic, belongs to Oscuru.
uint16_t *oscuru_unpack(const void *bytes, size_t count, OscuruSensor *sensor) {
    if (!bytes || !sensor || count < 16) return nullptr;
    try {
        // The decoder contains large lookup tables. Keep it off worker thread stacks.
        auto reader = std::make_unique<CameraReader>();
        *sensor = {};
        const bool raf = std::memcmp(bytes, "FUJIFILMCCD-RAW ", 16) == 0;
        if (raf) reader->readOptics(sensor);
        auto &data = reader->imgdata;
        data.rawparams.max_raw_memory_mb = 512;
        if (reader->open_buffer(const_cast<void *>(bytes), count) != LIBRAW_SUCCESS) return nullptr;
        const auto &id = data.idata;
        const auto &size = data.sizes;
        const bool xtrans = raf && id.filters == 9 && id.maker_index == LIBRAW_CAMERAMAKER_Fujifilm;
        if (id.dng_version || id.raw_count != 1 || id.colors != 3 || (id.filters < 1000 && !xtrans) ||
            size.pixel_aspect != 1.0 || size.width < 16 || size.height < 16 ||
            std::strncmp(id.cdesc, "RGB", 3) != 0) return nullptr;
        if (id.maker_index == LIBRAW_CAMERAMAKER_Nikon) prepareNikonCurve(*reader, bytes, count);
        if (id.maker_index == LIBRAW_CAMERAMAKER_Sony) prepareSonyCurve(*reader);
        if (reader->unpack() != LIBRAW_SUCCESS || reader->error_count() || !data.rawdata.raw_image) return nullptr;

        const auto &color = data.color;
        uint32_t pedestal = 0;
        if (color.cblack[4] || color.cblack[5]) {
            if (!xtrans || color.cblack[4] != 6 || color.cblack[5] != 6) return nullptr;
            pedestal = color.cblack[6];
            for (int i = 1; i < 36; ++i)
                if (color.cblack[6 + i] != pedestal) return nullptr;
        }
        if (!color.maximum || color.maximum > 65535 ||
            size.left_margin + size.width > size.raw_width || size.top_margin + size.height > size.raw_height ||
            size.raw_pitch % 2 || size.raw_pitch / 2 < size.raw_width || size.raw_pitch / 2 > 65536) return nullptr;
        sensor->width = size.width;
        sensor->height = size.height;
        // The inset refers to the stored sensor. The samples we return start at the
        // active area. Some cameras supply only the dimensions of a centred image.
        auto inset = [&](int index, int32_t &x, int32_t &y, int32_t &width, int32_t &height) {
            const auto &crop = xtrans ? reader->requested[index] : size.raw_inset_crops[index];
            width = crop.cwidth;
            height = crop.cheight;
            if (crop.cleft == 0xffff && crop.ctop == 0xffff) {
                x = (int(size.width) - width) / 2;
                y = (int(size.height) - height) / 2;
            } else {
                x = int(crop.cleft) - size.left_margin;
                y = int(crop.ctop) - size.top_margin;
            }
        };
        inset(0, sensor->cropX, sensor->cropY, sensor->cropWidth, sensor->cropHeight);
        inset(1, sensor->frameX, sensor->frameY, sensor->frameWidth, sensor->frameHeight);
        if (id.maker_index == LIBRAW_CAMERAMAKER_Nikon) {
            sensor->nikonPreviewWidth = data.thumbnail.twidth;
            sensor->nikonPreviewHeight = data.thumbnail.theight;
            sensor->leftMargin = size.left_margin;
        } else if (id.maker_index == LIBRAW_CAMERAMAKER_Canon) {
            sensor->canonHighlightTonePriority = data.makernotes.canon.HighlightTonePriority;
        }
        switch (size.flip) {
            case 0: sensor->orientation = 1; break;
            case 3: sensor->orientation = 3; break;
            case 5: sensor->orientation = 8; break;
            case 6: sensor->orientation = 6; break;
            default: return nullptr;
        }
        // LibRaw's COLOR coordinates start at the active area. The second green
        // can have its own subtraction level, though both greens use one matrix row.
        sensor->white = color.maximum;
        if (xtrans) {
            sensor->isXTrans = true;
            sensor->fujiDynamicRange = data.makernotes.fuji.DevelopmentDynamicRange;
            for (int y = 0; y < 6; ++y)
                for (int x = 0; x < 6; ++x)
                    sensor->xtrans[y*6 + x] = reader->COLOR(y, x);
            if (!oscuru_is_xtrans(sensor->xtrans)) return nullptr;
            for (int c = 0; c < 3; ++c) {
                const uint64_t black = uint64_t(color.black) + color.cblack[c] + pedestal;
                if (black >= sensor->white) return nullptr;
                sensor->black[c] = uint32_t(black);
            }
        } else {
            for (int y = 0; y < 8; ++y) {
                for (int x = 0; x < 2; ++x) {
                    const int index = (y % 2) * 2 + x;
                    const int c = reader->COLOR(y, x);
                    if (c < 0 || c > 3 || (c == 3 && id.cdesc[c] != 'G')) return nullptr;
                    const unsigned channel = c == 3 ? 1 : c;
                    const uint64_t black = uint64_t(color.black) + color.cblack[c];
                    if (black >= sensor->white) return nullptr;
                    if (y >= 2 && (sensor->cfa[index] != channel || sensor->black[index] != black)) return nullptr;
                    sensor->cfa[index] = channel;
                    sensor->black[index] = uint32_t(black);
                }
            }
        }
        for (int c = 0; c < 3; ++c) {
            if (!(color.cam_mul[c] > 0) || !std::isfinite(color.cam_mul[c])) return nullptr;
            if (xtrans && !(color.cam_mul[1] / color.cam_mul[c] < 64)) return nullptr;
            sensor->whiteBalance[c] = color.cam_mul[c];
            for (int i = 0; i < 3; ++i) sensor->xyzToCamera[c * 3 + i] = color.cam_xyz[c][i];
        }
        sensor->iso = data.other.iso_speed;
        sensor->seconds = data.other.shutter;
        sensor->aperture = data.other.aperture;
        sensor->focalLength = data.other.focal_len;
        sensor->focalLength35mm = data.lens.FocalLengthIn35mmFormat;
        std::strncpy(sensor->make, id.make, sizeof(sensor->make) - 1);
        std::strncpy(sensor->model, id.model, sizeof(sensor->model) - 1);
        const size_t width = size.width;
        auto *samples = static_cast<uint16_t *>(std::malloc(width * size.height * sizeof(uint16_t)));
        if (!samples) return nullptr;
        for (size_t y = 0; y < size.height; ++y) {
            const size_t row = (y + size.top_margin) * (size.raw_pitch / 2);
            std::memcpy(samples + width * y, data.rawdata.raw_image + row + size.left_margin, width * sizeof(uint16_t));
        }
        if (id.maker_index == LIBRAW_CAMERAMAKER_Panasonic)
            oscuru_repair_lx7(sensor, samples, width * size.height);
        return samples;
    } catch (...) {
        return nullptr;
    }
}

void oscuru_release(uint16_t *samples) { std::free(samples); }
