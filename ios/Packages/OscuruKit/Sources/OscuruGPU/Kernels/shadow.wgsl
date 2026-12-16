//! include "tone"

struct Parameters {
    settings: vec4f,
    lift: vec4f, // upper taper, shared gain scale, high-gain weight, reserved
    coefficients: array<vec4f, 44>,
}

@group(0) @binding(0) var<uniform> opt: Parameters;
@group(0) @binding(1) var meter: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<rgba32float, write>;

var<workgroup> response: array<f32, 7>;
var<workgroup> shape: array<vec2f, 257>;

fn unit(v: f32, centre: f32, scale: f32) -> f32 {
    return clamp((v - centre) / scale, -1.0, 1.0);
}

fn project(i: u32, key: f32, p90: f32, stats: vec4f, q: f32) -> f32 {
    let c = opt.settings.x;
    let span = max(p90 - key, 0.0);
    let hi = clamp(stats.x, 0.0, 6.0);
    let lo = clamp(stats.y, 0.0, 6.0);
    let d = c - key;
    let scale = max(1.0, span);
    let z = array<f32, 22>(
        1.0, unit(d, 4.0, 3.0), unit(span, 2.0, 2.0), unit(hi, 1.0, 2.0), unit(lo, 1.0, 2.0),
        unit(q - p90, 1.0, 2.0), unit(p90 - c, -1.5, 2.5), unit(stats.z, 0.35, 0.4), unit(c, 0.0, 2.0),
        smoothstep(-1.75, 0.0, q) * smoothstep(0.0, 7.25, q - key), smoothstep(-1.5, 0.5, p90 - c),
        smoothstep(3.2, 5.5, q - key) * smoothstep(4.5, 7.0, d),
        smoothstep(0.4, 2.0, hi), smoothstep(0.6, 2.0, lo), smoothstep(2.0, 6.0, q - key),
        smoothstep(-2.0, 0.5, p90), smoothstep(0.5, 3.0, c - q), smoothstep(3.0, 6.0, d),
        smoothstep(2.0, 4.0, hi) * smoothstep(4.0, 8.0, d),
        smoothstep(0.0, 2.0, lo) * smoothstep(3.0, 6.0, d),
        smoothstep(0.5, 2.0, span) * smoothstep(1.0, 3.0, c - p90),
        smoothstep(-0.2, 0.8, lo - 0.42 * scale * scale));
    var sum = 0.0;
    for (var j = 0u; j < 22u; j++) {
        sum += z[j] * opt.coefficients[2u * j + i / 4u][i % 4u];
    }
    return sum;
}

fn residual(i: u32, mid: vec4f, key: f32, p90: f32, extra: f32, keep: f32) -> f32 {
    let g = f32(i) * 0.125 - 20.0;
    let x = g - key;
    let rise = 0.5 * log(1.0 + exp(clamp(2.0 * (x - 1.32), -20.0, 14.0)));
    let fall = log(1.0 + exp(clamp(1.5 * (0.634 * (p90 - key) - 0.81 - x), -20.0, 30.0))) / 1.5;
    var delta = response[0] + response[1] * smoothstep(mid.x - 2.0, mid.x + 5.0, g);
    delta += response[2] * (1.0 - smoothstep(mid.y - 3.0, mid.y + 0.375, g));
    delta += 0.4 * (response[3] * min(7.0, rise) + response[4] * min(7.0, fall));
    delta += response[5] * smoothstep(-8.0, -3.0, g) + response[6] * smoothstep(-2.0, 0.5, g);
    let residual_gain = delta * smoothstep(0.0, 0.5, opt.settings.z) * keep;
    if (extra < 0.0) {
        let ordinary = 1.5 * (1.0 - smoothstep(mid.y - 3.0, mid.y + 0.375, g));
        return residual_gain + extra * (ordinary + max(0.0, mid.z));
    }
    let white = max(key + 2.5, mid.w + 0.5);
    let scale = clamp((white - g) / (white - key - 0.5), 0.0, 1.0);
    let lift = max(0.0, extra - max(0.0, mid.z)) * (scale + 0.18 * clamp(-x, 0.0, 4.0));
    return residual_gain + lift * smoothstep(-16.0, -12.0, g);
}

