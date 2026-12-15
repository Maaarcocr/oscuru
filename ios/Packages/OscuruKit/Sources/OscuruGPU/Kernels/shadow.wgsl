//! include "tone"

struct Parameters {
    settings: vec4f,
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

fn project(i: u32, key: f32, p90: f32, stats: vec4f) -> f32 {
    let c = opt.settings.x;
    let q = stats.w;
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

fn residual(i: u32, mid: vec4f, key: f32, p90: f32) -> f32 {
    let g = f32(i) * 0.125 - 20.0;
    let x = g - key;
    let rise = 0.5 * log(1.0 + exp(clamp(2.0 * (x - 1.32), -20.0, 14.0)));
    let fall = log(1.0 + exp(clamp(1.5 * (0.634 * (p90 - key) - 0.81 - x), -20.0, 30.0))) / 1.5;
    var delta = response[0] + response[1] * smoothstep(mid.x - 2.0, mid.x + 5.0, g);
    delta += response[2] * (1.0 - smoothstep(mid.y - 3.0, mid.y + 0.375, g));
    delta += 0.4 * (response[3] * min(7.0, rise) + response[4] * min(7.0, fall));
    delta += response[5] * smoothstep(-8.0, -3.0, g) + response[6] * smoothstep(-2.0, 0.5, g);
    return delta * smoothstep(0.0, 0.5, opt.settings.z);
}

fn neutral(i: u32, mid: vec4f, spread: f32) -> vec2f {
    let g = f32(i) * 0.125 - 20.0;
    let stock = tone_gain(mid, spread, g, opt.settings, opt.settings.y, opt.settings.z);
    let toe = shadow_detail(mid, spread, g, g);
    return vec2f(stock.x + stock.y * toe, stock.y);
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
    if (lane < 7u) { response[lane] = project(lane, key, p90, stats); }
    workgroupBarrier();
    // Constrain the combined neutral response, allowing a minimum slope
    // of 0.03 stops per stop, even where the two adjustments overlap.
    let stock = neutral(lane, mid, stats.x);
    let ramp = 0.97 * (f32(lane) * 0.125 - 20.0);
    shape[lane] = vec2f(ramp + stock.x + residual(lane, mid, key, p90));
    if (lane == 0u) {
        let last = neutral(256u, mid, stats.x);
        shape[256] = vec2f(0.97 * 12.0 + last.x + residual(256u, mid, key, p90));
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
    textureStore(output, vec2u(3u + lane, 0u), vec4f(gain, gain - stock.x, stock.y, 0.0));
}
