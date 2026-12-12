// Colour helpers, exactly as ReferenceRenderer, FittedModel and ColorPipeline define them
// (`//! include "color"`).

// Linear ProPhoto (D50) luminance.
const PROPHOTO_Y = vec3f(0.2880402, 0.7118741, 0.0000857);

fn luminance(c: vec3f) -> f32 {
    return dot(c, PROPHOTO_Y);
}

// ReferenceRenderer's log₂ luminance, at least 2⁻²⁰.
fn log_luminance(c: vec3f) -> f32 {
    return log2(max(luminance(c), 9.5367431640625e-7));
}

// ColorPipeline.luma: Display P3 luma of encoded values, for masks' tone ranges and edge snapping.
fn luma_p3(c: vec3f) -> f32 {
    return 0.229 * c.r + 0.6917 * c.g + 0.0793 * c.b;
}

// ColorPipeline.smoothstep (WGSL's own is undefined when the edges meet).
fn smooth01(edge0: f32, edge1: f32, x: f32) -> f32 {
    let t = clamp((x - edge0) / (edge1 - edge0), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

// The sRGB (and Display P3) transfer function, extended linearly below 0.
fn srgb_encode(x: f32) -> f32 {
    if (x <= 0.0031308) { return 12.92 * x; }
    return 1.055 * pow(x, 1.0 / 2.4) - 0.055;
}

fn srgb_decode(y: f32) -> f32 {
    if (y <= 0.04045) { return y / 12.92; }
    return pow((y + 0.055) / 1.055, 2.4);
}

// RenderPlan.Encoding: 0 linear, 1 sRGB, 2 gamma 1.8.
fn encode_by(encoding: u32, x: f32) -> f32 {
    switch encoding {
        case 1u: { return srgb_encode(x); }
        case 2u: { return pow(x, 1.0 / 1.8); }
        default: { return x; }
    }
}

fn decode_by(encoding: u32, y: f32) -> f32 {
    switch encoding {
        case 1u: { return srgb_decode(y); }
        case 2u: { return pow(y, 1.8); }
        default: { return y; }
    }
}

// x modulo m with the sign of x, as Swift's truncatingRemainder.
fn fmod_trunc(x: f32, m: f32) -> f32 {
    return x - m * trunc(x / m);
}

// x modulo m with the sign of m, as Python's (FittedModel.mod).
fn fmod_floor(x: f32, m: f32) -> f32 {
    return x - m * floor(x / m);
}

// FittedModel.hsv: hue in degrees, saturation, value (the largest channel, which may be below 0).
fn fitted_hsv(c: vec3f) -> vec3f {
    let high = max(c.r, max(c.g, c.b));
    let low = min(c.r, min(c.g, c.b));
    let chroma = high - low;
    let safe = select(1.0, chroma, chroma > 1e-12);
    var h: f32;
    if (high == c.r) {
        h = fmod_floor((c.g - c.b) / safe, 6.0);
    } else if (high == c.g) {
        h = (c.b - c.r) / safe + 2.0;
    } else {
        h = (c.r - c.g) / safe + 4.0;
    }
    h = h * 60.0;
    if (!(chroma > 1e-12)) { h = 0.0; }
    let s = select(0.0, chroma / max(high, 1e-12), high > 1e-12);
    return vec3f(h, s, high);
}

// FittedModel.rgb.
fn fitted_rgb(hue: f32, s: f32, v: f32) -> vec3f {
    let h = fmod_floor(hue, 360.0) / 60.0;
    let fl = floor(h);
    let i = i32(fmod_floor(fl, 6.0));
    let f = h - fl;
    let p = v * (1.0 - s);
    let q = v * (1.0 - s * f);
    let t = v * (1.0 - s * (1.0 - f));
    switch i {
        case 0: { return vec3f(v, t, p); }
        case 1: { return vec3f(q, v, p); }
        case 2: { return vec3f(p, v, t); }
        case 3: { return vec3f(p, q, v); }
        case 4: { return vec3f(t, p, v); }
        default: { return vec3f(v, p, q); }
    }
}

// ColorPipeline.hue: degrees, for colours with chroma > 0.
fn pipeline_hue(c: vec3f, high: f32, chroma: f32) -> f32 {
    var hue: f32;
    if (high == c.r) {
        hue = fmod_trunc((c.g - c.b) / chroma, 6.0);
    } else if (high == c.g) {
        hue = (c.b - c.r) / chroma + 2.0;
    } else {
        hue = (c.r - c.g) / chroma + 4.0;
    }
    hue = hue * 60.0;
    if (hue < 0.0) { return hue + 360.0; }
    return hue;
}

// The order of three values from largest to smallest, ties to the lower index, as
// ReferenceRenderer sorts channels (rgbTone) and a cube cell's fractions (lookup).
fn channel_order(p: vec3f) -> vec3u {
    var a = 0u;
    var b = 1u;
    var c = 2u;
    // A stable sort of three by value, descending.
    if (p[b] > p[a]) { let t = a; a = b; b = t; }
    if (p[c] > p[b]) {
        let t = b; b = c; c = t;
        if (p[b] > p[a]) { let u = a; a = b; b = u; }
    }
    return vec3u(a, b, c);
}

// Bilinear sample of a field at the centre-aligned position of frame pixel `p` in a frame of
// `frame` pixels (ReferenceMatte.sample at ((x + ½) / W, (y + ½) / H)): edges clamped.
fn field_at(field: texture_2d<f32>, p: vec2i, frame: vec2i) -> vec4f {
    let size = vec2i(textureDimensions(field));
    let u = (f32(p.x) + 0.5) / f32(frame.x);
    let v = (f32(p.y) + 0.5) / f32(frame.y);
    let x = clamp(u * f32(size.x) - 0.5, 0.0, f32(size.x - 1));
    let y = clamp(v * f32(size.y) - 0.5, 0.0, f32(size.y - 1));
    let x0 = i32(x);
    let y0 = i32(y);
    let x1 = min(x0 + 1, size.x - 1);
    let y1 = min(y0 + 1, size.y - 1);
    let fx = x - f32(x0);
    let fy = y - f32(y0);
    let top = textureLoad(field, vec2i(x0, y0), 0) * (1.0 - fx) + textureLoad(field, vec2i(x1, y0), 0) * fx;
    let bottom = textureLoad(field, vec2i(x0, y1), 0) * (1.0 - fx) + textureLoad(field, vec2i(x1, y1), 0) * fx;
    return top * (1.0 - fy) + bottom * fy;
}
