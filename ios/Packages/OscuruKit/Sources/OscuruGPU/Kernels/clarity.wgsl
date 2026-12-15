//! include "common"
//! include "color"

// Clarity.detail. Two harmonics share a texture, sine in xy and cosine in zw.
// Guides and the accumulated detail use only x. The last pass packs the
// optional softening blur, positive detail and log luminance for adaptive_tone.
struct Options {
    mode: i32,
    level: i32,
    first: i32,
    reserved: i32,
    omega: vec2f,
    coefficient: vec2f,
}
@group(0) @binding(0) var<uniform> opt: Options;
@group(0) @binding(1) var src: texture_2d<f32>;
@group(0) @binding(2) var low: texture_2d<f32>;
@group(0) @binding(3) var guide: texture_2d<f32>;
@group(0) @binding(4) var previous: texture_2d<f32>;
@group(0) @binding(5) var dst: texture_storage_2d<rgba32float, write>;

fn reflected(p: vec2i, n: vec2i) -> vec2i {
    // At most two samples outside the frame, including one- and two-pixel axes.
    let x = abs(p);
    let folded = max(vec2i(0), min(x, 2 * (n - 1) - x));
    return select(folded, x & vec2i(1), n == vec2i(2));
}

fn weight(j: i32) -> f32 {
    return select(select(1.0, 4.0, abs(j) == 1), 6.0, j == 0);
}

fn reduce(p: vec2i) -> vec4f {
    let n = vec2i(textureDimensions(src));
    var sum = vec4f(0.0);
    for (var y = -2; y <= 2; y++) {
        var row = vec4f(0.0);
        for (var x = -2; x <= 2; x++) {
            row += weight(x) * textureLoad(src, reflected(2 * p + vec2i(x, y), n), 0);
        }
        sum += weight(y) * row;
    }
    return sum / 256.0;
}

fn expand(t: texture_2d<f32>, p: vec2i, n: vec2i) -> vec4f {
    var sum = vec4f(0.0);
    for (var y = -2 + (p.y & 1); y <= 2; y += 2) {
        var row = vec4f(0.0);
        for (var x = -2 + (p.x & 1); x <= 2; x += 2) {
            row += weight(x) * textureLoad(t, reflected(p + vec2i(x, y), n) / 2, 0);
        }
        sum += weight(y) * row;
    }
    return sum / 64.0;
}

fn phase(value: f32) -> vec4f {
    let angle = opt.omega * value;
    return vec4f(sin(angle), cos(angle));
}

@compute @workgroup_size(16, 16)
fn clarity(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    let n = vec2i(textureDimensions(dst));
    if (any(p >= n)) { return; }
    var out = vec4f(0.0);
    switch opt.mode {
    case 0: { out.x = log_luminance(textureLoad(src, p, 0).rgb); }
    case 1: { out = phase(textureLoad(src, p, 0).x); }
    case 2: { out = reduce(p); }
    case 3: {
        let light = textureLoad(guide, p, 0).x;
        let lo = floor(2.0 * light) * 0.5;
        let w = mix(phase(lo), phase(lo + 0.5), 2.0 * (light - lo));
        let band = textureLoad(src, p, 0) - expand(low, p, n);
        let detail = dot(opt.coefficient, band.xy * w.zw - band.zw * w.xy);
        if (opt.first == 1) {
            // The first pair also accounts for the ordinary Laplacian.
            if (opt.level > 0) { out.x = -0.118 * (light - expand(previous, p, n).x); }
        } else {
            out.x = textureLoad(previous, p, 0).x;
        }
        out.x += select(1.1836, 1.0028, opt.level == 0) * detail;
    }
    case 4: { out.x = textureLoad(src, p, 0).x + expand(low, p, n).x; }
    default: {
        out = vec4f(textureLoad(guide, p, 0).x, textureLoad(src, p, 0).x, textureLoad(low, p, 0).x, 0.0);
    }
    }
    textureStore(dst, p, out);
}
