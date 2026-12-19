// A run of a plan's per-pixel stages over a rectangle, fused: each pixel is fetched (loaded from the
// previous segment's picture, or resampled from the developed image through the geometry, with the
// plan's frame areas laid over it by their masks), goes through the segment's operations in order,
// and is stored once. A spatial stage's operation comes first in its segment and reads the fields
// worked out from the segment's input (`coarse*`, `fine*`).

//! include "common"
//! include "tone"
//! include "program"
//! include "place"

struct Params {
    // Texels of `output` to work out.
    rect: vec4i,
    // Frame position of `output`'s texel (0, 0).
    origin: vec2i,
    // The frame's size.
    frame: vec2i,
    // Block-image position of `input`'s texel (0, 0), when resampling.
    block_origin: vec2i,
    // Frame position of texel (0, 0) of `input` (when loaded) and of the fine fields, worked out
    // from it; and of `masks`.
    input_origin: vec2i,
    mask_origin: vec2i,
    // The segment's operations: [code, offset] pairs from word `op_start`.
    op_start: u32,
    op_count: u32,
    // 0 loads `input`; 1 resamples it as the block-averaged developed image (geometry at `geometry`).
    // 2 resamples a preview, 3 also stores the original light for the next stage.
    // 4 produces a shared preview with that light, 5 forwards it from a shared preview.
    fetch: u32,
    geometry: u32,
    // When resampling, the frame areas to lay over the picture: [count, mask…] at this word, each
    // area's block image in that layer of `areas` (on the same block grid as `input`); or none.
    areas: u32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var<storage, read> data: array<u32>;
@group(0) @binding(2) var input: texture_2d<f32>;
@group(0) @binding(3) var masks: texture_2d_array<f32>;
@group(0) @binding(4) var coarse0: texture_2d<f32>;
@group(0) @binding(5) var coarse1: texture_2d<f32>;
@group(0) @binding(6) var coarse2: texture_2d<f32>;
@group(0) @binding(7) var fine0: texture_2d<f32>;
@group(0) @binding(8) var fine1: texture_2d<f32>;
@group(0) @binding(9) var output: texture_storage_2d<{{FORMAT}}, write>;
@group(0) @binding(10) var areas: texture_2d_array<f32>;
// The picture's levels and each fitted row's terms for them (`levels_finish.wgsl`), when the tone
// curve has Whites, Blacks or Contrast: worked out once per render.
@group(0) @binding(11) var levels: texture_2d<f32>;

const OP_EXPOSURE = 1u;
const OP_PROFILE = 2u;
const OP_ADAPTIVE_TONE = 3u;
const OP_TONE_CURVE = 4u;
const OP_CUBE = 5u;
const OP_LOCAL_CUBES = 6u;
const OP_DETAIL = 7u;
const OP_VIGNETTE = 8u;
const OP_HALATION = 9u;
const OP_GRAIN = 10u;
const OP_OUTPUT = 11u;
const OP_CANVAS = 12u;

// MARK: Resampling

fn catmull_rom_weights(t: f32) -> vec4f {
    let t2 = t * t;
    let t3 = t2 * t;
    return vec4f((-t3 + 2.0 * t2 - t) * 0.5, (3.0 * t3 - 5.0 * t2 + 2.0) * 0.5, (-3.0 * t3 + 4.0 * t2 + t) * 0.5, (t3 - t2) * 0.5);
}

// Where ReferenceRenderer.resample reads one output pixel: the Catmull-Rom taps on the
// block-averaged developed image (edges clamped, in texels of the block region bound), and the lens
// vignetting's gain. The same for the photo and each of its frame areas.
struct Taps {
    location: vec2f,
    columns: vec4i,
    rows: vec4i,
    wx: vec4f,
    wy: vec4f,
    gain: f32,
}

fn taps(position: vec2i) -> Taps {
    let g = params.geometry;
    let u = (f32(position.x) + 0.5) / f32(params.frame.x);
    let v = (f32(position.y) + 0.5) / f32(params.frame.y);
    let placed = place_and_gain(g, u, v);
    let k = f32(data[g + 29u]);
    let size = vec2i(i32(data[g + 30u]), i32(data[g + 31u]));
    // Far outside, every tap is the edge's: clamping first keeps the conversions in range.
    let sx = clamp(placed.x * real(g + 26u) / k - 0.5, -4.0, f32(size.x + 3));
    let sy = clamp(placed.y * real(g + 27u) / k - 0.5, -4.0, f32(size.y + 3));
    let x0 = floor(sx);
    let y0 = floor(sy);
    let ix = i32(x0);
    let iy = i32(y0);
    var t: Taps;
    t.location = vec2f(sx, sy);
    t.wx = catmull_rom_weights(sx - x0);
    t.wy = catmull_rom_weights(sy - y0);
    for (var i = 0; i < 4; i++) {
        t.columns[i] = clamp(ix - 1 + i, 0, size.x - 1) - params.block_origin.x;
        t.rows[i] = clamp(iy - 1 + i, 0, size.y - 1) - params.block_origin.y;
    }
    t.gain = placed.z;
    return t;
}

// The developed image resampled at the taps.
fn resample(t: Taps) -> vec3f {
    var sum = vec3f(0.0);
    for (var j = 0; j < 4; j++) {
        var across = vec3f(0.0);
        for (var i = 0; i < 4; i++) {
            across += t.wx[i] * textureLoad(input, vec2i(t.columns[i], t.rows[j]), 0).rgb;
        }
        sum += t.wy[j] * across;
    }
    return sum * t.gain;
}

// A frame area's developed image resampled at the same taps.
fn resample_area(t: Taps, layer: i32) -> vec3f {
    var sum = vec3f(0.0);
    for (var j = 0; j < 4; j++) {
        var across = vec3f(0.0);
        for (var i = 0; i < 4; i++) {
            across += t.wx[i] * textureLoad(areas, vec2i(t.columns[i], t.rows[j]), layer, 0).rgb;
        }
        sum += t.wy[j] * across;
    }
    return sum * t.gain;
}

// Second differences widen the existing four taps without biasing their centroid.
fn wider(w: vec4f, t: f32, amount: f32) -> vec4f {
    return w + amount * vec4f(1.0 - t, 3.0 * t - 2.0, 1.0 - 3.0 * t, t);
}

struct PreviewSamples {
    color: vec3f,
    original: vec3f,
}

fn preview(t: Taps) -> PreviewSamples {
    let g = params.geometry;
    // The preview terms follow the lens vignette coefficients.
    let at = g + 34u + data[g + 32u];
    let radius = vec2f(real(at), real(at + 1u));
    let knee = real(at + 2u);
    let amount = max(radius.x, radius.y) - 1.0;
    let phase = fract(t.location);
    let variance = (radius * radius - vec2f(1.0)) / 32.0;
    let wx = wider(t.wx, phase.x, variance.x);
    let wy = wider(t.wy, phase.y, variance.y);
    var linear = vec3f(0.0);
    var transformed = vec3f(0.0);
    var original = vec3f(0.0);
    for (var j = 0; j < 4; j++) {
        var row = vec3f(0.0);
        for (var i = 0; i < 4; i++) {
            let tap = textureLoad(input, vec2i(t.columns[i], t.rows[j]), 0).rgb;
            let w = wx[i] * wy[j];
            linear += tap * w;
            let z = max(tap, vec3f(0.0));
            transformed += z * (z / (z + knee)) * w;
            row += t.wx[i] * tap;
        }
        original += t.wy[j] * row;
    }
    let other = max(vec3f(0.0), transformed);
    let raised = 0.5 * (other + sqrt(other * (other + 4.0 * knee)));
    let color = linear + amount * max(vec3f(0.0), raised - max(linear, vec3f(0.0)));
    let level = max(0.0, max(luminance(color), luminance(original)));
    let fade = smoothstep(0.5 * knee, 4.0 * knee, level);
    return PreviewSamples(mix(color, original, fade) * t.gain, original * t.gain);
}

// MARK: Masks

// Mask `mask`'s weight at frame position `position`.
fn mask_weight(mask: u32, position: vec2i) -> f32 {
    let value = textureLoad(masks, position - params.mask_origin, i32(mask / 4u), 0);
    return value[mask % 4u];
}

// A fine field (worked out from the segment's input) at frame position `position`.
fn fine_at(field: texture_2d<f32>, position: vec2i) -> vec4f {
    return textureLoad(field, position - params.input_origin, 0);
}

// MARK: Operations

// [gain, count, response, (mask, r, g, b)…]
fn exposure(p: vec3f, o: u32, position: vec2i) -> vec3f {
    var gains = vec3f(real(o));
    let count = data[o + 1u];
    for (var l = 0u; l < count; l++) {
        let at = o + 3u + 4u * l;
        let w = mask_weight(data[at], position);
        if (w > 0.0) {
            gains *= pow(vec3f(real(at + 1u), real(at + 2u), real(at + 3u)), vec3f(w));
        }
    }
    return rendered_exposure(p, data[o + 2u]) * gains;
}

fn camera_entry(i: u32) -> vec3f {
    return vec3f(real(i), real(i + 1u), real(i + 2u));
}
fn camera_row(t: u32, i: u32, f: f32) -> vec3f {
    let first = t + 4u + 3u * i;
    return mix(camera_entry(first), camera_entry(first + 3u), f);
}
fn camera_map(x: vec3f, t: u32) -> vec3f {
    let nh = data[t];
    let ns = data[t + 1u];
    let nv = data[t + 2u];
    let encoded = data[t + 3u] != 0u;
    let hsv = fitted_hsv(x);
    var value = hsv.z;
    if (encoded) { value = srgb_encode(value); }
    let h = hsv.x * f32(nh) / 360.0;
    let s = clamp(hsv.y, 0.0, 1.0) * f32(ns - 1u);
    let v = clamp(value, 0.0, 1.0) * f32(nv - 1u);
    let i = min(u32(h), nh - 1u);
    let j = min(u32(s), ns - 2u);
    var k = 0u;
    if (nv > 1u) { k = min(u32(v), nv - 2u); }
    let a = (k * nh + i) * ns + j;
    let b = (k * nh + (i + 1u) % nh) * ns + j;
    let u = h - f32(i);
    let f = s - f32(j);
    var coeff = mix(camera_row(t, a, f), camera_row(t, b, f), u);
    if (nv > 1u) {
        let n = nh * ns;
        let upper = mix(camera_row(t, a + n, f), camera_row(t, b + n, f), u);
        coeff = mix(coeff, upper, v - f32(k));
    }
    var out = clamp(value * coeff.z, 0.0, 1.0);
    if (encoded) { out = srgb_decode(out); }
    return fitted_rgb(hsv.x + coeff.x, clamp(hsv.y * coeff.y, 0.0, 1.0), out);
}
fn camera_peak(x: vec3f) -> f32 { return max(1.0, max(x.r, max(x.g, x.b))); }

// RenderPlan.Profile's optional camera response. Its first map acts on
// unexposed camera light. The next two share the exposed pixel's headroom.
fn camera_scene(p: vec3f, o: u32) -> vec3f {
    let light = max(vec3f(0.0), p);
    let scale = max(1e-12, max(real(o + 3u), max(light.r, max(light.g, light.b))));
    let x = camera_map(light / scale, data[o]) * scale;
    let m = camera_peak(x);
    let y = camera_map(x / m, data[o + 1u]);
    return m * camera_map(y, data[o + 2u]);
}

fn camera_finish(p: vec3f, o: u32) -> vec3f {
    let x = camera_map(clamp(p, vec3f(0.0), vec3f(1.0)), data[o]);
    let e = vec3f(srgb_encode(x.r), srgb_encode(x.g), srgb_encode(x.b));
    let c = rgb_tone(e, data[o + 1u]);
    return vec3f(srgb_decode(c.r), srgb_decode(c.g), srgb_decode(c.b));
}

// [map count, shadow tint, black floor weight, camera response, map offsets…]
fn profile(p: vec3f, o: u32) -> vec3f {
    var c = p - real(o + 2u) * min(p, vec3f(0.0));
    let count = data[o];
    if (data[o + 3u] != NONE) { c = camera_scene(c, data[o + 3u]); }
    for (var m = 0u; m < count; m++) { c = hue_sat_map(c, data[o + 4u + m]); }
    let tint = real(o + 1u);
    if (tint != 0.0) {
        let w = 1.0 - smooth01(0.0, 0.18, luminance(c));
        c.g *= 1.0 - 0.15 * tint * w;
    }
    return c;
}

// [highlights, shadows, clarity, texture, dehaze, fields, count, shadow protection,
// shadow exposure EV, (mask, five amounts)…]. 1 clarity (coarse1), 2 texture's blur
// (fine0), 4 guided veil (coarse2) and airlight (fine1[2]), 8 highlights and shadows (fine1[0]).
// 16 adjusts global Bayer shadow lift using the frame's spread of light (fine1[1]).
// 64 scales positive global Dehaze by the frame's 90th percentile (fine1[0]).
fn adaptive_tone(p: vec3f, o: u32, position: vec2i, light: ptr<function, f32>, white_shift: ptr<function, f32>) -> vec3f {
    var local = array<f32, 5>(0.0, 0.0, 0.0, 0.0, 0.0);
    let count = data[o + 6u];
    for (var l = 0u; l < count; l++) {
        let at = o + 9u + 6u * l;
        let w = mask_weight(data[at], position);
        for (var k = 0u; k < 5u; k++) { local[k] += w * real(at + 1u + k); }
    }
    let highlights = local[0] + real(o);
    let shadows = local[1] + real(o + 1u);
    let clarity = local[2] + real(o + 2u);
    let texture = local[3] + real(o + 3u);
    let fields = data[o + 5u];
    var global_dehaze = real(o + 4u);
    if ((fields & 64u) != 0u && global_dehaze > 0.0) {
        // RenderPlan.AdaptiveTone.globalDehaze: brighter frames take more.
        let p90 = (textureLoad(fine1, vec2i(0), 0).x - MIDDLE) / 0.75 + MIDDLE + 1.5;
        let strength = clamp(exp(0.0142 + 0.0882 * (p90 + 1.3061) / 1.7384), 0.25, 1.5);
        global_dehaze = min(1.1, global_dehaze * strength);
    }
    let dehaze = local[4] + global_dehaze;
    let l = log_luminance(p);
    var delta = 0.0;
    // Only the percentile controls (8) and softening (32) need the guided base.
    if ((fields & 40u) != 0u) {
        let ab = field_at(coarse0, position, params.frame);
        let base = ab.x * l + ab.y;
        if ((fields & 8u) != 0u) {
            let mid = textureLoad(fine1, vec2i(0), 0);
            let settings = vec4f(real(o + 8u), real(o), real(o + 1u), real(o + 7u));
            var spread = -1.0;
            if ((fields & 16u) != 0u) { spread = textureLoad(fine1, vec2i(1, 0), 0).x; }
            var fitted = vec4f(0.0);
            let use_curve = textureDimensions(fine1).x > 3u && settings.z > 0.0;
            if (use_curve) {
                let u = clamp((base + 20.0) * 8.0, 0.0, 255.0);
                let i = min(254, i32(u));
                let a = textureLoad(fine1, vec2i(3 + i, 0), 0);
                let b = textureLoad(fine1, vec2i(4 + i, 0), 0);
                fitted = mix(a, b, u - f32(i));
            }
            // Raised Whites' stretch follows the frame's white after this gain (`raised_whites`): with
            // negative Highlights, the global change at the white measured before it (levels texel 13).
            if (settings.y < 0.0) {
                let white = textureLoad(levels, vec2i(13, 0), 0).x;
                var at_white = 0.0;
                if (use_curve) {
                    let u = clamp((white + 20.0) * 8.0, 0.0, 255.0);
                    let i = min(254, i32(u));
                    at_white = mix(textureLoad(fine1, vec2i(3 + i, 0), 0), textureLoad(fine1, vec2i(4 + i, 0), 0), u - f32(i)).x;
                } else {
                    let stock = tone_gain(mid, spread, white, settings, settings.y, settings.z);
                    at_white = stock.x + stock.y * shadow_detail(mid, spread, white, white);
                }
                *white_shift = min(0.0, at_white);
            }
            if (use_curve && local[0] == 0.0 && local[1] == 0.0) {
                delta = fitted.x;
                if (fitted.z > 0.0) {
                    let actual = shadow_detail(mid, spread, base, shadow_peak(p));
                    delta += fitted.z * (actual - shadow_detail(mid, spread, base, base));
                }
            } else {
                let stock = tone_gain(mid, spread, base, settings, highlights, shadows);
                delta = stock.x;
                if (stock.y > 0.0) {
                    delta += stock.y * shadow_detail(mid, spread, base, shadow_peak(p));
                }
                if (use_curve) {
                    let lift = clamp(shadows / settings.z, 0.0, 1.0);
                    delta += fitted.y * lift;
                    if (settings.y > 0.0) {
                        delta += fitted.w * clamp(highlights / settings.y, 0.0, lift);
                    }
                }
            }
        }
        if (clarity < 0.0) {
            let blurred = field_at(coarse1, position, params.frame).x;
            delta += 0.6 * clarity * (l - blurred) * (1.0 - smooth01(1.5, 4.0, abs(base - MIDDLE)));
        }
    }
    if (clarity > 0.0) {
        let guide = field_at(coarse1, position, params.frame);
        let d = l - guide.z;
        let fine = d * exp((-1.0 / 4.5) * d * d);
        delta += clarity * (guide.y + 1.0028 * fine) + max(0.0, clarity - 0.08) * guide.w;
    }
    if ((fields & 2u) != 0u) {
        delta += 0.5 * texture * (l - fine_at(fine0, position).x);
    }
    let gain = exp2(delta);
    *light = gain;
    var c = p * gain;
    if ((fields & 4u) != 0u && dehaze != 0.0) {
        let ab = field_at(coarse2, position, params.frame);
        let d = ab.x * max(luminance(p), 9.5367431640625e-7) + ab.y;
        // Fetch the frame's airlight before lanes with no veil leave.
        // A divergent load here gave unstable colours on Radeon via D3D12.
        let light = textureLoad(fine1, vec2i(2, 0), 0);
        if (d <= 0.0) { return c; }
        let air = light.rgb;
        let white = max(1e-6, dot(air, vec3f(1.0 / 3.0)));
        let a = min(select(1.0, 1.10, dehaze > 0.0), abs(dehaze));
        // The veil and air were measured before the tone gain. Removing that
        // veil from a darkened highlight instead can turn a lamp black.
        let input_rgb = max(select(c, p, dehaze > 0.0), vec3f(0.0));
        if (dehaze > 0.0) {
            let peak = max(input_rgb.r, max(input_rgb.g, input_rgb.b));
            let least = min(input_rgb.r, min(input_rgb.g, input_rgb.b));
            let tint = vec3f(white) + (air - vec3f(white)) * light.w;
            let ambient = mix(tint / white, mix(tint, vec3f(peak), 0.208), smoothstep(0.207, 0.490, peak));
            let mean_air = max(1e-6, dot(ambient, vec3f(1.0 / 3.0)));
            // A strongly guided veil can be thicker in light, neutral areas.
            // Do not increase it where it would remove the entire signal.
            let coverage = d / max(peak, 1e-6);
            let agreement = smoothstep(0.62, 0.85, ab.x) * (1.0 - smoothstep(0.85, 1.0, coverage));
            // Even at the 1.10 local maximum, 1.10 * 0.90 < 1. Leave
            // positive transmission and a positive strongest channel.
            let strongest = max(ambient.r, max(ambient.g, ambient.b));
            let limit = 0.90 * peak / max(max(peak, 1e-6), strongest);
            let fog = min(limit, (0.857 + 0.143 * agreement * smoothstep(0.05, 0.20, least)) * d / mean_air);
            let clear = input_rgb + (input_rgb - ambient) * (a * fog / (1.0 - fog));
            let top = max(clear.r, max(clear.g, clear.b));
            let bottom = min(clear.r, min(clear.g, clear.b));
            let floor_value = 0.392 * (least / max(peak, 1e-9)) * top;
            let scale = clamp((top - floor_value) / max(top - bottom, 1e-9), 0.0, 1.0);
            c = max(vec3f(0.0), vec3f(top) - (vec3f(top) - clear) * scale) * gain;
        } else {
            let hazy = mix(air, input_rgb, exp(-4.75 * d / white));
            let eps = vec3f(1e-6);
            c = exp2(mix(log2(max(input_rgb, eps)), log2(max(hazy, eps)), a));
        }
    }
    return c;
}

// One fitted row of FittedModel.toneLevel for `slider` (0 Blacks, 1 Whites, 2 Contrast) at encoded
// luminance `e`: row `r` (0 to 3, at −100, −50, 50 and 100) of the levels `model`
// (`RenderProgram.levelsModel`), with its terms for the picture's levels (`levels_finish`); `e`
// itself for none (the slider's own value, 0).
fn tone_level_row(e: f32, slider: u32, r: u32, model: u32) -> f32 {
    if (r == NONE) { return e; }
    let row = data[model + 4u + 4u * slider + r];
    let terms = textureLoad(levels, vec2i(i32(1u + 4u * slider + r), 0), 0).xy;
    if (slider == 2u) {
        // A turn about the pivot.
        let knots = data[model + 3u];
        return e + interp(knots + 1u, row, data[knots], clamp(e - terms.x, -1.0, 1.0));
    }
    // A curve placed between the picture's black and white levels, carried on straight past them.
    let knots = data[model];
    let black = terms.x;
    let white = terms.y;
    let u = clamp((e - black) / max(white - black, 0.05), -1.0, 2.0);
    var y = interp(knots + 1u, row, data[knots], clamp(u, 0.0, 1.0));
    if (u > 1.0) { y += (u - 1.0) * (real(row + 16u) - real(row + 15u)) * 16.0; }
    if (u < 0.0) { y += u * (real(row + 1u) - real(row)) * 16.0; }
    return clamp(y, -0.1, 1.1);
}

// Each slider stores a blend weight and two fitted rows after the model offset.
// Two missing rows mean that the slider is at zero.
fn level_active(setting: u32, slider: u32) -> bool {
    let at = setting + 1u + 3u * slider;
    return data[at + 1u] != NONE || data[at + 2u] != NONE;
}

fn level_adjust(e: f32, s: u32, setting: u32) -> f32 {
    let at = setting + 1u + 3u * s;
    let rows = vec2u(data[at + 1u], data[at + 2u]);
    if (rows.x == NONE && rows.y == NONE) { return e; }
    let w = real(at);
    var ends = vec2f(0.0);
    for (var r = 0u; r < rolled(2u); r++) { ends[r] = tone_level_row(e, s, rows[r], data[setting]); }
    return clamp((1.0 - w) * ends.x + w * ends.y, 0.0, 1.0);
}

fn lower_black(v: f32, setting: u32) -> f32 {
    return srgb_decode(level_adjust(srgb_encode(max(0.0, v)), 0u, setting));
}

// A loop's length the compiler cannot see, so it keeps the loop: the PowerVR compiler on the Pixel
// 10 Pro loses the device when the tone curve's parts (tone_display, the levels' rows) are written
// out once per call, but compiles them called from a loop.
fn rolled(n: u32) -> u32 {
    return min(n, arrayLength(&data));
}

// ReferenceRenderer.whiteMap: a colour whose largest channel passes 1 moves towards the grey of
// its luminance `y` (at most 1) until that channel is 1.
fn white_map(p: vec3f, y: f32) -> vec3f {
    let high = max(p.r, max(p.g, p.b));
    if (high <= 1.0) { return p; }
    let grey = min(y, 1.0);
    let s = clamp((1.0 - grey) / (high - grey), 0.0, 1.0);
    return vec3f(grey) + (p - vec3f(grey)) * s;
}

// ReferenceRenderer.toneLevels. RenderProgram.levels packs the lower row
// of Blacks at setting + 2. Only negative amounts have row 0 or 1 there.
fn tone_levels(c: vec3f, setting: u32) -> vec3f {
    var p = c;
    let lower = data[setting + 2u] < 2u;
    if (lower) {
        var lowered = p;
        for (var i = 0u; i < rolled(3u); i++) { lowered[i] = lower_black(p[i], setting); }
        p = lowered;
    }
    let lift = !lower && level_active(setting, 0u);
    if (lift || level_active(setting, 1u)) {
        let y = max(0.0, luminance(p));
        var e = srgb_encode(y);
        if (lift) { e = level_adjust(e, 0u, setting); }
        let toned = srgb_decode(level_adjust(e, 1u, setting));
        if (toned > y && y < 0.01) {
            // Same neutral pedestal as ReferenceRenderer.toneLevels. A blue
            // primary alone has almost zero ProPhoto Y, even at full strength.
            let pedestal = 0.0005 * (1.0 - smoothstep(0.0, 0.01, y));
            p += (p + pedestal) * ((toned - y) / (y + pedestal));
        } else if (y > 0.0) {
            p *= toned / y;
        } else {
            p = vec3f(0.0);
        }
        // Raised Whites (its upper row is 2 or 3, at 50 or 100): ReferenceRenderer.whiteMap.
        let raised = data[setting + 6u];
        if (raised == 2u || raised == 3u) { p = white_map(p, toned); }
    }
    if (!level_active(setting, 2u)) { return p; }
    let low = min(p.r, min(p.g, p.b));
    let high = max(p.r, max(p.g, p.b));
    let span = vec2f(low, high);
    var ends = vec2f(0.0);
    for (var i = 0u; i < rolled(2u); i++) { ends[i] = srgb_decode(level_adjust(srgb_encode(max(0.0, span[i])), 2u, setting)); }
    let a = ends.x;
    let b = ends.y;
    if (high == low) { return vec3f(a); }
    return vec3f(a) + (p - vec3f(low)) / (high - low) * (b - a);
}

// Local adjustments' Temperature and Tint at `b` ([to scene table, to display table, count, (mask,
// red, green and blue gains)…]), each blended in by its mask in turn: the picture back to scene
// light through the first table (hue-preserving), the gains, then to display light through the
// second.
fn tone_balance(p: vec3f, b: u32, position: vec2i) -> vec3f {
    var c = p;
    let count = data[b + 2u];
    for (var l = 0u; l < count; l++) {
        let at = b + 3u + 4u * l;
        let w = mask_weight(data[at], position);
        if (w > 0.0) {
            let gains = vec3f(real(at + 1u), real(at + 2u), real(at + 3u));
            let scene = max(vec3f(0.0), rgb_tone(c, data[b]) * gains);
            let adjusted = rgb_tone(scene, data[b + 1u]);
            c += (adjusted - c) * w;
        }
    }
    return c;
}

// RenderPlan.Toe: an L* offset on the darkest tones, scaled by the picture's 1st percentile
// (`levels` texel 0). [mode (1 display light, 2 encoded), alpha, beta, weight, fixed or −1].
// The offsets run straight between knots of L* (0, 2, 5, 10, 15, 20, 30, 40, 50, 60, 80, 100), one
// segment at a time: no arrays indexed at run time (the Pixel 10 Pro's PowerVR compiler loses the
// device on them).
fn toe_segment(lightness: f32, x0: f32, x1: f32, a0: f32, a1: f32) -> f32 {
    return a0 + (a1 - a0) * (lightness - x0) / (x1 - x0);
}

fn toe_offset(lightness: f32, encoded: bool) -> f32 {
    if (lightness <= 0.0 || lightness >= 100.0) { return 0.0; }
    if (encoded) {
        if (lightness <= 2.0) { return toe_segment(lightness, 0.0, 2.0, 0.0, -0.14); }
        if (lightness <= 5.0) { return toe_segment(lightness, 2.0, 5.0, -0.14, -0.18); }
        if (lightness <= 10.0) { return toe_segment(lightness, 5.0, 10.0, -0.18, -0.295); }
        if (lightness <= 15.0) { return toe_segment(lightness, 10.0, 15.0, -0.295, -0.321); }
        if (lightness <= 20.0) { return toe_segment(lightness, 15.0, 20.0, -0.321, -0.279); }
        if (lightness <= 30.0) { return toe_segment(lightness, 20.0, 30.0, -0.279, -0.236); }
        if (lightness <= 40.0) { return toe_segment(lightness, 30.0, 40.0, -0.236, -0.186); }
        if (lightness <= 50.0) { return toe_segment(lightness, 40.0, 50.0, -0.186, -0.136); }
        if (lightness <= 60.0) { return toe_segment(lightness, 50.0, 60.0, -0.136, -0.08); }
        if (lightness <= 80.0) { return toe_segment(lightness, 60.0, 80.0, -0.08, -0.031); }
        return toe_segment(lightness, 80.0, 100.0, -0.031, 0.0);
    }
    if (lightness <= 2.0) { return toe_segment(lightness, 0.0, 2.0, 0.0, -0.278); }
    if (lightness <= 5.0) { return toe_segment(lightness, 2.0, 5.0, -0.278, -0.513); }
    if (lightness <= 10.0) { return toe_segment(lightness, 5.0, 10.0, -0.513, -0.725); }
    if (lightness <= 15.0) { return toe_segment(lightness, 10.0, 15.0, -0.725, -0.787); }
    if (lightness <= 20.0) { return toe_segment(lightness, 15.0, 20.0, -0.787, -0.744); }
    if (lightness <= 30.0) { return toe_segment(lightness, 20.0, 30.0, -0.744, -0.613); }
    if (lightness <= 40.0) { return toe_segment(lightness, 30.0, 40.0, -0.613, -0.457); }
    if (lightness <= 50.0) { return toe_segment(lightness, 40.0, 50.0, -0.457, -0.323); }
    if (lightness <= 60.0) { return toe_segment(lightness, 50.0, 60.0, -0.323, -0.197); }
    if (lightness <= 80.0) { return toe_segment(lightness, 60.0, 80.0, -0.197, -0.024); }
    return toe_segment(lightness, 80.0, 100.0, -0.024, 0.0);
}

fn toe_level(value: f32, amplitude: f32, encoded: bool) -> f32 {
    var y = max(value, 0.0);
    if (encoded) { y = srgb_decode(y); }
    let lightness = select(y * 24389.0 / 27.0, 116.0 * pow(y, 1.0 / 3.0) - 16.0, y > 216.0 / 24389.0);
    let moved = max(0.0, lightness + amplitude * toe_offset(lightness, encoded));
    let out = select(moved * 27.0 / 24389.0, pow((moved + 16.0) / 116.0, 3.0), moved > 8.0);
    if (encoded) { return srgb_encode(out); }
    return out;
}

fn toe(p: vec3f, o: u32) -> vec3f {
    let encoded = data[o] == 2u;
    var amplitude = real(o + 4u);
    if (amplitude < 0.0) {
        let p1 = textureLoad(levels, vec2i(0, 0), 0).x;
        if (p1 <= 0.0) { return p; }
        let q = log2(srgb_decode(p1));
        amplitude = clamp(real(o + 1u) + real(o + 2u) * (q + 8.0), 0.0, 5.0);
    }
    amplitude *= real(o + 3u);
    if (amplitude <= 0.0) { return p; }
    var c = max(p, vec3f(0.0));
    if (encoded) { c = vec3f(srgb_encode(min(c.r, 1.0)), srgb_encode(min(c.g, 1.0)), srgb_encode(min(c.b, 1.0))); }
    let hi = max(c.r, max(c.g, c.b));
    let lo = min(c.r, min(c.g, c.b));
    let top = toe_level(hi, amplitude, encoded);
    let bottom = toe_level(lo, amplitude, encoded);
    var out = vec3f(bottom);
    if (hi > lo) { out = bottom + (top - bottom) * (c - vec3f(lo)) / (hi - lo); }
    if (encoded) { out = vec3f(srgb_decode(out.r), srgb_decode(out.g), srgb_decode(out.b)); }
    return out;
}

// ReferenceRenderer.raisedWhites' gain for `level`, with the frame's white `white` (log2) and the
// stretch term worked out once.
fn raised_gain(level: f32, o: u32, white: f32, stretch: f32) -> f32 {
    return exp2(real(o + 13u) * exp2(real(o + 14u) * min(0.0, log2(max(1e-12, level)) - white)) + stretch);
}

// Scene light through one of raised Whites' gains, then positive Blacks' scene lift.
fn raised_scene(p: vec3f, gain: f32, o: u32) -> vec3f {
    var s = p * gain;
    let lift = real(o + 10u);
    if (lift > 0.0) { s *= 1.0 + lift / (max(0.0, luminance(s)) + real(o + 11u)); }
    return s;
}

// ReferenceRenderer.toneCurve's scene response for raised Whites: half the picture through the
// luminance gain, half each channel from the picture through that channel's own gain.
// The stretch follows the frame's white after negative Highlights: `white` plus `shift` (at most 0,
// from `adaptive_tone`).
fn raised_whites(p: vec3f, o: u32, white: f32, shift: f32, position: vec2i) -> vec3f {
    let stretch = real(o + 15u) * max(0.0, real(o + 16u) - (white + shift + log2(real(o + 7u))));
    let rest = data[o + 17u];
    let own = select(vec3f(1.0), vec3f(raised_gain(p.r, o, white, stretch), raised_gain(p.g, o, white, stretch),
                                       raised_gain(p.b, o, white, stretch)), p > vec3f(0.0));
    // The whole picture, then each channel: one tone_display in a loop (`rolled`).
    var whole = vec3f(0.0);
    var each = vec3f(0.0);
    for (var i = 0u; i < rolled(4u); i++) {
        var gain = 0.0;
        if (i == 0u) { gain = raised_gain(luminance(p), o, white, stretch); } else { gain = own[i - 1u]; }
        let toned = tone_display(raised_scene(p, gain, o), o, rest, position);
        if (i == 0u) { whole = toned; } else { each[i - 1u] = toned[i - 1u]; }
    }
    return 0.5 * whole + 0.5 * each;
}

// ReferenceRenderer.toneDisplay: the curve's output for scene light `scene`, then `global` levels (or NONE).
fn tone_display(scene: vec3f, o: u32, global: u32, position: vec2i) -> vec3f {
    var c = base_tone(scene, data[o], real(o + 4u), real(o + 5u));
    if (data[o + 6u] != NONE) { c = camera_finish(c, data[o + 6u]); }
    if (data[o + 18u] != 0u) { c = toe(c, o + 18u); }
    let balance = data[o + 2u];
    if (balance != NONE) { c = tone_balance(c, balance, position); }
    let count = data[o + 3u];
    for (var l = 0u; l < count; l++) {
        let at = o + 23u + 3u * l;
        let w = mask_weight(data[at], position);
        if (w > 0.0) {
            var adjusted = c;
            let channels = data[at + 1u];
            if (channels != NONE) {
                adjusted = vec3f(table_eval(channels, adjusted.r), table_eval(channels, adjusted.g), table_eval(channels, adjusted.b));
            }
            let toned = data[at + 2u];
            if (toned != NONE) { adjusted = rgb_tone(adjusted, toned); }
            c += (adjusted - c) * w;
        }
    }
    if (global != NONE) { c = tone_levels(c, global); }
    return c;
}

// ReferenceRenderer.toneCurve: [curve table, the photo's Whites, Blacks and Contrast (or NONE),
// local Temperature and Tint (or NONE), count, shoulder, green knee, camera finish, white scale, rate, span, black lift and knee,
// raised Whites' blend, gain, fall, stretch and ceiling, the photo's Blacks and Contrast without Whites (or NONE), the toe's
// mode, alpha, beta, weight and fixed amplitude, (mask, Whites and Blacks table or NONE, Contrast
// table or NONE)…]. After the curve and the camera finish, the toe (`toe`); each local adjustment's Temperature and Tint
// (`tone_balance`); then each one's Whites and Blacks (one table on each channel alike) and then
// its Contrast (hue-preserving), blended in by its mask in turn; then the photo's own Whites,
// Blacks and Contrast, which follow the picture's levels. Raised Whites' scene response, with the
// frame's white from the picture levels (texel 13), goes the same way without Whites and is
// blended in.
fn tone_curve(p: vec3f, o: u32, position: vec2i, white_shift: f32) -> vec3f {
    var scene = p;
    let rate = real(o + 8u);
    let lift = real(o + 10u);
    let blend = real(o + 12u);
    if (rate < 0.0) {
        let y = clamp(luminance(scene) * real(o + 7u), 0.000244140625, 256.0);
        let z = pow(y, 1.133333);
        scene *= exp2(rate * z / (1.0 + z / real(o + 9u)));
    }
    var raised = vec3f(0.0);
    if (blend > 0.0) { raised = raised_whites(scene, o, textureLoad(levels, vec2i(13, 0), 0).x, white_shift, position); }
    if (lift > 0.0) {
        scene *= 1.0 + lift / (max(0.0, luminance(scene)) + real(o + 11u));
    }
    let c = tone_display(scene, o, data[o + 1u], position);
    if (blend <= 0.0) { return c; }
    return (1.0 - blend) * c + blend * raised;
}

// [count, (mask, cube)…]
fn local_cubes(p: vec3f, o: u32, position: vec2i) -> vec3f {
    var c = p;
    let count = data[o];
    for (var l = 0u; l < count; l++) {
        let at = o + 1u + 2u * l;
        let w = mask_weight(data[at], position);
        if (w > 0.0) {
            let adjusted = cube_lookup(data[at + 1u], c);
            c += (adjusted - c) * w;
        }
    }
    return c;
}

// Integral of smoothstep(0, 0.35, x). A low residual takes only the change
// inside the tone range and cannot turn a dim, nonzero input into black.
fn sharpen_toe(x: f32) -> f32 {
    let t = clamp(x / 0.35, 0.0, 1.0);
    return 0.35 * t * t * t * (1.0 - 0.5 * t) + max(x - 0.35, 0.0);
}

// [gain, rolloff, threshold, native weight, smoothing, sharpen count, (mask, amount)…, smooth count, (mask, amount)…].
// fine0 is the local mean of encoded Y and, for an edge mask, of its square.
// fine1 holds the guided filter's A and B of linear Y.
fn detail(p: vec3f, o: u32, position: vec2i) -> vec3f {
    var sharpen = 0.0;
    let sharpens = data[o + 5u];
    for (var l = 0u; l < sharpens; l++) {
        let at = o + 6u + 2u * l;
        sharpen += mask_weight(data[at], position) * real(at + 1u);
    }
    let smooths_at = o + 6u + 2u * sharpens;
    var smoothing = 0.0;
    let smooths = data[smooths_at];
    for (var l = 0u; l < smooths; l++) {
        let at = smooths_at + 1u + 2u * l;
        smoothing += mask_weight(data[at], position) * real(at + 1u);
    }
    let y = luminance(p);
    let e = srgb_encode(max(0.0, y));
    let moments = fine_at(fine0, position).xy;
    let high = e - moments.x;
    let threshold = real(o + 2u);
    var mask = 1.0;
    if (threshold > 0.0) {
        let variance = max(0.0, moments.y - moments.x * moments.x);
        mask = variance / (variance + max(1e-12, threshold * threshold));
    }
    let raw = real(o) * mask * high / (1.0 + real(o + 1u) * abs(high));
    let end = e + 1.5 * raw;
    var native = raw;
    if (min(e, end) < 0.35) {
        native = (sharpen_toe(end) - sharpen_toe(e)) / 1.5;
    }
    let full = native * clamp((1.0 - e) / 0.15, 0.0, 1.0);
    let global_delta = mix(raw, full, real(o + 3u));
    let amount = select(sharpen, 1.5 * sharpen, sharpen > 0.0);
    let delta = global_delta + amount * high;
    let change = srgb_decode(max(0.0, e + delta)) - srgb_decode(e);
    // Keep channel ratios through sharpening. Softening may lift a black pixel.
    var result = p + vec3f(change);
    if (delta * high > 0.0) { result = p * (1.0 + change / max(y, 1e-6)); }
    if (data[o + 4u] != 0u) {
        let ab = fine_at(fine1, position);
        let smoothed = ab.x * y + ab.y;
        result = mix(result, p + vec3f(smoothed - y), min(1.0, smoothing));
    }
    return result;
}

// [lighten, by radius, to scene, to display]: the value at the pixel's radius over the frame
// (1 at the corners), as a share of the way to white or as a change of rendered exposure.
// [2, by squared radius, scene white, x scale, y scale, x weight] before the camera curve.
fn vignette(p: vec3f, o: u32, position: vec2i, light: f32) -> vec3f {
    let u = (f32(position.x) + 0.5) / f32(params.frame.x) - 0.5;
    let v = (f32(position.y) + 0.5) / f32(params.frame.y) - 0.5;
    if (data[o] == 2u) {
        let scale = vec2f(real(o + 3u), real(o + 4u));
        let axis = max(vec2f(0.0), 1.0 - (1.0 - abs(2.0 * vec2f(u, v))) * scale);
        let d = mix(axis.y * axis.y, axis.x * axis.x, real(o + 5u));
        let weight = table_eval(data[o + 1u], d);
        return mix(p, vec3f(real(o + 2u) * light), weight);
    }
    let value = table_eval(data[o + 1u], length(vec2f(2.0 * u, 2.0 * v)) / sqrt(2.0));
    if (data[o] != 0u) { return p + (1.0 - p) * value; }
    if (value == 0.0) { return p; }
    let scene = max(vec3f(0.0), rgb_tone(p, data[o + 2u]) * exp2(value));
    return rgb_tone(scene, data[o + 3u]);
}

// [strength, red, green, blue]; coarse0 is the glow.
fn halation(p: vec3f, o: u32, position: vec2i) -> vec3f {
    let glow = field_at(coarse0, position, params.frame).x;
    let g = min(vec3f(1.0), glow * vec3f(real(o + 1u), real(o + 2u), real(o + 3u)) * real(o));
    return 1.0 - (1.0 - p) * (1.0 - g);
}

// ReferenceRenderer.hash.
fn grain_hash(seed: u32, x: u32, y: u32) -> u32 {
    var h = seed ^ (x * 0x8DA6B343u) ^ (y * 0xD8163841u);
    h ^= h >> 16u;
    h *= 0x7FEB352Du;
    h ^= h >> 15u;
    h *= 0x846CA68Bu;
    h ^= h >> 16u;
    return h;
}

fn grain_node(i: i32, j: i32, seed: u32) -> f32 {
    let ui = bitcast<u32>(i);
    let uj = bitcast<u32>(j);
    var sum = 0.0;
    for (var k = 0u; k < 4u; k++) { sum += f32(grain_hash(seed + k * 0x9E3779B9u, ui, uj)) / 4294967295.0; }
    return (sum - 2.0) * 1.7320508075688772;
}

fn grain_layer(x: f32, y: f32, cell: f32, seed: u32) -> f32 {
    let gx = x / cell;
    let gy = y / cell;
    let fx = floor(gx);
    let fy = floor(gy);
    let ix = i32(fx);
    let iy = i32(fy);
    let tx = gx - fx;
    let ty = gy - fy;
    let sx = tx * tx * (3.0 - 2.0 * tx);
    let sy = ty * ty * (3.0 - 2.0 * ty);
    let top = grain_node(ix, iy, seed) * (1.0 - sx) + grain_node(ix + 1, iy, seed) * sx;
    let bottom = grain_node(ix, iy + 1, seed) * (1.0 - sx) + grain_node(ix + 1, iy + 1, seed) * sx;
    return top * (1.0 - sy) + bottom * sy;
}

// ReferenceRenderer.grainNoise.
fn grain_noise(x: f32, y: f32, cell: f32, roughness: f32, seed: u32) -> f32 {
    let r = clamp(roughness, 0.0, 1.0);
    let coarse = grain_layer(x, y, cell, seed);
    if (!(r > 0.0)) { return coarse; }
    let fine = grain_layer(x, y, max(0.5, cell / 2.0), seed ^ 0xA5A5A5A5u);
    return ((1.0 - r) * coarse + r * fine) / sqrt((1.0 - r) * (1.0 - r) + r * r);
}

// [strength, cell, roughness, seed]
fn grain(p: vec3f, o: u32, position: vec2i) -> vec3f {
    let e = srgb_encode(clamp(luminance(p), 0.0, 1.0));
    let noise = grain_noise(f32(position.x) + 0.5, f32(position.y) + 0.5, real(o + 1u), real(o + 2u), data[o + 3u]);
    let w = 4.0 * e * (1.0 - e);
    let envelope = (1.10 - 0.20 * e) * w / pow(max(0.06, w), 0.83);
    let shift = real(o) * envelope * noise;
    return vec3f(
        srgb_decode(max(0.0, srgb_encode(max(0.0, p.r)) + shift)),
        srgb_decode(max(0.0, srgb_encode(max(0.0, p.g)) + shift)),
        srgb_decode(max(0.0, srgb_encode(max(0.0, p.b)) + shift)));
}

// [matrix (9, row-major)]: ReferenceRenderer.output, including Display P3 mask measurements.
fn output_space(p: vec3f, o: u32) -> vec3f {
    let c = clamp(matrix_at(o) * p, vec3f(0.0), vec3f(1.0));
    return vec3f(srgb_encode(c.r), srgb_encode(c.g), srgb_encode(c.b));
}

@compute @workgroup_size(16, 16)
fn run(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    let position = params.origin + texel;
    var p: vec3f;
    var fourth = 1.0;
    if (params.fetch >= 2u && params.fetch <= 4u) {
        let v = preview(taps(position));
        p = v.color;
        if (params.fetch >= 3u) {
            var meter = v.original;
            for (var i = 0u; i < params.op_count; i++) {
                let at = params.op_start + 2u * i;
                let o = data[at + 1u];
                if (data[at] == OP_EXPOSURE) { meter *= real(o); }
                if (data[at] == OP_PROFILE) { meter = profile(meter, o); }
            }
            fourth = luminance(meter);
        }
        if (params.fetch == 4u) {
            textureStore(output, texel, vec4f(p, fourth));
            return;
        }
    } else if (params.fetch == 1u) {
        let t = taps(position);
        p = resample(t);
        // ReferenceRenderer.pass: each area over the framed picture by its mask, later over earlier.
        if (params.areas != NONE) {
            let count = data[params.areas];
            for (var a = 0u; a < count; a++) {
                let w = mask_weight(data[params.areas + 1u + a], position);
                if (w > 0.0) { p += (resample_area(t, i32(a)) - p) * w; }
            }
        }
    } else {
        let sample = textureLoad(input, position - params.input_origin, 0);
        p = sample.rgb;
        if (params.fetch == 5u) { fourth = sample.w; }
    }
    var light = 1.0;
    var white_shift = 0.0;
    for (var i = 0u; i < params.op_count; i++) {
        let at = params.op_start + 2u * i;
        let o = data[at + 1u];
        switch data[at] {
            case OP_EXPOSURE: { p = exposure(p, o, position); }
            case OP_PROFILE: { p = profile(p, o); }
            case OP_ADAPTIVE_TONE: { p = adaptive_tone(p, o, position, &light, &white_shift); }
            case OP_TONE_CURVE: { p = tone_curve(p, o, position, white_shift); }
            case OP_CUBE: { p = cube_lookup(data[o], p); }
            case OP_LOCAL_CUBES: { p = local_cubes(p, o, position); }
            case OP_DETAIL: { p = detail(p, o, position); }
            case OP_VIGNETTE: { p = vignette(p, o, position, light); }
            case OP_HALATION: { p = halation(p, o, position); }
            case OP_GRAIN: { p = grain(p, o, position); }
            case OP_CANVAS: {
                // Frame coordinates keep coverage identical in a tile and a whole export.
                let uv = (vec2f(position) + vec2f(0.5)) / vec2f(params.frame);
                let xy = place_with(params.geometry, uv.x, uv.y, false, false).xy;
                if (!(all(xy >= vec2f(0.0)) && all(xy <= vec2f(1.0)))) {
                    let size = vec2f(real(params.geometry + 26u), real(params.geometry + 27u));
                    let scale = f32(params.frame.y) / (real(o) * size.y);
                    let distance = min(xy, vec2f(1.0) - xy) * size * scale;
                    let weight = clamp(vec2f(1.0) + distance, vec2f(0.0), vec2f(1.0));
                    let a = weight.x * weight.y;
                    if (a > 0.0) {
                        let c = mix(vec3f(1.0), sqrt(max(p, vec3f(0.0))), a);
                        p = c * c;
                    } else {
                        p = vec3f(1.0);
                    }
                }
            }
            case OP_OUTPUT: { p = output_space(p, o); }
            default: {}
        }
    }
    textureStore(output, texel, vec4f(p, fourth));
}
