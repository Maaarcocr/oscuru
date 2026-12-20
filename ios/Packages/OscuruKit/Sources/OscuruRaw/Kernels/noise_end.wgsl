// Noise reduction, last: the coarse levels' correction added, and back to red, green and blue from
// the denoised luminance and colour differences (`main`), or at a working scale each block's mean
// as the reduction leaves it (`spread`), which each of the block's pixels takes.

//! raw "raw"
//! raw "noise_params"

// The luminance: the last luminance state (its level plus the details kept) when the luminance was
// reduced (flags bit 0), else the start (its first channel).
@group(0) @binding(1) var luma: texture_2d<f32>;
@group(0) @binding(2) var colours: texture_2d<f32>;
// What the coarse levels take away from the whole picture, at a quarter of its size
// (NoiseReduction.Correction: Y, R − G, B − G), when there is one (flags bit 1).
@group(0) @binding(3) var correction: texture_2d<f32>;
@group(0) @binding(4) var output: texture_storage_2d<rgba32float, write>;
// Original luminance and differences at this scale.
@group(0) @binding(5) var start: texture_2d<f32>;
// The colour differences' kept details, beside their last levels in `colours` (bit 2).
@group(0) @binding(6) var colour_sums: texture_2d<f32>;

// NoiseReductionPicture.catmullRom: where block i of the whole picture at working scale w (its
// pixel i at w = 1) falls among the correction's blocks, in their units. In the active area's
// pixels from the first block's start, block i's centre is w i + (w − 1) / 2, and the correction's
// block k's is 4k + 1.5.
fn place(i: i32) -> f32 {
    let w = params.blocks.x;
    return (f32(w * i) + f32(w - 1) / 2.0 - 1.5) / 4.0;
}

// Catmull–Rom's weights for the four blocks around u.
fn catmull_rom(u: f32) -> vec4f {
    let t = u - floor(u);
    let t2 = t * t;
    let t3 = t2 * t;
    return vec4f((-t3 + 2.0 * t2 - t) / 2.0, (3.0 * t3 - 5.0 * t2 + 2.0) / 2.0, (-3.0 * t3 + 4.0 * t2 + t) / 2.0, (t3 - t2) / 2.0);
}

fn corrected(q: vec2i) -> vec3f {
    let size = vec2i(textureDimensions(correction));
    let u = vec2f(place(q.x), place(q.y));
    let first = vec2i(floor(u)) - 1;
    let wx = catmull_rom(u.x);
    let wy = catmull_rom(u.y);
    var sum = vec3f(0.0);
    for (var a = 0; a < 4; a++) {
        let y = clamp(first.y + a, 0, size.y - 1);
        var row = vec3f(0.0);
        for (var b = 0; b < 4; b++) {
            row += wx[b] * textureLoad(correction, vec2i(clamp(first.x + b, 0, size.x - 1), y), 0).xyz;
        }
        sum += wy[a] * row;
    }
    return sum;
}

// NoiseReductionPicture.smoothBayerEdges. Count only real taps and back
// off when the difference exceeds two deviations of sensor noise.
fn edge_chroma(p: vec2i, y: f32, differences: vec2f, amount: f32) -> vec2f {
    var total = vec3f(0.0);
    for (var v = max(0, p.y - 2); v <= min(params.size.y - 1, p.y + 2); v++) {
        for (var u = max(0, p.x - 2); u <= min(params.size.x - 1, p.x + 2); u++) {
            let q = vec2i(u, v);
            let w = b3(u - p.x + 2) * b3(v - p.y + 2);
            total += vec3f(textureLoad(colours, q, 0).xy + textureLoad(colour_sums, q, 0).xy, 1.0) * w;
        }
    }
    let delta = total.xy / total.z - differences;
    let s = variance(vec3f(y, differences));
    let noise = max(vec2f(1e-14), s.rb + vec2f(s.g));
    let energy = dot(delta * delta / noise, vec2f(0.5));
    return differences + delta * (amount * (4.0 / (4.0 + energy)));
}

