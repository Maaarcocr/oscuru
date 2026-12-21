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

//! raw "noise_coarse"

// At scale 1 (`main`) the correction's blocks a workgroup's pixels read, loaded once into
// workgroup memory: 16 pixels span 4 of its blocks, and Catmull–Rom reads one more before and two
// after, with the shifts below (an eighth of a block at most) one more at either end at most.
const correction_side = 8;
var<workgroup> correction_tile: array<vec4f, 64>;

// The correction at place u among its blocks from the tile whose first block is `first`: the same
// sums as coarse_from (the tile holds each block clamped to the correction as it reads them).
fn correction_from(u: vec2f, first: vec2i) -> vec3f {
    let at = vec2i(floor(u)) - 1 - first;
    let wx = catmull_rom(u.x);
    let wy = catmull_rom(u.y);
    var sum = vec3f(0.0);
    for (var a = 0; a < 4; a++) {
        var row = vec3f(0.0);
        for (var b = 0; b < 4; b++) {
            row += wx[b] * correction_tile[(at.y + a) * correction_side + at.x + b].xyz;
        }
        sum += wy[a] * row;
    }
    return sum;
}

// A Bayer picture whose colour was reduced inside its demosaic reads the correction's R − G and
// B − G where its cells' red and blue photosites are from the cells' middles (b: their shifts).
fn corrected(q: vec2i, first: vec2i) -> vec3f {
    let u = vec2f(coarse_place(q.x, 1), coarse_place(q.y, 1));
    if (all(params.b == vec4f(0.0))) { return correction_from(u, first); }
    return vec3f(correction_from(u, first).x, correction_from(u - params.b.xy / 4.0, first).y, correction_from(u - params.b.zw / 4.0, first).z);
}

// The denoised luminance and colour differences of the work area's pixel (or block) p, the coarse
// levels' correction added (`d`, when there is one).
fn reduced(p: vec2i, d: vec3f) -> vec3f {
    let l = textureLoad(luma, p, 0);
    var y = select(l.x, l.x + l.y, (params.flags & 1) != 0);
    // The colour differences' last levels and their kept details, or the start's differences.
    let c = textureLoad(colours, p, 0);
    var differences = c.yz;
    if ((params.flags & 4) != 0) { differences = c.xy + textureLoad(colour_sums, p, 0).xy; }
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
fn main(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u, @builtin(local_invocation_index) index: u32) {
    // The tile's first block: the one before the block the workgroup's first pixel reads first,
    // its place moved back by the most a shift moves it (an eighth of a block).
    let corner = params.origin + vec2i(group.xy) * 16;
    let first = vec2i(floor(vec2f(coarse_place(corner.x, 1), coarse_place(corner.y, 1)) - 0.125)) - 1;
    let flags = params.flags;
    if ((flags & 2) != 0) {
        let size = vec2i(textureDimensions(correction));
        if (index < u32(correction_side * correction_side)) {
            let i = i32(index);
            let at = clamp(first + vec2i(i % correction_side, i / correction_side), vec2i(0), size - 1);
            correction_tile[index] = textureLoad(correction, at, 0);
        }
    }
    workgroupBarrier();
    let p = vec2i(group.xy) * 16 + vec2i(lid.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    var d = vec3f(0.0);
    if ((flags & 2) != 0) { d = corrected(params.origin + p, first); }
    let r = reduced(p, d);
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
    var c = vec3f(0.0);
    if ((params.flags & 2) != 0) { c = coarse_at(correction, params.origin + b, params.blocks.x); }
    let d = reduced(b, c);
    let g = d.x - (d.y + d.z) / 4.0;
    textureStore(output, b, vec4f(d.y + g, g, d.z + g, 0.0));
}
