#include "CUnpack.h"
#include <algorithm>
#include <cmath>

namespace {
// Rows and columns start at the active area. Accept every translation of
// the 6x6 tile, including the red/blue swap obtained by a shift of three.
constexpr uint8_t tile[6][6] = {
    {1,1,0,1,1,2}, {1,1,2,1,1,0}, {2,0,1,0,2,1},
    {1,1,2,1,1,0}, {1,1,0,1,1,2}, {0,2,1,2,0,1}
};

struct Offset {
    int x, y;
    float weight;
};
struct Stencil {
    int count = 0;
    Offset taps[20];
};
struct Phase {
    Stencil channel[3];
    int color;
    int before[4], after[4];
};

}

bool oscuru_is_xtrans(const uint8_t *pattern) {
    if (!pattern) return false;
    for (int dy = 0; dy < 6; ++dy)
        for (int dx = 0; dx < 6; ++dx) {
            int i = 0;
            while (i < 36 && pattern[i] == tile[(i / 6 + dy) % 6][(i + dx) % 6]) ++i;
            if (i == 36) return true;
        }
    return false;
}

// Reconstruct the camera planes once, without baking in white balance.
// Measured sites always take precedence, even above white or below black.
bool oscuru_demosaic_xtrans(const OscuruSensor *sensor, const uint16_t *raw, size_t count,
                             uint16_t *rgb, size_t capacity) {
    if (!sensor || !raw || !rgb || !oscuru_is_xtrans(sensor->xtrans) ||
        sensor->width < 16 || sensor->height < 16 || sensor->width > 65535 || sensor->height > 65535 ||
        count != size_t(sensor->width) * sensor->height || capacity / 3 < count ||
        !sensor->isXTrans || sensor->white > 65535) return false;
    const int w = int(sensor->width), h = int(sensor->height);
    const auto *cfa = sensor->xtrans;
    float scale[3];
    for (int c = 0; c < 3; ++c) {
        if (sensor->black[c] >= sensor->white || !(sensor->whiteBalance[c] > 0)) return false;
        const double ratio = sensor->whiteBalance[1] / sensor->whiteBalance[c];
        if (!(ratio > 0 && ratio < 64)) return false;
        // Blend equally between direct interpolation and the colour difference.
        scale[c] = 0.5f * float(ratio);
    }
    const float regularizer = std::max(1.0f, (sensor->white - sensor->black[0]) * 0.01f);
    constexpr int axes[4][2] = {{1,0},{0,1},{1,1},{1,-1}};
    Phase phases[36] = {};
    for (int i = 0; i < 36; ++i) {
        phases[i].color = cfa[i];
        auto color = [&](int x, int y) { return cfa[((i / 6 + y + 6) % 6) * 6 + (i + x + 6) % 6]; };
        for (int j = 0; j < 4; ++j) {
            const int dx = axes[j][0], dy = axes[j][1];
            phases[i].before[j] = color(-dx,-dy) == 1 ? 1 : 2;
            phases[i].after[j] = color(dx,dy) == 1 ? 1 : 2;
        }
        for (int y = -2; y <= 2; ++y)
            for (int x = -2; x <= 2; ++x) {
                const int d = x*x + y*y;
                if (!d || d > 5) continue;
                const int c = color(x,y);
                auto &s = phases[i].channel[c];
                s.taps[s.count++] = {x, y, 1.0f / float(d)};
            }
    }
    auto quantize = [](float x) { return uint16_t(std::clamp(x + 0.5f, 0.0f, 65535.0f)); };
    // Interpolate green along lines bracketing the missing site. One of
    // the two neighbours can be two steps away on this mosaic.
    for (int y = 0; y < h; ++y)
        for (int x = 0; x < w; ++x) {
            const size_t p = size_t(y) * w + x;
            const auto &phase = phases[(y % 6) * 6 + x % 6];
            if (phase.color == 1) { rgb[3*p+1] = raw[p]; continue; }
            float sum = 0, weights = 0;
            for (int j = 0; j < 4; ++j) {
                const int dx = axes[j][0], dy = axes[j][1];
                const int l = phase.before[j], r = phase.after[j];
                const int x0 = x - l*dx, y0 = y - l*dy, x1 = x + r*dx, y1 = y + r*dy;
                if (x0 < 0 || y0 < 0 || x1 >= w || y1 >= h || y0 >= h || y1 < 0) continue;
                const float a = raw[size_t(y0)*w+x0], b = raw[size_t(y1)*w+x1];
                const float weight = 1.0f / ((regularizer + std::abs(a-b)) * (l+r) * (dx*dx+dy*dy));
                sum += weight * (a*r + b*l) / (l+r);
                weights += weight;
            }
            if (!weights) {
                const auto &s = phase.channel[1];
                for (int i = 0; i < s.count; ++i) {
                    const auto t = s.taps[i];
                    const int u = x+t.x, v = y+t.y;
                    if (u < 0 || v < 0 || u >= w || v >= h) continue;
                    sum += t.weight * raw[size_t(v)*w+u];
                    weights += t.weight;
                }
            }
            if (!weights) return false;
            rgb[3*p+1] = quantize(sum / weights);
        }

    // The local colour difference changes more slowly than intensity.
    // Work in each channel's sensor units, using the capture gain ratio
    // only to put the green detail on the same scale.
    for (int y = 0; y < h; ++y)
        for (int x = 0; x < w; ++x) {
            const size_t p = size_t(y) * w + x;
            const auto &phase = phases[(y%6)*6+x%6];
            const float g = rgb[3*p+1];
            for (int c : {0,2}) {
                if (phase.color == c) { rgb[3*p+c] = raw[p]; continue; }
                float sum = 0, weights = 0;
                const auto &s = phase.channel[c];
                for (int i = 0; i < s.count; ++i) {
                    const auto t = s.taps[i];
                    const int u = x+t.x, v = y+t.y;
                    if (u < 0 || v < 0 || u >= w || v >= h) continue;
                    const size_t q = size_t(v)*w+u;
                    const float dg = g - rgb[3*q+1];
                    const float weight = t.weight / (regularizer + std::abs(dg));
                    sum += weight * (raw[q] + scale[c]*dg);
                    weights += weight;
                }
                if (!weights) return false;
                rgb[3*p+c] = quantize(sum / weights);
            }
        }
    return true;
}