fn neutral(i: u32, mid: vec4f, spread: f32, keep: f32) -> vec2f {
    let g = f32(i) * 0.125 - 20.0;
    let stock = tone_gain(mid, spread, g, opt.settings, opt.settings.y, opt.settings.z * keep);
    let toe = shadow_detail(mid, spread, g, g);
    return vec2f(stock.x + stock.y * toe, stock.y);
}

// The shared part is constant across the curve. Keep it separate so local
// adjustments can remove it and the neutral slope constraint is unchanged.
fn shared_gain(mid: vec4f, stats: vec4f, key: f32, p90: f32) -> f32 {
    if (opt.lift.y == 0.0) { return 0.0; }
    let exposure = opt.settings.x;
    let depth = exposure - key;
    let dim = smoothstep(2.5, 5.5, depth);
    let compact = (1.0 - smoothstep(0.0, 0.875, stats.x)) * smoothstep(0.1, 0.3, stats.y - 0.85 * stats.x);
    let flat_part = compact * smoothstep(1.0, 1.5, exposure - p90);
    let broad = dim * (1.0 - smoothstep(0.5, 0.82, stats.z)) * smoothstep(1.5, 2.25, p90 - key) * smoothstep(0.5, 0.8, stats.x);
    let skew = min(0.75, 0.35 * max(0.0, stats.x - stats.y));
    let tail = 0.1875 * clamp(depth - 6.5, 0.0, 4.0);
    let base = 0.022 * dim + max(0.375 * flat_part, broad * (skew + tail));
    let lift = opt.settings.z * (1.0 + 0.55 * opt.settings.z * opt.settings.z);
    let noisy = clamp(mid.z / max(0.001, lift), 0.0, 1.0);
    let under = smoothstep(0.0, 5.0, -exposure);
    let weight = max(noisy, compact * smoothstep(0.0, 1.5, exposure - p90));
    let normal = base + 0.12 * under * (1.0 + weight);
    return opt.lift.y * mix(normal, 0.8125 + 0.375 * under, opt.lift.z);
}

@compute @workgroup_size(256)
fn fit(@builtin(local_invocation_index) lane: u32) {
    let mid = textureLoad(meter, vec2i(0), 0);
    let stats = textureLoad(meter, vec2i(1, 0), 0);
    let p90 = (mid.x - 0.25 * MIDDLE) / 0.75 + 1.5;
    let key = 2.0 * mid.y - MIDDLE;
    if (lane < textureDimensions(meter).x) {
        textureStore(output, vec2u(lane, 0u), textureLoad(meter, vec2u(lane, 0u), 0));
    }
    if (lane < 7u) { response[lane] = project(lane, key, p90, stats, mid.w); }
    workgroupBarrier();
    // Constrain the combined neutral response, allowing a minimum slope
    // of 0.03 stops per stop, even where the two adjustments overlap.
    let g = f32(lane) * 0.125 - 20.0;
    let falloff = opt.lift.x * smoothstep(0.18, 0.32, stats.z) * (1.0 - smoothstep(0.875, 1.5, stats.x))
        * smoothstep(1.25, 2.75, opt.settings.x - p90);
    let keep = 1.0 - falloff * smoothstep(mid.w - 6.5, mid.w - 3.5, g);
    let stock = neutral(lane, mid, stats.x, 1.0);
    var value = stock.x;
    if (keep < 1.0) { value = neutral(lane, mid, stats.x, keep).x; }
    let ramp = 0.97 * g;
    shape[lane] = vec2f(ramp + value + residual(lane, mid, key, p90, stats.w, keep));
    if (lane == 0u) {
        let end = 1.0 - falloff * smoothstep(mid.w - 6.5, mid.w - 3.5, 12.0);
        let last = neutral(256u, mid, stats.x, end);
        shape[256] = vec2f(0.97 * 12.0 + last.x + residual(256u, mid, key, p90, stats.w, end));
    }
    workgroupBarrier();
    if (lane == 0u) {
        for (var i = 1u; i <= 256u; i++) {
            shape[i].x = max(shape[i - 1u].x, shape[i].x);
            shape[256u - i].y = min(shape[257u - i].y, shape[256u - i].y);
        }
    }
    workgroupBarrier();
    let gain = 0.5 * (shape[lane].x + shape[lane].y) - ramp;
    let joint = shared_gain(mid, stats, key, p90);
    textureStore(output, vec2u(3u + lane, 0u), vec4f(gain + joint, gain - stock.x, stock.y, joint));
}
