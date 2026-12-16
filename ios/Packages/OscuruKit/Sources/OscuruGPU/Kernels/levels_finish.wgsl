// The picture's levels, last step (FittedModel.imageLevels): the 1st, 50th and 99.9th percentiles
// of the blocks, linear between ranks, and their mean; then the terms that follow from them for
// each fitted row (FittedModel.toneLevel), for `render.wgsl`'s `tone_levels`: a Blacks or Whites
// row's black and white levels, a Contrast row's pivot. One workgroup.
//
// `levels` (14 × 1) gets (p1, p50, p99.9, mean), then for Blacks, Whites and Contrast in turn the
// terms of their four rows (`RenderProgram.levelsModel`), one row to a texel (a Contrast row's
// pivot, then 0), then the frame's white (ReferenceRenderer.frameWhite, 0 when not measured).

//! include "common"
//! include "color"
//! include "program"

struct Params {
    // The blocks across, and how many there are.
    across: i32,
    count: i32,
    // The fitted model's offset (RenderProgram.levelsModel).
    model: u32,
    // Where each percentile lies between the two ranks kept for it, the frame's white's last
    // (`kept` texels 6 and 7).
    fractions: vec4f,
    // 1 when the frame's white is measured.
    white: u32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var<storage, read> data: array<u32>;
@group(0) @binding(2) var values: texture_2d<f32>;
@group(0) @binding(3) var kept: texture_2d<f32>;
@group(0) @binding(4) var levels: texture_storage_2d<rgba32float, write>;

var<workgroup> sums: array<f32, 256>;

fn percentile(k: i32) -> f32 {
    let low = textureLoad(kept, vec2i(2 * k, 0), 0).x;
    let high = textureLoad(kept, vec2i(2 * k + 1, 0), 0).x;
    return low + params.fractions[k] * (high - low);
}

// The terms of the fitted row at `row` of `slider` (0 Blacks, 1 Whites, 2 Contrast) for levels `l`.
fn row_terms(slider: u32, row: u32, l: vec4f) -> vec2f {
    let b = params.model;
    if (slider == 2u) {
        let pivot = row + data[data[b + 3u]];
        return vec2f(real(pivot) + real(pivot + 1u) * l.y + real(pivot + 2u) * l.w, 0.0);
    }
    let blacks = data[b + 1u];
    let whites = data[b + 2u];
    let black_values = row + data[data[b]];
    let white_values = black_values + data[blacks];
    return vec2f(interp(blacks + 1u, black_values, data[blacks], l.x), interp(whites + 1u, white_values, data[whites], l.z));
}

@compute @workgroup_size(256)
fn levels_finish(@builtin(local_invocation_index) local: u32) {
    let n = params.count;
    var sum = 0.0;
    for (var i = i32(local); i < n; i += 256) {
        sum += textureLoad(values, vec2i(i % params.across, i / params.across), 0).x;
    }
    sums[local] = sum;
    workgroupBarrier();
    for (var stride = 128u; stride > 0u; stride /= 2u) {
        if (local < stride) { sums[local] += sums[local + stride]; }
        workgroupBarrier();
    }
    if (local != 0u) { return; }
    let l = vec4f(percentile(0), percentile(1), percentile(2), sums[0] / f32(n));
    textureStore(levels, vec2i(0, 0), l);
    for (var s = 0u; s < 3u; s++) {
        for (var r = 0u; r < 4u; r++) {
            let row = data[params.model + 4u + 4u * s + r];
            textureStore(levels, vec2i(i32(1u + 4u * s + r), 0), vec4f(row_terms(s, row, l), 0.0, 0.0));
        }
    }
    var white = 0.0;
    if (params.white != 0u) { white = percentile(3); }
    textureStore(levels, vec2i(13, 0), vec4f(white, 0.0, 0.0, 0.0));
}
