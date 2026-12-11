// The picture's levels, last step (FittedModel.imageLevels): the 1st, 50th and 99.9th percentiles
// of the blocks, linear between ranks, and their mean; then each slider's terms that follow from
// them (FittedModel.toneLevel), for `render.wgsl`'s `tone_levels`: a Blacks or Whites row's black
// and white levels, a Contrast row's pivot. One workgroup.
//
// `levels` (4 × 1) gets (p1, p50, p99.9, mean), then for Blacks, Whites and Contrast in turn their
// rows' terms: row a's two, row b's two (a Contrast row's pivot, then 0).

//! include "common"
//! include "color"
//! include "program"

struct Params {
    // The blocks across, and how many there are.
    across: i32,
    count: i32,
    // The plan's levels block (RenderProgram.levels).
    block: u32,
    // Where each percentile lies between the two ranks kept for it.
    fractions: vec4f,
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

// The terms of one fitted row of `slider` (0 Blacks, 1 Whites, 2 Contrast) for levels `l`, or
// nothing for none. A Blacks or Whites row is its curve's values on the knots, then its black
// level's on the black knots (of p1), then its white level's on the white knots (of p99.9); a
// Contrast row its change's values on the contrast knots, then its pivot's constant and weights
// on the median and the mean.
fn row_terms(slider: u32, row: u32, l: vec4f) -> vec2f {
    if (row == NONE) { return vec2f(0.0); }
    let b = params.block;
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
        let at = params.block + 4u + 3u * s;
        textureStore(levels, vec2i(i32(s) + 1, 0), vec4f(row_terms(s, data[at + 1u], l), row_terms(s, data[at + 2u], l)));
    }
}