// The denoised luminance and colour differences of the work area's pixel (or block) p, the coarse
// levels' correction added.
fn reduced(p: vec2i) -> vec3f {
    let l = textureLoad(luma, p, 0);
    var y = select(l.x, l.x + l.y, (params.flags & 1) != 0);
    // The colour differences' last levels and their kept details, or the start's differences.
    let c = textureLoad(colours, p, 0);
    var differences = c.yz;
    if ((params.flags & 4) != 0) { differences = c.xy + textureLoad(colour_sums, p, 0).xy; }
    let rim = min(p, params.size - 1 - p);
    let edge = min(rim.x, rim.y);
    if (params.b.x > 0.0 && edge < 2) {
        differences = edge_chroma(p, y, differences, params.b.x * select(0.5, 1.0, edge == 0));
    }
    // NoiseReductionPicture.coupleDetail, before adding the coarse correction.
    if (params.amount > 0.0) {
        let base = max(l.x, 0.0);
        let d = l.y;
        let s = variance(vec3f(base, differences));
        let v = max((s.x + 4.0 * s.y + s.z) / 16.0, 1e-14);
        differences *= 1.0 + 0.4 * (1.0 + params.a.x) * params.amount * (d * base / (base * base + v + d * d));
        let signal = base * base / (base * base + 16.0 * v);
        y -= d * min(0.25, params.amount) * signal * (v / (v + d * d));
    }
    if ((params.flags & 2) != 0) {
        let d = corrected(params.origin + p);
        y += d.x;
        differences += d.yz;
    }
    // NoiseReductionPicture.removeBlueDetail. With colour reduction alone,
    // the luma texture is the start, already loaded above.
    if (params.a.w > 0.0) {
        var blue = l.z;
        if ((params.flags & 1) != 0) { blue = textureLoad(start, p, 0).z; }
        y -= params.a.w * (blue - differences.y);
    }
    // NoiseReductionPicture.applyShadowResponse. Green stays unchanged
    // before the common gain because Y carries a quarter of each loss.
    let weight = params.a.y + params.a.z;
    if (weight > 0.0) {
        let signal = max(y, 0.0);
        let v = params.scale.xyz * signal + params.offset.xyz;
        let green = y - 0.25 * (differences.x + differences.y);
        let channels = clamp(vec2f(green) + differences, vec2f(0.0), vec2f(signal));
        let extra = params.a.z * max(vec2f(0.0), v.rb - vec2f(2.0 * v.g)) + vec2f(0.0, params.a.y * max(0.0, v.b - v.r));
        let loss = 0.4 * channels * extra / max(vec2f(signal * signal) + 3.5 * v.rb, vec2f(1e-14));
        let gain = 1.0 - weight * 0.28 * v.g / max(signal * signal + 1.4 * v.g, 1e-14);
        differences = (differences - loss) * gain;
        y = (y - 0.25 * (loss.x + loss.y)) * gain;
    }
    return vec3f(y, differences);
}

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let r = reduced(p);
    let g = r.x - (r.y + r.z) / 4.0;
    textureStore(output, p, vec4f(r.y + g, g, r.z + g, 0.0));
}

// At a working scale, what the reduction changes in each block, which every pixel of the block
// receives (finish.wgsl adds it to the pixels as it reads them): one texel a block, so the coarse
// correction's 4 × 4 interpolation is evaluated once and no picture of every pixel is written.
@compute @workgroup_size(16, 16)
fn spread(@builtin(global_invocation_id) id: vec3u) {
    let b = vec2i(id.xy);
    if (any(b >= params.size)) { return; }
    let d = reduced(b);
    let g = d.x - (d.y + d.z) / 4.0;
    textureStore(output, b, vec4f(d.y + g, g, d.z + g, 0.0));
}
